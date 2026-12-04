//! cpr - a standalone wireless CarPlay receiver for the Ioniq 5 head unit, run instead of the car's own
//! AppProjection for a test (owner-menu trip-cpr: cpr_on.sh stops AppProjection through the launcher,
//! starts this; cpr_off.sh / a reboot give the stock car back).
//!
//! LIVI's receiver (livi-cp: RTSP, pairing, MFi auth-setup, timing, keep-alive, screen and audio SETUP)
//! listens where the car's receiver did (port 7000), so the bridge (iap2bt) hands the phone this one
//! without a change: it reads our /info and our key (`cpaac.pk`, written here). Media: media.rs.
//!
//! Based on LIVI by Lasse Heitgres (https://github.com/f-io/LIVI), GPL-3.0-or-later.

mod audio;
mod conf;
mod helper;
mod media;
mod mfi;
mod probe;
mod screen;
mod touch;
mod tunnel;
mod wm;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{SystemTime, UNIX_EPOCH};

use livi_cp::helper_sock::HelperSock;
use livi_cp::info::{DisplayConfig, InfoConfig};
use livi_cp::manager::{self, CpEvent};
use livi_cp::pairings::Pairings;
use livi_cp::stack::{StackCmd, StackConfig, StackCtx};
use livi_cp::vehicle_state::Engines;
use tokio::sync::{mpsc, watch};

pub fn stamp() -> String {
    let t = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let s = t.as_secs();
    format!("{:02}:{:02}:{:02}.{:03}", s / 3600 % 24, s / 60 % 60, s % 60, t.subsec_millis())
}

#[macro_export]
macro_rules! log {
    ($($a:tt)*) => {{ println!("[{}] {}", $crate::stamp(), format!($($a)*)); }};
}

fn stack_config(c: &conf::Conf, device_id: &str) -> StackConfig {
    StackConfig {
        info: InfoConfig {
            device_name: c.name.clone(),
            device_id: device_id.to_string(),
            bt_mac: c.bt_mac.clone(),
            source_version: c.source_version.clone(),
            hevc: false,
            video_playback: false,
            main: DisplayConfig {
                width_pixels: c.width,
                height_pixels: c.height,
                width_physical_mm: Some(c.width_mm),
                height_physical_mm: Some(c.height_mm),
                fps: Some(c.fps),
                primary_input_device: Some(1),
                ..Default::default()
            },
            cluster: None,
            entertainment_sample_rate: 48000,
            disable_audio_output: false,
            oem_label: c.name.clone(),
            icons: Vec::new(),
            right_hand_drive: false,
            theme_displays: None,
            appearance_setting: 0,
        },
        audio_device: String::new(),
        audio_input_device: String::new(),
        vehicle_climate: false,
        app_version: env!("CARGO_PKG_VERSION").into(),
        app_build_date: String::new(),
        cluster_url: String::new(),
        vehicle_variant: String::new(),
        engines: Engines { combustion: None, electric: true },
        cluster_content: None,
        images: Vec::new(),
    }
}

