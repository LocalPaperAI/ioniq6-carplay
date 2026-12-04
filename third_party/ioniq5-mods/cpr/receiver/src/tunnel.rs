//! iAP2 inside the CarPlay session, carried to iap2bt.
//!
//! Once the session runs, the phone has the car drop Bluetooth (`disableBluetooth`) and moves iAP2 into
//! the session. livi-cp hands it to the helper: `tunnel <cid> <bt mac>` on a fresh helper connection,
//! then raw iAP2 bytes both ways on that socket. Refusing it leaves the phone without iAP2: on the car
//! (2026-12-01) it sent no picture and ended the session after 27 s.
//!
//! iap2bt takes the bytes through the same two FIFOs the shim in the car's own receiver uses
//! (iap2-bridge/src/tunnel.rs has the record format):
//!   up   (us -> iap2bt): [kind u8][len u32 BE][bytes]; 1 = session started, 2 = phone data, 3 = ended
//!   down (iap2bt -> us): [len u32 BE][bytes]
//! Both are opened read+write, so neither open blocks. One tunnel at a time: a new one ends the one before.

use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::mpsc;

use crate::log;

const MAX_RECORD: usize = 1 << 20;

pub struct Fifos {
    up: Mutex<File>,
    /// where iap2bt's bytes go: the tunnel that runs now
    current: Mutex<Option<(u64, mpsc::UnboundedSender<Vec<u8>>)>>,
    next: AtomicU64,
}

impl Fifos {
    pub fn open(up: &str, down: &str) -> std::io::Result<Arc<Self>> {
        let rw = |p: &str| OpenOptions::new().read(true).write(true).open(p);
        let (up, mut down) = (rw(up)?, rw(down)?);
        let f = Arc::new(Self { up: Mutex::new(up), current: Mutex::new(None), next: AtomicU64::new(1) });
        let me = f.clone();
        std::thread::spawn(move || {
            let mut dropped = 0u64;
            loop {
                let mut h = [0u8; 4];
                if down.read_exact(&mut h).is_err() {
                    std::thread::sleep(std::time::Duration::from_millis(200));
                    continue;
                }
                let n = u32::from_be_bytes(h) as usize;
                let mut d = vec![0u8; n.min(MAX_RECORD)];
                if n > MAX_RECORD || down.read_exact(&mut d).is_err() {
                    log!("tunnel: bad record from iap2bt ({n} bytes) - iap2bt -> phone stops");
                    return;
                }
                let sent = me.current.lock().unwrap().as_ref().is_some_and(|(_, tx)| tx.send(d).is_ok());
                if !sent {
                    dropped += 1;
                    if dropped == 1 || dropped % 100 == 0 {
                        log!("tunnel: {dropped} record(s) from iap2bt with no tunnel - dropped");
                    }
                }
            }
        });
        Ok(f)
    }

    fn send_up(&self, kind: u8, data: &[u8]) -> bool {
        let mut rec = Vec::with_capacity(5 + data.len());
        rec.push(kind);
        rec.extend_from_slice(&(data.len() as u32).to_be_bytes());
        rec.extend_from_slice(data);
        self.up.lock().unwrap().write_all(&rec).is_ok()
    }

