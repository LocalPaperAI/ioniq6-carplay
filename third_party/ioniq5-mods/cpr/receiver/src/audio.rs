//! The phone's audio streams -> the car's ALSA mixer, with our own playout clock.
//!
//! A packet is RTP: a 12-byte header (its bytes 4..12 are the AAD), the body sealed with
//! ChaCha20-Poly1305, then a 24-byte tail (16-byte tag, 8-byte LE counter = the nonce) - LIVI's
//! livi-audio format. The payload is one AAC-LC access unit, one Opus packet or big-endian PCM.
//!
//! Playout: each packet is due at anchor + (its RTP time - the anchor's) / rate + latency, the anchor
//! being the first packet (again after a pause or a jump in RTP time). Due payloads go, one per UDP
//! datagram, to a local `gst-launch-1.0 udpsrc ! <decoder> ! audioconvert ! audioresample ! <sink>`:
//! the unit's GStreamer 1.8 has no Opus RTP depayloader for 16/24 kHz, and udpsrc keeps each packet
//! one buffer, which is all avdec_aac/avdec_opus need (the same decoders libcpaac.so uses).

use std::collections::BTreeMap;
use std::net::UdpSocket as StdUdp;
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use livi_cp::media::{AudioCodec, AudioRequest};
use livi_crypto::{ChaCha, nonce64};
use tokio::net::UdpSocket;
use tokio::process::{Child, Command};
use tokio::sync::broadcast;
use tokio::time::Instant;

use crate::conf::Conf;
use crate::log;

pub const RTP_HEADER: usize = 12;
pub const TAIL: usize = 24;

pub struct Packet {
    pub seq: u16,
    pub ts: u32,
    pub payload: Vec<u8>,
}

pub fn unseal(key: &ChaCha, packet: &[u8]) -> Option<Packet> {
    if packet.len() < RTP_HEADER + TAIL {
        return None;
    }
    let end = packet.len();
    let aad = &packet[4..RTP_HEADER];
    let body = &packet[RTP_HEADER..end - TAIL];
    let tag = &packet[end - TAIL..end - 8];
    let counter = u64::from_le_bytes(packet[end - 8..].try_into().ok()?);
    let payload = key.open_detached(&nonce64(counter), body, tag, aad)?;
    Some(Packet {
        seq: u16::from_be_bytes([packet[2], packet[3]]),
        ts: u32::from_be_bytes([packet[4], packet[5], packet[6], packet[7]]),
        payload,
    })
}

fn freq_index(rate: u32) -> u8 {
    match rate {
        96000 => 0, 88200 => 1, 64000 => 2, 48000 => 3, 44100 => 4, 32000 => 5,
        24000 => 6, 22050 => 7, 16000 => 8, 12000 => 9, 11025 => 10, 8000 => 11, _ => 3,
    }
}

/// the decoder part of the pipeline: udpsrc caps and the elements up to raw audio
pub fn decoder(req: &AudioRequest) -> (String, &'static str) {
    match req.codec {
        AudioCodec::AacLc => {
            let fi = freq_index(req.clock_rate);
            let asc = [(2 << 3) | (fi >> 1), ((fi & 1) << 7) | (req.channels << 3)];
            (format!("audio/mpeg,mpegversion=(int)4,stream-format=(string)raw,rate=(int){},channels=(int){},codec_data=(buffer){:02x}{:02x}",
                     req.clock_rate, req.channels, asc[0], asc[1]), "avdec_aac")
        }
        // gst-libav 1.8 maps no caps to Opus: avdec_opus takes unknown/unknown (as in libcpaac.so); it decodes to 48 kHz
        AudioCodec::Opus => (format!("unknown/unknown,rate=(int)48000,channels=(int){}", req.channels), "avdec_opus"),
        AudioCodec::Pcm => (format!("audio/x-raw,format=(string)S16BE,layout=(string)interleaved,rate=(int){},channels=(int){}",
                                    req.clock_rate, req.channels), "identity"),
    }
}

