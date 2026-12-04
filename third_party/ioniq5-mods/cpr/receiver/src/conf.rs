//! The receiver's settings: `key=value` lines (cpr_on.sh writes them; a stick `cpr_extra.conf` is appended),
//! plus the identity the bridge already hands the phone (`/run/iap2bt/cpaac.ids`, written by
//! iap2_bridge.sh for the car's own receiver: deviceID = wlan0 MAC, bluetoothID, sourceVersion).

use std::collections::HashMap;
use std::fs;

#[derive(Debug, Clone)]
pub struct Conf {
    pub port: u16,
    pub name: String,
    pub device_id: String,
    pub bt_mac: String,
    pub source_version: String,
    /// identity.json and pairings/ (kept across starts so the phone stays paired)
    pub dir: String,
    /// helper socket, foreground bookkeeping
    pub run: String,
    pub width: i64,
    pub height: i64,
    pub width_mm: i64,
    pub height_mm: i64,
    pub fps: i64,
    pub gst: String,
    /// the screen: Annex-B H.264 on stdin -> these elements (the car's own CarPlay pipeline)
    pub video: String,
    /// the decoded audio goes here
    pub audio_sink: String,
    /// extra playout latency on top of what the phone asks for, ms
    pub audio_extra_ms: u32,
    pub display: i32,
    pub surface: i32,
    pub wm: String,
    pub mdns: String,
    /// evdev touchscreen, "auto" = the first direct-input device with absolute axes
    pub touch: String,
    /// mirror the touchscreen's axes (if taps land on the wrong side)
    pub touch_flip_x: bool,
    pub touch_flip_y: bool,
    pub mfi_dev: String,
    pub mfi_addr: u16,
    pub pk_file: String,
    /// where the GStreamer logs go (the Logs page lists /rw_data/om)
    pub logdir: String,
    /// LIVI's debug logging (request bodies, video polling)
    pub debug: bool,
    /// iAP2 inside the CarPlay session goes to iap2bt through these FIFOs (tunnel.rs); `tunnel=0` refuses it
    pub tunnel: bool,
    pub tunnel_up: String,
    pub tunnel_down: String,
    /// MB of the screen stream to record for the desk (screen.rs Dump); 0 = none
    pub screen_dump_mb: u64,
}

pub fn load(path: &str) -> Conf {
    let text = fs::read_to_string(path).unwrap_or_default();
    let mut kv: HashMap<String, String> = HashMap::new();
    for line in text.lines() {
        let line = line.trim();
        if line.starts_with('#') {
            continue;
        }
        if let Some((k, v)) = line.split_once('=') {
            kv.insert(k.trim().to_string(), v.trim().to_string());
        }
    }
    let ids_path = kv.get("ids").cloned().unwrap_or_else(|| "/run/iap2bt/cpaac.ids".into());
    let mut ids: HashMap<String, String> = HashMap::new();
    for line in fs::read_to_string(&ids_path).unwrap_or_default().lines() {
        if let Some((k, v)) = line.split_once('=') {
            ids.insert(k.trim().to_string(), v.trim().to_string());
        }
    }
    let get = |k: &str, d: &str| kv.get(k).cloned().unwrap_or_else(|| d.to_string());
    let num = |k: &str, d: i64| kv.get(k).and_then(|v| v.parse().ok()).unwrap_or(d);
    let id_or = |conf_key: &str, ids_key: &str, d: &str| {
        kv.get(conf_key)
            .cloned()
            .or_else(|| ids.get(ids_key).cloned())
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| d.to_string())
    };
    let surface = num("surface", 4010);
    let width = num("width", 1920);
    let height = num("height", 720);
    Conf {
        port: num("port", 7000) as u16,
        name: get("name", "Ioniq 5"),
        device_id: id_or("device_id", "deviceID", ""),
        bt_mac: id_or("bt_mac", "bluetoothID", ""),
        source_version: id_or("source_version", "sourceVersion", "950.7.1"),
        dir: get("dir", "/rw_data/om/cpr/state"),
        run: get("run", "/run/cpr"),
        width,
        height,
        width_mm: num("width_mm", 292),
        height_mm: num("height_mm", 110),
        fps: num("fps", 30),
        gst: get("gst", "/usr/bin/gst-launch-1.0"),
        video: get(
            "video",
            &format!(
                "h264parse config-drain=1 ! mfxdecode live-mode=true ! mfxsink display=2 ivi-surface-id={surface} \
                 window-x-coord=0 window-y-coord=0 window-width={width} window-height={height} \
                 force-aspect-ratio=false fullscreen=true full-color-range=true sync=false"
            ),
        ),
        audio_sink: get("audio_sink", "alsasink device=plug:main_mixer sync=false buffer-time=200000 latency-time=10000"),
        audio_extra_ms: num("audio_extra_ms", 60) as u32,
        display: num("display", 1) as i32,
        surface: surface as i32,
        wm: get("wm", "/rw_data/om/cpr/cpr_wm"),
        mdns: get("mdns", "/rw_data/om/cpr/cpr_mdns"),
        touch: get("touch", "auto"),
        touch_flip_x: get("touch_flip_x", "0") == "1",
        touch_flip_y: get("touch_flip_y", "0") == "1",
        mfi_dev: get("mfi_dev", "/dev/i2c-1"),
        mfi_addr: num("mfi_addr", 16) as u16,
        pk_file: get("pk_file", "/run/iap2bt/cpaac.pk"),
        logdir: get("logdir", "/rw_data/om"),
        debug: get("debug", "1") == "1",
        tunnel: get("tunnel", "1") == "1",
        tunnel_up: get("tunnel_up", "/run/iap2bt/cptun.up"),
        tunnel_down: get("tunnel_down", "/run/iap2bt/cptun.down"),
        screen_dump_mb: num("screen_dump_mb", 16) as u64,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_come_from_the_bridge_and_the_conf_wins() {
        let dir = std::env::temp_dir().join(format!("cpr-conf-{}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let ids = dir.join("cpaac.ids");
        fs::write(&ids, "deviceID=02:00:00:00:00:80\nbluetoothID=02:00:00:00:00:7F\nsourceVersion=950.7.1\n").unwrap();
        let conf = dir.join("cpr.conf");
        fs::write(&conf, format!("ids={}\nname=Test\nsurface=4011\n# port=1\n", ids.display())).unwrap();
        let c = load(conf.to_str().unwrap());
        assert_eq!(c.device_id, "02:00:00:00:00:80");
        assert_eq!(c.bt_mac, "02:00:00:00:00:7F");
        assert_eq!((c.name.as_str(), c.port, c.surface), ("Test", 7000, 4011));
        assert!(c.video.contains("ivi-surface-id=4011 "));
        fs::remove_dir_all(&dir).unwrap();
    }
}