    /// carries one tunnel until either side ends it
    pub async fn run<R, W>(&self, mut rd: R, mut wr: W, what: &str)
    where
        R: AsyncRead + Unpin,
        W: AsyncWrite + Unpin,
    {
        let id = self.next.fetch_add(1, Ordering::Relaxed);
        let (tx, mut rx) = mpsc::unbounded_channel();
        *self.current.lock().unwrap() = Some((id, tx));
        if !self.send_up(1, &[]) {
            log!("tunnel {id}: cannot write to iap2bt's FIFO - closed");
            return;
        }
        log!("tunnel {id}: iAP2 inside the CarPlay session -> iap2bt ({what})");
        let (mut up, mut down, mut buf) = (0u64, 0u64, vec![0u8; 65536]);
        let why = loop {
            tokio::select! {
                r = rd.read(&mut buf) => match r {
                    Ok(0) => break "the session closed it".to_string(),
                    Err(e) => break format!("read: {e}"),
                    Ok(n) => {
                        up += 1;
                        if !tokio::task::block_in_place(|| self.send_up(2, &buf[..n])) {
                            break "iap2bt's FIFO failed".into();
                        }
                        if up <= 3 || up % 500 == 0 { log!("tunnel {id}: phone -> iap2bt {n} bytes ({up} up, {down} down)"); }
                    }
                },
                d = rx.recv() => match d {
                    None => break "a newer tunnel took over".into(),
                    Some(d) => {
                        down += 1;
                        if let Err(e) = wr.write_all(&d).await {
                            break format!("write: {e}");
                        }
                        if down <= 3 || down % 500 == 0 { log!("tunnel {id}: iap2bt -> phone {} bytes ({up} up, {down} down)", d.len()); }
                    }
                },
            }
        };
        let ours = {
            let mut cur = self.current.lock().unwrap();
            let ours = cur.as_ref().is_some_and(|(c, _)| *c == id);
            if ours {
                *cur = None;
            }
            ours
        };
        if ours {
            self.send_up(3, &[]);
        }
        log!("tunnel {id}: ended - {why} ({up} records up, {down} down)");
    }
}

static FIFOS: OnceLock<Option<Arc<Fifos>>> = OnceLock::new();

/// the FIFOs, opened once (iap2bt's own copies stay open for its lifetime too)
pub fn fifos(up: &str, down: &str) -> Option<Arc<Fifos>> {
    FIFOS
        .get_or_init(|| match Fifos::open(up, down) {
            Ok(f) => Some(f),
            Err(e) => {
                log!("tunnel: cannot open {up} / {down}: {e} - iAP2 inside the session is refused");
                None
            }
        })
        .clone()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    fn mkfifo(p: &str) {
        let c = std::ffi::CString::new(p).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0, "mkfifo {p}");
    }

    fn read_record(f: &mut File) -> (u8, Vec<u8>) {
        let mut h = [0u8; 5];
        f.read_exact(&mut h).unwrap();
        let mut d = vec![0u8; u32::from_be_bytes([h[1], h[2], h[3], h[4]]) as usize];
        f.read_exact(&mut d).unwrap();
        (h[0], d)
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn the_phones_iap2_reaches_iap2bt_and_back() {
        let dir = std::env::temp_dir().join(format!("cpr-tun-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let (up, down) = (dir.join("up").display().to_string(), dir.join("down").display().to_string());
        mkfifo(&up);
        mkfifo(&down);
        let f = Fifos::open(&up, &down).unwrap();
        // iap2bt's side
        let mut bt_up = OpenOptions::new().read(true).write(true).open(&up).unwrap();
        let mut bt_down = OpenOptions::new().read(true).write(true).open(&down).unwrap();
        // livi-cp's side of the helper socket
        let (session, ours) = tokio::io::duplex(4096);
        let (rd, wr) = tokio::io::split(ours);
        let t = tokio::spawn({
            let f = f.clone();
            async move { f.run(rd, wr, "test").await }
        });
        let (mut s_rd, mut s_wr) = tokio::io::split(session);
        assert_eq!(tokio::task::spawn_blocking({
            let mut u = bt_up.try_clone().unwrap();
            move || read_record(&mut u)
        }).await.unwrap(), (1, vec![]));
        s_wr.write_all(&[0xff, 0x5a, 0, 9]).await.unwrap();
        assert_eq!(tokio::task::spawn_blocking({
            let mut u = bt_up.try_clone().unwrap();
            move || read_record(&mut u)
        }).await.unwrap(), (2, vec![0xff, 0x5a, 0, 9]));
        bt_down.write_all(&[0, 0, 0, 3, 7, 8, 9]).unwrap();
        let mut got = [0u8; 3];
        tokio::time::timeout(std::time::Duration::from_secs(2), s_rd.read_exact(&mut got)).await.unwrap().unwrap();
        assert_eq!(got, [7, 8, 9]);
        drop(s_wr);
        drop(s_rd);
        tokio::time::timeout(std::time::Duration::from_secs(2), t).await.unwrap().unwrap();
        assert_eq!(read_record(&mut bt_up), (3, vec![]));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