fn spawn(conf: &Conf, req: &AudioRequest, port: u16, id: u32) -> std::io::Result<Child> {
    let (caps, dec) = decoder(req);
    let mut args: Vec<String> = vec!["-q".into(), "udpsrc".into(), "address=127.0.0.1".into(), format!("port={port}"),
        format!("caps={caps}"), "!".into(), "queue".into(), "!".into(), dec.into(), "!".into(), "audioconvert".into(),
        "!".into(), "audioresample".into(), "!".into(), "audio/x-raw,format=S16LE,rate=48000,channels=2".into(), "!".into()];
    args.extend(conf.audio_sink.split_whitespace().map(str::to_string));
    log!("audio {id}: {} {}", conf.gst, args.join(" "));
    Command::new(&conf.gst)
        .args(&args)
        // ALSA under/overruns and udpsrc trouble end up in cpr-audio-gst.log
        .env("GST_DEBUG", "alsa:4,udpsrc:3,audiobasesink:3,avdec_aac:3,avdec_opus:3")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::from(std::fs::OpenOptions::new().create(true).append(true)
            .open(format!("{}/cpr-audio-gst.log", conf.logdir))?))
        .kill_on_drop(true)
        .spawn()
}

/// RTP time arithmetic across the 32-bit wrap
fn rtp_diff(a: u32, b: u32) -> i64 {
    a.wrapping_sub(b) as i32 as i64
}

pub struct Stream {
    pub data_port: u16,
    pub control_port: u16,
    pub task: tokio::task::JoinHandle<()>,
}

