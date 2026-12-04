//! livi-cp's `Media` for this head unit: the screen through the car's own decoder/sink (screen.rs),
//! audio through our playout clock into the car's mixer (audio.rs). No microphone (calls and Siri
//! are not part of this build), no cluster screen, no URL video.

use std::collections::HashMap;
use std::future::Future;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use livi_cp::media::{AudioRequest, AudioStream, Media, MicRequest, VideoStatus};
use tokio::net::TcpListener;
use tokio::sync::broadcast;
use tokio::task::JoinHandle;

use crate::conf::Conf;
use crate::screen::{self, Screen};
use crate::{audio, log, wm};

pub struct UnitMedia {
    conf: Arc<Conf>,
    next_id: AtomicU32,
    screens: Mutex<HashMap<u32, JoinHandle<()>>>,
    audio: Mutex<HashMap<u32, JoinHandle<()>>>,
    started: broadcast::Sender<(u32, u32)>,
    pub screen: Arc<Screen>,
    /// our surface is in front (touches go to the phone only then)
    pub in_front: Arc<AtomicBool>,
    /// the screen wants a key frame from the phone (main.rs asks the session)
    pub want_key: Arc<tokio::sync::Notify>,
}

impl UnitMedia {
    pub fn new(conf: Arc<Conf>) -> Arc<Self> {
        let (started, _) = broadcast::channel(32);
        Arc::new(Self {
            conf,
            next_id: AtomicU32::new(1),
            screens: Mutex::new(HashMap::new()),
            audio: Mutex::new(HashMap::new()),
            started,
            screen: Arc::new(Screen { frames: AtomicU64::new(0) }),
            in_front: Arc::new(AtomicBool::new(false)),
            want_key: Arc::new(tokio::sync::Notify::new()),
        })
    }

    pub fn audio_streams(&self) -> usize {
        self.audio.lock().unwrap().len()
    }

    fn id(&self) -> u32 {
        self.next_id.fetch_add(1, Ordering::Relaxed)
    }

    pub fn show(&self) {
        wm::to_front(&self.conf);
        self.in_front.store(true, Ordering::Relaxed);
    }

    pub fn hide(&self) {
        if self.in_front.swap(false, Ordering::Relaxed) {
            wm::give_back(&self.conf);
        }
    }
}

impl Media for UnitMedia {
    fn open_screen(&self, cluster: bool, key: [u8; 32]) -> impl Future<Output = (u16, u32)> + Send {
        let id = self.id();
        let conf = self.conf.clone();
        let screen = self.screen.clone();
        let in_front = self.in_front.clone();
        let want_key = self.want_key.clone();
        let fut = async move {
            let listener = match TcpListener::bind("[::]:0").await {
                Ok(l) => l,
                Err(_) => TcpListener::bind("0.0.0.0:0").await.expect("bind a screen port"),
            };
            let port = listener.local_addr().map(|a| a.port()).unwrap_or(0);
            log!("media: {} screen {id} on port {port}", if cluster { "cluster" } else { "main" });
            let on_first: Arc<dyn Fn() + Send + Sync> = if cluster {
                Arc::new(|| {})
            } else {
                let conf = conf.clone();
                Arc::new(move || {
                    // the sink creates its surface with the first decoded picture: ask a moment later
                    let conf = conf.clone();
                    let in_front = in_front.clone();
                    // the sink makes surface 4010 with its first picture: ask a few times, in case it was not there yet
                    tokio::spawn(async move {
                        for ms in [400u64, 1100, 2500] {
                            tokio::time::sleep(std::time::Duration::from_millis(ms)).await;
                            wm::to_front(&conf);
                            in_front.store(true, Ordering::Relaxed);
                        }
                    });
                })
            };
            let want_key: Arc<dyn Fn() + Send + Sync> = Arc::new(move || want_key.notify_one());
            let task = tokio::spawn(screen::serve(listener, key, conf, screen, on_first, want_key));
            (port, id, task)
        };
        async move {
            let (port, id, task) = fut.await;
            self.screens.lock().unwrap().insert(id, task);
            (port, id)
        }
    }

    fn set_screen_active(&self, receiver: u32, active: bool) {
        log!("media: screen {receiver} active {active}");
        if active {
            if self.screen.frames.load(Ordering::Relaxed) > 0 {
                self.show();
            }
        } else {
            self.hide();
        }
    }

    fn close_screen(&self, receiver: u32) {
        log!("media: screen {receiver} closed");
        if let Some(t) = self.screens.lock().unwrap().remove(&receiver) {
            t.abort();
        }
        self.hide();
    }

    fn open_audio(&self, key: [u8; 32], req: AudioRequest) -> impl Future<Output = AudioStream> + Send {
        let id = self.id();
        let conf = self.conf.clone();
        let started = self.started.clone();
        async move {
            match audio::open(conf, id, key, req, started).await {
                Ok(s) => {
                    self.audio.lock().unwrap().insert(id, s.task);
                    AudioStream { id, data_port: s.data_port, control_port: s.control_port }
                }
                Err(e) => {
                    log!("media: audio {id} could not open: {e}");
                    AudioStream { id, data_port: 0, control_port: 0 }
                }
            }
        }
    }

    fn set_audio_active(&self, stream: u32, active: bool) {
        log!("media: audio {stream} active {active}");
    }

    fn set_audio_volume(&self, stream: u32, level: f64, ramp_ms: u32) {
        log!("media: audio {stream} volume {level:.2} over {ramp_ms} ms (not applied)");
    }

    fn audio_output_delay(&self, _stream: u32) -> Option<u32> {
        None
    }

    fn close_audio(&self, stream: u32) {
        log!("media: audio {stream} closed");
        if let Some(t) = self.audio.lock().unwrap().remove(&stream) {
            t.abort();
        }
    }

    fn open_mic(&self, _key: [u8; 32], req: MicRequest) -> u32 {
        log!("media: the phone asked for the microphone ({} Hz, opus {}) - not in this build, the phone hears nothing",
             req.sample_rate, req.opus);
        0
    }

    fn close_mic(&self, _id: u32) {}

    fn audio_started(&self) -> broadcast::Receiver<(u32, u32)> {
        self.started.subscribe()
    }

    fn play_video(&self, url: String, _audio_device: String, _muted: bool) {
        log!("media: URL video not supported ({url})");
    }
    fn set_video_rate(&self, _rate: f64) {}
    fn seek_video(&self, _seconds: f64) {}
    fn set_video_muted(&self, _muted: bool) {}
    fn stop_video(&self) {}
    fn set_video_shown(&self, _shown: bool) {}
    fn video_status(&self) -> Option<VideoStatus> {
        None
    }
}
