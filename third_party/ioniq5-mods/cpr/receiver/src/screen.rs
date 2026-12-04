//! The phone's screen stream -> the car's own decoder and sink.
//!
//! The stream (one TCP connection per screen) is LIVI's livi-screen-stream format: a 128-byte header
//! (body size LE u32, opcode), opcode 1 = the codec config (an `avcC` atom), opcode 0 = a frame sealed
//! with ChaCha20-Poly1305 (nonce = a per-connection counter, the header is the AAD). The frames are
//! AVC (length-prefixed NAL units); the unit's h264parse is fed Annex-B on stdin of
//! `gst-launch-1.0 fdsrc ! <conf video>`, which is the pipeline the car's own CarPlay uses
//! (`h264parse ! mfxdecode ! mfxsink ivi-surface-id=4010`).

use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use livi_crypto::{ChaCha, TAG_LEN, nonce64};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::process::{Child, ChildStdin, Command};

use crate::conf::Conf;
use crate::log;

pub const HEADER_LEN: usize = 128;
const OP_FRAME: u8 = 0;
const OP_CONFIG: u8 = 1;
const MAX_BODY: usize = 8 * 1024 * 1024;

#[derive(Debug, PartialEq)]
pub enum Out {
    Config(Vec<u8>),
    Frame(Vec<u8>),
}

/// the framing and decryption of LIVI's livi-screen-stream, without its glib main loop
pub struct Parser {
    key: ChaCha,
    counter: u64,
    acc: Vec<u8>,
}

impl Parser {
    pub fn new(key: [u8; 32]) -> Self {
        Self { key: ChaCha::new(&key), counter: 0, acc: Vec::new() }
    }

    pub fn push(&mut self, chunk: &[u8]) -> Result<Vec<Out>, usize> {
        self.acc.extend_from_slice(chunk);
        let mut out = Vec::new();
        let mut at = 0;
        loop {
            let left = self.acc.len() - at;
            if left < HEADER_LEN {
                break;
            }
            let m = &self.acc[at..];
            let body = u32::from_le_bytes([m[0], m[1], m[2], m[3]]) as usize;
            if body > MAX_BODY {
                return Err(body);
            }
            if left < HEADER_LEN + body {
                break;
            }
            let op = m[4];
            let (header, rest) = self.acc[at..].split_at_mut(HEADER_LEN);
            let b = &mut rest[..body];
            if op == OP_CONFIG {
                out.push(Out::Config(avcc_atom(b).to_vec()));
            } else if op == OP_FRAME {
                if b.len() >= TAG_LEN {
                    match self.key.open_in_place(&nonce64(self.counter), b, header) {
                        Some(plain) => {
                            self.counter += 1;
                            out.push(Out::Frame(plain.to_vec()));
                        }
                        None => log!("screen: frame {} failed authentication - dropped", self.counter),
                    }
                } else {
                    out.push(Out::Frame(b.to_vec()));
                }
            }
            at += HEADER_LEN + body;
        }
        self.acc.drain(..at);
        Ok(out)
    }
}

/// the avcC record inside a config body (it may carry a box header in front)
fn avcc_atom(body: &[u8]) -> &[u8] {
    body.windows(4).position(|w| w == b"avcC").map_or(body, |i| &body[i + 4..])
}

const START: [u8; 4] = [0, 0, 0, 1];

/// SPS/PPS of an avcC record as Annex-B, and the NAL length size its frames use
pub fn avcc_to_annexb(avcc: &[u8]) -> Option<(Vec<u8>, usize)> {
    if avcc.len() < 7 || avcc[0] != 1 {
        return None;
    }
    let len_size = (avcc[4] & 3) as usize + 1;
    let mut out = Vec::new();
    let mut p = 5;
    let n_sps = (avcc[p] & 0x1f) as usize;
    p += 1;
    for _ in 0..n_sps {
        let n = u16::from_be_bytes([*avcc.get(p)?, *avcc.get(p + 1)?]) as usize;
        out.extend_from_slice(&START);
        out.extend_from_slice(avcc.get(p + 2..p + 2 + n)?);
        p += 2 + n;
    }
    let n_pps = *avcc.get(p)? as usize;
    p += 1;
    for _ in 0..n_pps {
        let n = u16::from_be_bytes([*avcc.get(p)?, *avcc.get(p + 1)?]) as usize;
        out.extend_from_slice(&START);
        out.extend_from_slice(avcc.get(p + 2..p + 2 + n)?);
        p += 2 + n;
    }
    Some((out, len_size))
}