pub async fn open(conf: Arc<Conf>, id: u32, key: [u8; 32], req: AudioRequest,
                  started: broadcast::Sender<(u32, u32)>) -> std::io::Result<Stream> {
    let data = UdpSocket::bind("[::]:0").await.or(UdpSocket::bind("0.0.0.0:0").await)?;
    let control = UdpSocket::bind("[::]:0").await.or(UdpSocket::bind("0.0.0.0:0").await)?;
    let data_port = data.local_addr()?.port();
    let control_port = control.local_addr()?.port();
    let local = StdUdp::bind("127.0.0.1:0")?;
    let gst_port = { let probe = StdUdp::bind("127.0.0.1:0")?; probe.local_addr()?.port() };
    let latency = Duration::from_millis((req.latency_ms + conf.audio_extra_ms).into());
    log!("audio {id}: {:?} {} Hz x{} pt {} latency {} ms ({}), data port {data_port}, control {control_port}",
         req.codec, req.clock_rate, req.channels, req.payload_type, req.latency_ms,
         if req.realtime { "realtime" } else { "buffered" }, );
    let task = tokio::spawn(async move {
        let _control = control; // kept open: the phone may send to it
        let chacha = ChaCha::new(&key);
        let mut child: Option<Child> = None;
        let mut queue: BTreeMap<(i64, u16), Vec<u8>> = BTreeMap::new();
        let mut anchor: Option<(Instant, u32)> = None;
        let mut last: Option<(Instant, u32)> = None;
        let mut buf = vec![0u8; 4096];
        let (mut packets, mut bad, mut late, mut sent) = (0u64, 0u64, 0u64, 0u64);
        let rate = req.clock_rate.max(1) as f64;
        loop {
            let next_due = queue.keys().next().map(|(due_us, _)| *due_us);
            let sleep_for = match (anchor, next_due) {
                (Some((t0, _)), Some(us)) => {
                    let due = t0 + Duration::from_micros(us.max(0) as u64);
                    due.saturating_duration_since(Instant::now())
                }
                _ => Duration::from_secs(3600),
            };
            tokio::select! {
                r = data.recv_from(&mut buf) => {
                    let Ok((n, _)) = r else { break };
                    let Some(p) = unseal(&chacha, &buf[..n]) else { bad += 1; if bad <= 5 { log!("audio {id}: packet failed authentication"); } continue };
                    packets += 1;
                    let now = Instant::now();
                    // a new anchor at the start, after a pause and when RTP time jumps
                    let reanchor = match (anchor, last) {
                        (None, _) => true,
                        (Some(_), Some((t, ts))) => now.duration_since(t) > Duration::from_millis(1500)
                            || rtp_diff(p.ts, ts).abs() as f64 > 3.0 * rate,
                        _ => false,
                    };
                    if reanchor {
                        if anchor.is_none() {
                            let _ = started.send((id, p.ts));
                            log!("audio {id}: first packet, RTP time {}", p.ts);
                            if child.is_none() {
                                match spawn(&conf, &req, gst_port, id) {
                                    Ok(c) => child = Some(c),
                                    Err(e) => log!("audio {id}: cannot start the decoder: {e}"),
                                }
                            }
                        } else {
                            log!("audio {id}: new anchor at RTP time {} ({} queued dropped)", p.ts, queue.len());
                            queue.clear();
                        }
                        anchor = Some((now, p.ts));
                    }
                    last = Some((now, p.ts));
                    let (t0, ts0) = anchor.unwrap();
                    let due_us = (rtp_diff(p.ts, ts0) as f64 / rate * 1e6) as i64 + latency.as_micros() as i64;
                    if due_us < 0 { late += 1; continue; } // older than the anchor
                    // arrived after its time: move the whole timeline later by that much (one short gap)
                    // rather than dropping it and everything after it that comes as late
                    let behind = now.duration_since(t0).as_micros() as i64 - due_us;
                    if behind > 0 {
                        anchor = Some((t0 + Duration::from_micros(behind as u64), ts0));
                        late += 1;
                        if late <= 5 || late % 100 == 0 {
                            log!("audio {id}: packet {} came {} ms after its time - playout moved later", p.seq, behind / 1000);
                        }
                    }
                    queue.insert((due_us, p.seq), p.payload);
                }
                _ = tokio::time::sleep(sleep_for), if !queue.is_empty() => {}
            }
            // everything due now goes to the decoder, in order
            if let Some((t0, _)) = anchor {
                let now_us = Instant::now().duration_since(t0).as_micros() as i64;
                while let Some((&k, _)) = queue.iter().next() {
                    if k.0 > now_us { break; }
                    let payload = queue.remove(&k).unwrap();
                    let _ = local.send_to(&payload, ("127.0.0.1", gst_port));
                    sent += 1;
                }
            }
            if packets > 0 && packets % 3000 == 0 {
                log!("audio {id}: {packets} packets, {sent} played, {late} late, {bad} bad, {} queued", queue.len());
            }
            if let Some(c) = child.as_mut()
                && let Ok(Some(st)) = c.try_wait()
            {
                log!("audio {id}: the decoder exited ({st}) - restarting");
                child = spawn(&conf, &req, gst_port, id).ok();
            }
        }
        log!("audio {id}: closed after {packets} packets ({sent} played, {late} late, {bad} bad)");
    });
    Ok(Stream { data_port, control_port, task })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_sealed_packet_opens_with_its_rtp_fields() {
        let key = [3u8; 32];
        let mut hdr = vec![0x80, 0x60, 0x12, 0x34, 0, 0, 0x10, 0, 1, 2, 3, 4];
        let aad = hdr[4..12].to_vec();
        let sealed = livi_crypto::chacha_seal(&key, &nonce64(7), b"payload", &aad);
        let (body, tag) = sealed.split_at(sealed.len() - 16);
        hdr.extend_from_slice(body);
        hdr.extend_from_slice(tag);
        hdr.extend_from_slice(&7u64.to_le_bytes());
        let p = unseal(&ChaCha::new(&key), &hdr).unwrap();
        assert_eq!((p.seq, p.ts, p.payload.as_slice()), (0x1234, 0x1000, &b"payload"[..]));
        hdr[20] ^= 1;
        assert!(unseal(&ChaCha::new(&key), &hdr).is_none());
    }

    #[test]
    fn decoders_fit_the_codec() {
        let req = |codec, rate, ch| AudioRequest { codec, payload_type: 96, clock_rate: rate, channels: ch,
            latency_ms: 100, realtime: true, device: String::new() };
        assert_eq!(decoder(&req(AudioCodec::AacLc, 48000, 2)).0.rsplit("codec_data=(buffer)").next(), Some("1190"));
        assert_eq!(decoder(&req(AudioCodec::AacLc, 44100, 2)).0.rsplit("codec_data=(buffer)").next(), Some("1210"));
        assert_eq!(decoder(&req(AudioCodec::Opus, 24000, 1)), ("unknown/unknown,rate=(int)48000,channels=(int)1".into(), "avdec_opus"));
        assert!(decoder(&req(AudioCodec::Pcm, 48000, 2)).0.contains("S16BE"));
        assert_eq!(rtp_diff(5, u32::MAX - 4), 10);
    }
}