#[tokio::main(flavor = "multi_thread", worker_threads = 3)]
async fn main() {
    let path = std::env::args().nth(1).unwrap_or_else(|| "/rw_data/om/cpr/cpr.conf".into());
    let c = Arc::new(conf::load(&path));
    log!("cpr {} conf={path} pid={}", env!("CARGO_PKG_VERSION"), std::process::id());
    log!("conf: {c:?}");
    for d in [&c.dir, &c.run] {
        let _ = std::fs::create_dir_all(d);
    }

    let sock = PathBuf::from(format!("{}/cp.sock", c.run));
    let tun = helper::Tunnel(c.tunnel.then(|| (c.tunnel_up.clone(), c.tunnel_down.clone())));
    if let Err(e) = helper::start(&sock, helper::Chip { dev: c.mfi_dev.clone(), addr: c.mfi_addr }, tun) {
        log!("FATAL: helper socket {}: {e}", sock.display());
        std::process::exit(1);
    }
    match mfi::FixedCp::open(&c.mfi_dev, c.mfi_addr).and_then(|(mut cp, how)| cp.selftest().map(|s| format!("{how}: {s}"))) {
        Ok(s) => log!("MFi chip {} @0x{:02x} {s}", c.mfi_dev, c.mfi_addr),
        Err(e) => log!("MFi chip {} @0x{:02x} NOT usable: {e} - the phone will refuse the session", c.mfi_dev, c.mfi_addr),
    }

    let identity = livi_cp::identity::load_or_create(&PathBuf::from(format!("{}/identity.json", c.dir)));
    let device_id = if c.device_id.is_empty() {
        livi_cp::identity::derived_accessory_id(&identity.pairing_id)
    } else {
        c.device_id.clone()
    };
    // the bridge gives the phone this key in CarPlayStartSession (its shim_identity file)
    let pk = format!("pk={}\npi={}\n", identity.pk_hex(), identity.pairing_id);
    match std::fs::write(&c.pk_file, &pk) {
        Ok(()) => log!("identity: pk {}... pi {} -> {}", &identity.pk_hex()[..16], identity.pairing_id, c.pk_file),
        Err(e) => log!("identity: cannot write {}: {e}", c.pk_file),
    }
    log!("receiver: deviceID {device_id}, bluetooth {}, sourceVersion {}, {}x{} @{} fps", c.bt_mac,
         c.source_version, c.width, c.height, c.fps);

    let media = media::UnitMedia::new(c.clone());
    let (_cfg_tx, cfg_rx) = watch::channel(stack_config(&c, &device_id));
    let ctx = Arc::new(StackCtx {
        identity: identity.clone(),
        pairings: Pairings::new(PathBuf::from(format!("{}/pairings", c.dir))),
        helper: HelperSock::new(&sock),
        media: media.clone(),
        config: cfg_rx,
        refresh: None,
        debug: c.debug,
        video_capture: None,
    });

    let listener = match tokio::net::TcpListener::bind(("::", c.port)).await {
        Ok(l) => l,
        Err(e) => {
            log!("[::]:{} {e} - trying 0.0.0.0", c.port);
            match tokio::net::TcpListener::bind(("0.0.0.0", c.port)).await {
                Ok(l) => l,
                Err(e) => {
                    log!("FATAL: cannot listen on port {}: {e} (is AppProjection still running?)", c.port);
                    std::process::exit(1);
                }
            }
        }
    };
    log!("listening on port {}", c.port);
    let (ev_tx, mut ev_rx) = mpsc::unbounded_channel();
    let handle = manager::start(Some(listener), ctx, ev_tx);

    // Bonjour through the unit's own mdnsd (cpr_mdns, libdns_sd), as the car's receiver registers itself
    let txt = livi_helper_stack::bonjour::txt_records(&device_id, &c.source_version, &identity.pk_hex(), &identity.pairing_id);
    let _mdns = match tokio::process::Command::new(&c.mdns).arg(&c.name).arg(c.port.to_string()).args(&txt)
        .kill_on_drop(true).spawn()
    {
        Ok(ch) => {
            log!("bonjour: _airplay._tcp {} port {} txt {}", c.name, c.port, txt.join(" "));
            Some(ch)
        }
        Err(e) => {
            log!("bonjour: cannot run {}: {e} (the phone still gets the address from the bridge)", c.mdns);
            None
        }
    };

    let (touch_tx, mut touch_rx) = mpsc::unbounded_channel();
    let dev = if c.touch == "auto" { touch::find() } else { Some(c.touch.clone()) };
    match dev {
        Some(d) => touch::start(d, (c.touch_flip_x, c.touch_flip_y), touch_tx),
        None => log!("touch: no touchscreen found - touches will not reach the phone"),
    }

    // the car's side of our audio: at each stream start and every 10 s while one plays (probe.rs)
    {
        let media = media.clone();
        let mut started = livi_cp::media::Media::audio_started(&*media);
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(std::time::Duration::from_secs(10));
            let (mut n, mut frames) = (0u64, 0u64);
            loop {
                tokio::select! {
                    s = started.recv() => {
                        if let Ok((id, _)) = s {
                            tokio::time::sleep(std::time::Duration::from_millis(1500)).await;
                            log!("audio {id} playing - {} - alsa: {}", tokio::task::spawn_blocking(probe::avmode).await.unwrap_or_default(), probe::alsa());
                        }
                    }
                    _ = tick.tick() => {
                        // the phone sends a frame only when the picture changes: a count that stands still while
                        // you tap means the taps do not reach it, or its screen does not change
                        let f = media.screen.frames.load(Ordering::Relaxed);
                        if f != frames {
                            log!("screen: {f} frames (+{} in 10 s)", f - frames);
                            frames = f;
                        }
                        if media.audio_streams() > 0 {
                            n += 1;
                            let av = if n % 6 == 0 { format!("{} - ", tokio::task::spawn_blocking(probe::avmode).await.unwrap_or_default()) } else { String::new() };
                            log!("audio check: {} stream(s) - {av}alsa: {}", media.audio_streams(), probe::alsa());
                        }
                    }
                }
            }
        });
    }

    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).expect("SIGTERM");
    let mut int = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt()).expect("SIGINT");
    let mut active: Option<u64> = None;
    let mut touches = 0u64;
    // touches that did not go to the phone: no session, or our screen not in front (e.g. after HOME)
    let (mut no_session, mut not_front) = (0u64, 0u64);
    loop {
        tokio::select! {
            ev = ev_rx.recv() => {
                let Some(ev) = ev else { break };
                match &ev {
                    CpEvent::Connected { id, .. } => { active = Some(*id); log!("event: {ev:?}"); }
                    CpEvent::Disconnected { id } => {
                        log!("event: {ev:?}");
                        if active == Some(*id) {
                            active = None;
                            media.hide();
                        }
                    }
                    CpEvent::HostUiRequested { .. } => {
                        log!("event: the phone asks for the car's own screen");
                        media.hide();
                    }
                    CpEvent::Spawned { id } => { active.get_or_insert(*id); log!("event: {ev:?}"); }
                    _ => log!("event: {ev:?}"),
                }
            }
            t = touch_rx.recv() => {
                let Some(t) = t else { continue };
                match active {
                    None => {
                        no_session += 1;
                        if no_session == 1 || no_session % 200 == 0 { log!("touch: {no_session} report(s) kept back - no phone session"); }
                    }
                    Some(_) if !media.in_front.load(Ordering::Relaxed) => {
                        not_front += 1;
                        if not_front == 1 || not_front % 200 == 0 { log!("touch: {not_front} report(s) kept back - the CarPlay screen is not in front"); }
                    }
                    Some(id) => {
                        touches += 1;
                        handle.stack(id, StackCmd::Touches(t));
                        if touches == 1 || touches % 500 == 0 { log!("touch: {touches} report(s) sent to the phone (session {id})"); }
                    }
                }
            }
            _ = media.want_key.notified() => match active {
                Some(id) => { log!("screen: asking the phone for a key frame (session {id})"); handle.stack(id, StackCmd::Keyframe); }
                None => log!("screen: a key frame is wanted, but there is no phone session"),
            },
            _ = term.recv() => { log!("SIGTERM"); break; }
            _ = int.recv() => { log!("SIGINT"); break; }
        }
    }
    media.hide();
    log!("cpr ends: touch reports {touches} sent, {no_session} kept back without a session, {not_front} while not in front");
}
