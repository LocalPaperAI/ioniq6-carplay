//! The "helper" livi-cp talks to over a Unix socket (LIVI's helper daemon owns the MFi chip and the
//! iAP2 links): one JSON line per request. Only what a receiver needs from it is served here -
//! `certificate` and `sign` from the car's Apple auth chip for the AirPlay auth-setup; `subscribe` stays
//! open without events; an iAP2 `tunnel` goes to iap2bt (tunnel.rs); everything else is acknowledged.
//!
//! The chip is shared with iap2bt (which only uses it while a phone authenticates its iAP2 link) and
//! with the car's wired CarPlay; every request opens it afresh and retries once.

use std::path::Path;
use std::sync::Arc;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use iap2_mfi::AuthCoprocessor;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::Mutex;

use crate::log;
use crate::mfi::FixedCp;

pub struct Chip {
    pub dev: String,
    pub addr: u16,
}

/// iap2bt's tunnel FIFOs, or None to refuse the tunnel
#[derive(Clone)]
pub struct Tunnel(pub Option<(String, String)>);

impl Chip {
    fn with<T>(&self, what: &str, op: impl Fn(&mut FixedCp) -> Result<T, iap2_mfi::MfiError>) -> Result<T, String> {
        let mut last = String::new();
        for attempt in 0..2 {
            match FixedCp::open(&self.dev, self.addr) {
                Ok((mut cp, _)) => match op(&mut cp) {
                    Ok(v) => return Ok(v),
                    Err(e) => last = format!("{what}: {e}"),
                },
                Err(e) => last = format!("open {}: {e}", self.dev),
            }
            if attempt == 0 {
                std::thread::sleep(std::time::Duration::from_millis(200));
            }
        }
        Err(last)
    }
}

fn reply(ok: Result<serde_json::Value, String>) -> String {
    let v = match ok {
        Ok(v) => v,
        Err(e) => serde_json::json!({"ok": false, "error": e}),
    };
    format!("{v}\n")
}

async fn answer(line: &str, chip: &Arc<Mutex<Chip>>) -> Option<String> {
    let (verb, arg) = line.split_once(' ').unwrap_or((line, ""));
    match verb {
        "certificate" => {
            let chip = chip.lock().await;
            let res = tokio::task::block_in_place(|| {
                chip.with("certificate", |cp| Ok((cp.read_certificate()?, cp.protocol_major()?)))
            });
            log!("helper: certificate -> {}", match &res {
                Ok((c, m)) => format!("{} bytes, protocol {m}", c.len()),
                Err(e) => e.clone(),
            });
            Some(reply(res.map(|(c, m)| serde_json::json!({"ok": true, "data": STANDARD.encode(c), "protocolMajor": m}))))
        }
        "sign" => {
            let digest = STANDARD.decode(arg.trim()).unwrap_or_default();
            let chip = chip.lock().await;
            let t0 = std::time::Instant::now();
            let res = tokio::task::block_in_place(|| chip.with("sign", |cp| cp.generate_challenge_response(&digest)));
            log!("helper: sign {} bytes -> {} in {} ms", digest.len(), match &res {
                Ok(s) => format!("{} byte signature", s.len()),
                Err(e) => e.clone(),
            }, t0.elapsed().as_millis());
            Some(reply(res.map(|s| serde_json::json!({"ok": true, "data": STANDARD.encode(s)}))))
        }
        "subscribe" => None,
        _ => Some(reply(Ok(serde_json::json!({"ok": true})))),
    }
}

async fn serve(sock: UnixStream, chip: Arc<Mutex<Chip>>, tunnel: Tunnel) {
    let (rd, mut wr) = sock.into_split();
    let mut lines = BufReader::new(rd).lines();
    let Ok(Some(line)) = lines.next_line().await else { return };
    if let Some(arg) = line.trim().strip_prefix("tunnel") {
        // raw iAP2 bytes follow the line; the reader keeps what it has read past it
        match tunnel.0.as_ref().and_then(|(up, down)| crate::tunnel::fifos(up, down)) {
            Some(f) => f.run(lines.into_inner(), wr, arg.trim()).await,
            None => log!("helper: iAP2 tunnel inside CarPlay refused ({}) - tunnel off or no FIFOs", arg.trim()),
        }
        return;
    }
    match answer(line.trim(), &chip).await {
        Some(a) if a.is_empty() => {}
        Some(a) => {
            let _ = wr.write_all(a.as_bytes()).await;
        }
        None => {
            // a subscriber: keep the connection until it goes
            while let Ok(Some(_)) = lines.next_line().await {}
        }
    }
}

pub fn start(path: &Path, chip: Chip, tunnel: Tunnel) -> std::io::Result<()> {
    let _ = std::fs::remove_file(path);
    let listener = UnixListener::bind(path)?;
    let chip = Arc::new(Mutex::new(chip));
    tokio::spawn(async move {
        while let Ok((sock, _)) = listener.accept().await {
            tokio::spawn(serve(sock, chip.clone(), tunnel.clone()));
        }
    });
    Ok(())
}