/// End to end with real AAC-LC and the unit's own GStreamer (ignored by default):
///   CPR_TEST_ADTS=<adts file, 48 kHz stereo> CPR_TEST_GST=<wrapper running the unit's gst-launch-1.0> \
///   CPR_TEST_OUT=<dir> cargo test --release -- --ignored real_aac
#[cfg(test)]
mod real {
    use super::*;

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore]
    async fn real_aac_plays_at_its_own_pace() {
        let (Ok(src), Ok(gst), Ok(out)) = (std::env::var("CPR_TEST_ADTS"), std::env::var("CPR_TEST_GST"), std::env::var("CPR_TEST_OUT")) else {
            panic!("set CPR_TEST_ADTS, CPR_TEST_GST, CPR_TEST_OUT");
        };
        let d = std::fs::read(&src).unwrap();
        let mut aus = Vec::new();
        let mut p = 0;
        while p + 7 <= d.len() && d[p] == 0xff && d[p + 1] & 0xf0 == 0xf0 {
            let len = (((d[p + 3] & 3) as usize) << 11) | ((d[p + 4] as usize) << 3) | ((d[p + 5] as usize) >> 5);
            let hdr = if d[p + 1] & 1 == 1 { 7 } else { 9 };
            aus.push(d[p + hdr..p + len].to_vec());
            p += len;
        }
        std::fs::create_dir_all(&out).unwrap();
        let wav = format!("{out}/out.wav");
        let _ = std::fs::remove_file(&wav);
        let conf_path = format!("{out}/cpr-audio.conf");
        std::fs::write(&conf_path, format!("gst={gst}\nrun={out}\nlogdir={out}\naudio_sink=wavenc ! filesink location={wav}\n")).unwrap();
        let conf = Arc::new(crate::conf::load(&conf_path));
        let key = [0x33u8; 32];
        let req = AudioRequest { codec: AudioCodec::AacLc, payload_type: 96, clock_rate: 48000, channels: 2,
                                 latency_ms: 300, realtime: false, device: String::new() };
        let (started, mut first) = broadcast::channel(4);
        let s = open(conf, 7, key, req, started).await.unwrap();
        let tx = StdUdp::bind("127.0.0.1:0").unwrap();
        let chacha = ChaCha::new(&key);
        let t0 = std::time::Instant::now();
        for (i, au) in aus.iter().enumerate() {
            let mut hdr = vec![0x80, 96];
            hdr.extend((i as u16).to_be_bytes());
            hdr.extend(((i * 1024) as u32).to_be_bytes());
            hdr.extend([0, 0, 0, 1]);
            let aad = hdr[4..12].to_vec();
            let sealed = chacha.seal(&nonce64(i as u64), au, &aad);
            let (body, tag) = sealed.split_at(sealed.len() - 16);
            let mut pkt = hdr;
            pkt.extend_from_slice(body);
            pkt.extend_from_slice(tag);
            pkt.extend((i as u64).to_le_bytes());
            tx.send_to(&pkt, ("127.0.0.1", s.data_port)).unwrap();
            if i % 18 == 17 {
                tokio::time::sleep(Duration::from_millis(380)).await; // the phone's bursts (run 2026-11-28)
            }
        }
        assert_eq!(first.recv().await.unwrap(), (7, 0));
        let secs = aus.len() as f64 * 1024.0 / 48000.0;
        tokio::time::sleep(Duration::from_secs_f64((secs + 1.2 - t0.elapsed().as_secs_f64()).max(0.5))).await;
        s.task.abort();
        let w = std::fs::read(&wav).unwrap();
        let pcm: Vec<i16> = w[44..].chunks_exact(2).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
        let left: Vec<i16> = pcm.iter().step_by(2).copied().collect();
        let played = left.len() as f64 / 48000.0;
        let loud: Vec<i16> = left.iter().copied().skip(4800).take(48000).collect();
        let zc = loud.windows(2).filter(|w| (w[0] < 0) != (w[1] < 0)).count();
        let hz = zc as f64 / 2.0 / (loud.len() as f64 / 48000.0);
        println!("{} AUs ({secs:.2} s) sent in bursts, {played:.2} s played, tone {hz:.0} Hz", aus.len());
        assert!((played - secs).abs() < 0.4, "played {played:.2} s of {secs:.2} s");
        assert!((hz - 440.0).abs() < 15.0, "tone {hz:.0} Hz");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore]
    async fn real_pcm_plays_at_its_own_pace() {
        let (Ok(gst), Ok(out)) = (std::env::var("CPR_TEST_GST"), std::env::var("CPR_TEST_OUT")) else {
            panic!("set CPR_TEST_GST, CPR_TEST_OUT");
        };
        std::fs::create_dir_all(&out).unwrap();
        let wav = format!("{out}/pcm.wav");
        let _ = std::fs::remove_file(&wav);
        let conf_path = format!("{out}/cpr-pcm.conf");
        std::fs::write(&conf_path, format!("gst={gst}\nrun={out}\nlogdir={out}\naudio_sink=wavenc ! filesink location={wav}\n")).unwrap();
        let conf = Arc::new(crate::conf::load(&conf_path));
        let key = [0x44u8; 32];
        let req = AudioRequest { codec: AudioCodec::Pcm, payload_type: 100, clock_rate: 48000, channels: 2,
                                 latency_ms: 50, realtime: true, device: String::new() };
        let (started, _first) = broadcast::channel(4);
        let s = open(conf, 9, key, req, started).await.unwrap();
        let tx = StdUdp::bind("127.0.0.1:0").unwrap();
        let chacha = ChaCha::new(&key);
        const FRAMES: usize = 352;
        let t0 = tokio::time::Instant::now();
        let packets = 48000 * 2 / FRAMES; // 2 s of a 1 kHz tone, big-endian stereo
        for i in 0..packets {
            let mut pcm = Vec::with_capacity(FRAMES * 4);
            for k in 0..FRAMES {
                let t = (i * FRAMES + k) as f64 / 48000.0;
                let v = ((t * 1000.0 * std::f64::consts::TAU).sin() * 12000.0) as i16;
                pcm.extend(v.to_be_bytes());
                pcm.extend(v.to_be_bytes());
            }
            let mut hdr = vec![0x80, 100];
            hdr.extend((i as u16).to_be_bytes());
            hdr.extend(((i * FRAMES) as u32).to_be_bytes());
            hdr.extend([0, 0, 0, 2]);
            let aad = hdr[4..12].to_vec();
            let sealed = chacha.seal(&nonce64(i as u64), &pcm, &aad);
            let (body, tag) = sealed.split_at(sealed.len() - 16);
            let mut pkt = hdr;
            pkt.extend_from_slice(body);
            pkt.extend_from_slice(tag);
            pkt.extend((i as u64).to_le_bytes());
            tx.send_to(&pkt, ("127.0.0.1", s.data_port)).unwrap();
            // the phone's clock: an absolute schedule, not sleeps that add up
            tokio::time::sleep_until(t0 + Duration::from_micros(((i + 1) * FRAMES * 1_000_000 / 48000) as u64)).await;
        }
        tokio::time::sleep(Duration::from_millis(700)).await;
        s.task.abort();
        let w = std::fs::read(&wav).unwrap();
        let left: Vec<i16> = w[44..].chunks_exact(4).map(|b| i16::from_le_bytes([b[0], b[1]])).collect();
        let mid: Vec<i16> = left.iter().copied().skip(4800).take(48000).collect();
        let zc = mid.windows(2).filter(|w| (w[0] < 0) != (w[1] < 0)).count();
        let hz = zc as f64 / 2.0 / (mid.len() as f64 / 48000.0);
        println!("{packets} PCM packets, {:.2} s played, tone {hz:.0} Hz", left.len() as f64 / 48000.0);
        assert!((left.len() as f64 / 48000.0 - packets as f64 * FRAMES as f64 / 48000.0).abs() < 0.2);
        assert!((hz - 1000.0).abs() < 20.0, "tone {hz:.0} Hz");
    }
}