/// length-prefixed NAL units as Annex-B; None unless the lengths add up to the frame exactly
fn avc_to_annexb(frame: &[u8], len_size: usize) -> Option<Vec<u8>> {
    let mut out = Vec::with_capacity(frame.len() + 16);
    let mut p = 0;
    while p < frame.len() {
        let mut n = 0usize;
        for i in 0..len_size {
            n = (n << 8) | *frame.get(p + i)? as usize;
        }
        p += len_size;
        if n == 0 || p + n > frame.len() {
            return None;
        }
        out.extend_from_slice(&START);
        out.extend_from_slice(&frame[p..p + n]);
        p += n;
    }
    Some(out)
}

/// a frame as Annex-B. The phone sends length-prefixed NAL units (the avcC says how long the prefix
/// is). A first NAL unit of 256-511 bytes starts with 00 00 01, which looks like an Annex-B start
/// code: guessing from the first bytes passed such frames on unconverted, and the decoder made a
/// smeared picture of them (car, 2026-12-01). So a frame counts as Annex-B only when it does not
/// parse as length-prefixed.
pub fn frame_to_annexb(frame: &[u8], len_size: usize) -> Vec<u8> {
    if let Some(out) = avc_to_annexb(frame, len_size) {
        return out;
    }
    frame.to_vec()
}

/// an access unit delimiter: written after each frame, so h264parse knows the frame is complete and
/// passes it on now, not when the next frame comes (the phone sends frames only when the picture changes)
pub const AUD: [u8; 6] = [0, 0, 0, 1, 9, 0xf0];

/// the stream's H.264 profile as GStreamer names it, from the avcC record (profile_idc, constraint flags).
/// The car's decoder (mfxdecode) takes four profiles; the caps after fdsrc must name one, or GStreamer
/// 1.8 finds them unfixed and never prerolls (car, 2026-12-01: "Output caps are unfixed: ...
/// profile=(string){ constrained-baseline, baseline, main, high }").
pub fn h264_profile(avcc: &[u8]) -> (&'static str, bool) {
    match (avcc.get(1).copied().unwrap_or(0), avcc.get(2).copied().unwrap_or(0)) {
        (66, c) if c & 0x40 != 0 => ("constrained-baseline", true),
        (66, _) => ("baseline", true),
        (77, _) => ("main", true),
        (100, _) => ("high", true),
        _ => ("high", false),
    }
}

/// is there an IDR slice (type 5) in this Annex-B access unit
pub fn has_idr(annexb: &[u8]) -> bool {
    annexb.windows(5).any(|w| w[..4] == START && w[4] & 0x1f == 5)
}

pub struct Screen {
    pub frames: AtomicU64,
}

/// a copy of the screen stream for the desk, capped: `<dir>/cpr-screen-annexb.log` is exactly what the
/// decoder gets (decode it with any H.264 decoder), `cpr-screen-frames.log` the phone's frames as they
/// came ([kind u8: 1 config, 0 frame][len u32 BE][bytes]). Named .log so the Logs page exports them.
struct Dump {
    annexb: Option<std::fs::File>,
    frames: Option<std::fs::File>,
    left: u64,
}

impl Dump {
    fn open(conf: &Conf) -> Self {
        let mk = |n: &str| if conf.screen_dump_mb == 0 { None } else { std::fs::File::create(format!("{}/{n}", conf.logdir)).ok() };
        let d = Self { annexb: mk("cpr-screen-annexb.log"), frames: mk("cpr-screen-frames.log"), left: conf.screen_dump_mb * 1024 * 1024 };
        if d.annexb.is_some() {
            log!("screen: recording the stream to {}/cpr-screen-*.log (up to {} MB each)", conf.logdir, conf.screen_dump_mb);
        }
        d
    }

    fn decoder(&mut self, b: &[u8]) {
        use std::io::Write;
        if let Some(f) = self.annexb.as_mut() {
            if (b.len() as u64) > self.left {
                self.annexb = None;
                self.frames = None;
                log!("screen: stream recording full - stopped");
                return;
            }
            self.left -= b.len() as u64;
            let _ = f.write_all(b);
        }
    }

