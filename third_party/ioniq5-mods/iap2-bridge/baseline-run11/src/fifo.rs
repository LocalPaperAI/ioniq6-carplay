//! Reads the records the patched vbtd writes for every received SPP buffer: the 8-byte BT_HDR
//! (event, len, offset, layer_specific; little endian) followed by `len` payload bytes. Each record
//! is one writev of at most a few KiB, so it lands in the pipe atomically.
//!
//! The FIFO is opened read+write: holding a writer end ourselves means read() never reports EOF
//! between vbtd's per-buffer open/close cycles.

use std::io::Read;
use tokio::sync::mpsc::UnboundedSender;

pub struct Rec {
    pub event: u16,
    pub channel: u8,
    pub offset: u16,
    pub layer_specific: u16,
    pub data: Vec<u8>,
}

pub fn spawn(path: &str, tx: UnboundedSender<Rec>) -> std::io::Result<()> {
    let mut f = std::fs::OpenOptions::new().read(true).write(true).open(path)?;
    std::thread::spawn(move || {
        let mut acc: Vec<u8> = Vec::new();
        let mut buf = vec![0u8; 65536];
        loop {
            let n = match f.read(&mut buf) {
                Ok(n) => n,
                Err(e) => {
                    crate::log!("fifo read error: {e}");
                    std::thread::sleep(std::time::Duration::from_millis(200));
                    continue;
                }
            };
            acc.extend_from_slice(&buf[..n]);
            while acc.len() >= 8 {
                let u16_at = |i: usize| u16::from_le_bytes([acc[i], acc[i + 1]]);
                let (event, len, offset, ls) = (u16_at(0), u16_at(2) as usize, u16_at(4), u16_at(6));
                if acc.len() < 8 + len {
                    break;
                }
                let data = acc[8..8 + len].to_vec();
                acc.drain(..8 + len);
                let rec = Rec { event, channel: (ls & 0xff) as u8, offset, layer_specific: ls, data };
                if tx.send(rec).is_err() {
                    return;
                }
            }
        }
    });
    Ok(())
}