    fn phone(&mut self, kind: u8, b: &[u8]) {
        use std::io::Write;
        if let Some(f) = self.frames.as_mut() {
            let mut h = vec![kind];
            h.extend_from_slice(&(b.len() as u32).to_be_bytes());
            let _ = f.write_all(&h).and_then(|_| f.write_all(b));
        }
    }
}

fn spawn_decoder(conf: &Conf, profile: &str) -> std::io::Result<Child> {
    // GStreamer 1.8: a capsfilter after fdsrc (no caps of its own) must name fixed caps, or the pipeline
    // never prerolls ("Filter caps do not completely specify the output format"): what the decoder
    // takes narrows them, so the profile is named too; h264parse then takes the real size from the SPS.
    // No alignment: fdsrc reads whatever arrives.
    // -v: the caps each element settles on (the phone's resolution and frame rate) go to the log
    let mut args: Vec<String> = vec!["-v".into(), "fdsrc".into(), "fd=0".into(), "!".into(),
        format!("video/x-h264,stream-format=byte-stream,profile={profile},width={},height={},framerate={}/1",
                conf.width, conf.height, conf.fps),
        "!".into()];
    args.extend(conf.video.split_whitespace().map(str::to_string));
    log!("screen: {} {}", conf.gst, args.join(" "));
    let gst_log = std::fs::OpenOptions::new().create(true).append(true).open(format!("{}/cpr-screen-gst.log", conf.logdir))?;
    Command::new(&conf.gst)
        .args(&args)
        .env("XDG_RUNTIME_DIR", "/var/run/user/root")
        .env("LIBVA_DRIVER_NAME", "iHD")
        .env("LIBVA_DRIVERS_PATH", "/usr/lib")
        .stdin(Stdio::piped())
        .stdout(Stdio::from(gst_log.try_clone()?))
        .stderr(Stdio::from(gst_log))
        .kill_on_drop(true)
        .spawn()
}

/// accepts the phone's screen connection on `listener` and plays it; `on_first` runs at the first
/// key frame (the receiver brings the surface to the foreground then). `want_key` asks the phone for a
/// key frame: it sends one at the start and then only when asked, so a decoder that had to start again
/// would otherwise wait for good (car, 2026-12-01).
pub async fn serve(listener: TcpListener, key: [u8; 32], conf: Arc<Conf>, screen: Arc<Screen>,
                   on_first: Arc<dyn Fn() + Send + Sync>, want_key: Arc<dyn Fn() + Send + Sync>) {
    loop {
        let Ok((mut sock, peer)) = listener.accept().await else { return };
        let _ = sock.set_nodelay(true);
        log!("screen: data connection from {peer}");
        let mut parser = Parser::new(key);
        let mut dump = Dump::open(&conf);
        let mut child: Option<Child> = None;
        let mut stdin: Option<ChildStdin> = None;
        let mut config: Option<(Vec<u8>, usize)> = None;
        let mut profile = "high";
        let mut started = false;
        let mut first = true;
        // decoder starts in this connection, and when the last key frame was asked for
        let (mut starts, mut asked) = (0u32, None::<std::time::Instant>);
        let mut buf = vec![0u8; 256 * 1024];
        loop {
            let n = match tokio::time::timeout(std::time::Duration::from_secs(3), sock.read(&mut buf)).await {
                Ok(Ok(0)) | Ok(Err(_)) => break,
                Ok(Ok(n)) => n,
                Err(_) => {
                    // nothing for 3 s: fine while a picture shows (the phone sends only changes), not before one
                    if config.is_some() && !started && asked.is_none_or(|t| t.elapsed().as_secs() >= 3) {
                        log!("screen: no key frame yet, 3 s after the codec config - asking the phone");
                        want_key();
                        asked = Some(std::time::Instant::now());
                    }
                    continue;
                }
            };
            let outs = match parser.push(&buf[..n]) {
                Ok(o) => o,
                Err(size) => {
                    log!("screen: implausible body size {size} - dropping the connection");
                    break;
                }
            };
            for o in outs {
                match o {
                    Out::Config(avcc) => match { dump.phone(1, &avcc); avcc_to_annexb(&avcc) } {
                        Some(c) => {
                            let (p, known) = h264_profile(&avcc);
                            log!("screen: codec config ({} bytes avcC, NAL length {}, profile_idc {} -> {p}{})", avcc.len(), c.1,
                                 avcc.get(1).copied().unwrap_or(0), if known { "" } else { ", not one the decoder lists - trying it" });
                            profile = p;
                            config = Some(c);
                            started = false;
                        }
                        None => log!("screen: config not understood ({} bytes)", avcc.len()),
                    },
                    Out::Frame(f) => {
                        dump.phone(0, &f);
                        let Some((params, len_size)) = &config else { continue };
                        let au = frame_to_annexb(&f, *len_size);
                        if !started {
                            if !has_idr(&au) {
                                // the decoder starts at a key frame, after the parameter sets; ask again every 2 s
                                if asked.is_none_or(|t| t.elapsed().as_secs() >= 2) {
                                    log!("screen: waiting for a key frame - asking the phone");
                                    want_key();
                                    asked = Some(std::time::Instant::now());
                                }
                                continue;
                            }
                            if child.as_mut().is_none_or(|c| c.try_wait().ok().flatten().is_some()) {
                                starts += 1;
                                if starts > 5 {
                                    if starts == 6 {
                                        log!("screen: the decoder failed 5 times - giving up on this connection (see cpr-screen-gst.log)");
                                    }
                                    continue;
                                }
                                match spawn_decoder(&conf, profile) {
                                    Ok(mut c) => {
                                        stdin = c.stdin.take();
                                        child = Some(c);
                                    }
                                    Err(e) => {
                                        log!("screen: cannot start the decoder: {e}");
                                        continue;
                                    }
                                }
                            }
                            dump.decoder(params);
                            if let Some(si) = stdin.as_mut()
                                && si.write_all(params).await.is_err()
                            {
                                stdin = None;
                            }
                            started = true;
                            asked = None;
                            if first {
                                log!("screen: first key frame ({} bytes) - decoding", au.len());
                                on_first();
                                first = false;
                            } else {
                                log!("screen: key frame ({} bytes) - decoder {starts} running", au.len());
                            }
                        }
                        dump.decoder(&au);
                        dump.decoder(&AUD);
                        let ok = match stdin.as_mut() {
                            Some(si) => si.write_all(&au).await.is_ok() && si.write_all(&AUD).await.is_ok(),
                            None => false,
                        };
                        if !ok {
                            let status = child.as_mut().and_then(|c| c.try_wait().ok().flatten());
                            log!("screen: the decoder went away ({}) - restarting at the next key frame, asking the phone for one",
                                 status.map_or("still running, its input closed".into(), |s| s.to_string()));
                            stdin = None;
                            started = false;
                            want_key();
                            asked = Some(std::time::Instant::now());
                        }
                        let k = screen.frames.fetch_add(1, Ordering::Relaxed) + 1;
                        if k == 1 || k % 1800 == 0 {
                            log!("screen: {k} frames");
                        }
                    }
                }
            }
        }
        log!("screen: connection closed after {} frames", screen.frames.load(Ordering::Relaxed));
        drop(stdin);
        if let Some(mut c) = child {
            let _ = c.kill().await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use livi_crypto::chacha_seal;

    const KEY: [u8; 32] = [9; 32];

    fn sealed(counter: u64, plain: &[u8]) -> Vec<u8> {
        let mut h = vec![0u8; HEADER_LEN];
        h[..4].copy_from_slice(&((plain.len() + TAG_LEN) as u32).to_le_bytes());
        h[4] = OP_FRAME;
        let body = chacha_seal(&KEY, &nonce64(counter), plain, &h);
        h.extend(body);
        h
    }

    fn avcc() -> Vec<u8> {
        // version 1, profile/compat/level, NAL length 4, 1 SPS of 3 bytes, 1 PPS of 2 bytes
        vec![1, 0x64, 0, 0x1f, 0xff, 0xe1, 0, 3, 0x67, 0xaa, 0xbb, 1, 0, 2, 0x68, 0xcc]
    }

    #[test]
    fn config_and_frames_come_out_decrypted_across_chunk_boundaries() {
        let mut p = Parser::new(KEY);
        let mut cfg = vec![0u8; HEADER_LEN];
        let mut body = vec![0, 0, 0, 0];
        body.extend_from_slice(b"avcC");
        body.extend(avcc());
        cfg[..4].copy_from_slice(&(body.len() as u32).to_le_bytes());
        cfg[4] = OP_CONFIG;
        cfg.extend(body);
        let mut all = cfg;
        all.extend(sealed(0, &[0, 0, 0, 2, 0x65, 0x88]));
        all.extend(sealed(1, &[0, 0, 0, 1, 0x41]));
        let mut outs = Vec::new();
        for c in all.chunks(11) {
            outs.extend(p.push(c).unwrap());
        }
        assert_eq!(outs, vec![Out::Config(avcc()), Out::Frame(vec![0, 0, 0, 2, 0x65, 0x88]), Out::Frame(vec![0, 0, 0, 1, 0x41])]);
    }

    #[test]
    fn avc_becomes_annexb() {
        let (params, n) = avcc_to_annexb(&avcc()).unwrap();
        assert_eq!(n, 4);
        assert_eq!(params, vec![0, 0, 0, 1, 0x67, 0xaa, 0xbb, 0, 0, 0, 1, 0x68, 0xcc]);
        let f = frame_to_annexb(&[0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 1, 0x06], 4);
        assert_eq!(f, vec![0, 0, 0, 1, 0x65, 0x88, 0, 0, 0, 1, 0x06]);
        assert!(has_idr(&f));
        assert!(!has_idr(&frame_to_annexb(&[0, 0, 0, 1, 0x41], 4)));
        // a first NAL unit of 300 bytes: its length prefix 00 00 01 2c looks like a start code
        let mut big = vec![0, 0, 1, 0x2c, 0x41];
        big.extend(std::iter::repeat_n(0x9a, 299));
        let mut want = vec![0, 0, 0, 1, 0x41];
        want.extend(std::iter::repeat_n(0x9a, 299));
        assert_eq!(frame_to_annexb(&big, 4), want);
        // real Annex-B (does not parse as length-prefixed) passes through
        assert_eq!(frame_to_annexb(&[0, 0, 0, 1, 0x65, 0x88, 0x84], 4), vec![0, 0, 0, 1, 0x65, 0x88, 0x84]);
    }

    #[test]
    fn the_profile_comes_from_the_avcc_record() {
        assert_eq!(h264_profile(&avcc()), ("high", true));
        assert_eq!(h264_profile(&[1, 66, 0xc0, 31]), ("constrained-baseline", true));
        assert_eq!(h264_profile(&[1, 66, 0x80, 31]), ("baseline", true));
        assert_eq!(h264_profile(&[1, 77, 0x40, 31]), ("main", true));
        assert_eq!(h264_profile(&[1, 110, 0, 31]), ("high", false));
    }

    #[test]
    fn a_bad_tag_is_dropped_and_the_next_frame_still_decrypts() {
        let mut p = Parser::new(KEY);
        let mut bad = sealed(0, b"one");
        *bad.last_mut().unwrap() ^= 1;
        assert!(p.push(&bad).unwrap().is_empty());
        assert_eq!(p.push(&sealed(0, b"two")).unwrap(), vec![Out::Frame(b"two".to_vec())]);
    }
}

/// End to end with real H.264 and the unit's own GStreamer on the build host (ignored by default):
///   CPR_TEST_H264=<annex-b file> CPR_TEST_GST=<wrapper running the unit's gst-launch-1.0> \
///   CPR_TEST_OUT=<dir> cargo test --release -- --ignored real_h264
/// The stream is wrapped as the phone sends it (avcC config, sealed AVC frames); the decoder writes JPEGs.
#[cfg(test)]
mod real {
    use super::*;
    use std::sync::atomic::AtomicU64;
    use tokio::io::AsyncWriteExt;

    fn nals(d: &[u8]) -> Vec<&[u8]> {
        let mut starts = Vec::new();
        let mut i = 0;
        while i + 3 <= d.len() {
            if d[i] == 0 && d[i + 1] == 0 && d[i + 2] == 1 {
                starts.push(i + 3);
                i += 3;
            } else {
                i += 1;
            }
        }
        let mut out = Vec::new();
        for (k, &s) in starts.iter().enumerate() {
            let mut e = starts.get(k + 1).map_or(d.len(), |&n| n - 3);
            while e > s && d[e - 1] == 0 {
                e -= 1;
            }
            out.push(&d[s..e]);
        }
        out
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    #[ignore]
    async fn real_h264_reaches_the_units_decoder() {
        let (Ok(src), Ok(gst), Ok(out)) = (std::env::var("CPR_TEST_H264"), std::env::var("CPR_TEST_GST"), std::env::var("CPR_TEST_OUT")) else {
            panic!("set CPR_TEST_H264, CPR_TEST_GST, CPR_TEST_OUT");
        };
        let data = std::fs::read(&src).unwrap();
        let all = nals(&data);
        let sps = all.iter().find(|n| n[0] & 0x1f == 7).unwrap();
        let pps = all.iter().find(|n| n[0] & 0x1f == 8).unwrap();
        let mut avcc = vec![1, sps[1], sps[2], sps[3], 0xff, 0xe1];
        avcc.extend((sps.len() as u16).to_be_bytes());
        avcc.extend_from_slice(sps);
        avcc.push(1);
        avcc.extend((pps.len() as u16).to_be_bytes());
        avcc.extend_from_slice(pps);
        // access units split at the delimiters, as AVC frames without AUD/SPS/PPS
        let mut frames: Vec<Vec<u8>> = Vec::new();
        for n in &all {
            match n[0] & 0x1f {
                9 => frames.push(Vec::new()),
                7 | 8 => {}
                _ => {
                    if frames.is_empty() {
                        frames.push(Vec::new());
                    }
                    let f = frames.last_mut().unwrap();
                    f.extend((n.len() as u32).to_be_bytes());
                    f.extend_from_slice(n);
                }
            }
        }
        frames.retain(|f| !f.is_empty());
        // each frame starts with a 301-byte SEI (user data, ignored by decoders): its length prefix
        // 00 00 01 2d looks like an Annex-B start code, as a first NAL unit of 256-511 bytes did on the car
        let mut sei: Vec<u8> = vec![0x06, 0x05, 0xff, 41]; // payload size 296 = 255 + 41
        sei.extend(std::iter::repeat_n(0x55u8, 296));
        sei.push(0x80);
        for f in frames.iter_mut() {
            let mut g = (sei.len() as u32).to_be_bytes().to_vec();
            g.extend_from_slice(&sei);
            g.extend_from_slice(f);
            *f = g;
        }
        std::fs::create_dir_all(&out).unwrap();
        let conf_path = format!("{out}/cpr.conf");
        std::fs::write(&conf_path, format!(
            // the profile filter stands in for the car's mfxdecode, which takes only these four
            "gst={gst}\nrun={out}\nlogdir={out}\nvideo=h264parse ! video/x-h264,profile=(string){{constrained-baseline,baseline,main,high}} ! avdec_h264 ! videoconvert ! jpegenc ! multifilesink location={out}/frame%05d.jpg\n"
        )).unwrap();
        let conf = Arc::new(crate::conf::load(&conf_path));
        let key = [0x5au8; 32];
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let screen = Arc::new(Screen { frames: AtomicU64::new(0) });
        let firsts = Arc::new(AtomicU64::new(0));
        let f2 = firsts.clone();
        tokio::spawn(serve(listener, key, conf, screen.clone(), Arc::new(move || { f2.fetch_add(1, Ordering::Relaxed); }), Arc::new(|| {})));
        let mut sock = tokio::net::TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let mut cfg = vec![0u8; HEADER_LEN];
        let mut body = vec![0, 0, 0, 0];
        body.extend_from_slice(b"avcC");
        body.extend(&avcc);
        cfg[..4].copy_from_slice(&(body.len() as u32).to_le_bytes());
        cfg[4] = OP_CONFIG;
        cfg.extend(body);
        sock.write_all(&cfg).await.unwrap();
        for (i, f) in frames.iter().enumerate() {
            let mut h = vec![0u8; HEADER_LEN];
            h[..4].copy_from_slice(&((f.len() + TAG_LEN) as u32).to_le_bytes());
            h[4] = OP_FRAME;
            let sealed = livi_crypto::chacha_seal(&key, &nonce64(i as u64), f, &h);
            h.extend(sealed);
            sock.write_all(&h).await.unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
        }
        tokio::time::sleep(std::time::Duration::from_secs(4)).await;
        let jpgs = std::fs::read_dir(&out).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().ends_with(".jpg")).count();
        println!("{} frames sent, {} counted, {} key-frame starts, {jpgs} pictures decoded", frames.len(),
                 screen.frames.load(Ordering::Relaxed), firsts.load(Ordering::Relaxed));
        assert_eq!(screen.frames.load(Ordering::Relaxed), frames.len() as u64);
        assert_eq!(firsts.load(Ordering::Relaxed), 1);
        assert!(jpgs as f64 >= frames.len() as f64 * 0.9, "only {jpgs} of {} frames decoded", frames.len());
    }
}
