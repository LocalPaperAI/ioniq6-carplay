//! Identity of the car's own CarPlay receiver (AppProjection / libAirPlay, up since boot, listening
//! on every interface). CarPlayStartSession must describe it - device id, Ed25519 public key,
//! source version, port - so we ask it directly with GET /info and read the binary plist.

use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

#[derive(Debug, Default, Clone)]
pub struct Info {
    pub port: u32,
    pub device_id: Option<String>,
    pub public_key: Option<String>,
    pub source_version: Option<String>,
    #[allow(dead_code)] // logged through Debug
    pub keys: Vec<String>,
}

pub async fn fetch(ports: &[u32]) -> Result<Info, String> {
    let mut errs = Vec::new();
    for &port in ports {
        for proto in ["RTSP/1.0", "HTTP/1.1"] {
            match tokio::time::timeout(Duration::from_secs(3), get_info(port, proto)).await {
                Ok(Ok(info)) => return Ok(info),
                Ok(Err(e)) => errs.push(format!("{port} {proto}: {e}")),
                Err(_) => errs.push(format!("{port} {proto}: timeout")),
            }
        }
    }
    Err(errs.join("; "))
}

async fn get_info(port: u32, proto: &str) -> Result<Info, String> {
    let mut s = TcpStream::connect(("127.0.0.1", port as u16)).await.map_err(|e| e.to_string())?;
    let req = format!(
        "GET /info {proto}\r\nCSeq: 1\r\nUser-Agent: AirPlay/320.20\r\nX-Apple-ProtocolVersion: 1\r\n\r\n"
    );
    s.write_all(req.as_bytes()).await.map_err(|e| e.to_string())?;

    let mut buf = Vec::new();
    let mut chunk = [0u8; 4096];
    let header_end = loop {
        let n = s.read(&mut chunk).await.map_err(|e| e.to_string())?;
        if n == 0 {
            return Err(format!("closed after {} bytes", buf.len()));
        }
        buf.extend_from_slice(&chunk[..n]);
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break p + 4;
        }
    };
    let head = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let status = head.lines().next().unwrap_or("").to_string();
    if !status.contains(" 200") {
        return Err(format!("status '{status}'"));
    }
    let len = head
        .lines()
        .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().to_string()))
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(0);
    while buf.len() < header_end + len {
        let n = s.read(&mut chunk).await.map_err(|e| e.to_string())?;
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&chunk[..n]);
    }
    let body = &buf[header_end..(header_end + len).min(buf.len())];
    let value = plist::Value::from_reader(std::io::Cursor::new(body))
        .map_err(|e| format!("plist: {e} (body {} bytes)", body.len()))?;
    let dict = value.as_dictionary().ok_or("plist is not a dictionary")?;

    let string = |k: &str| dict.get(k).and_then(|v| v.as_string()).map(str::to_string);
    let mut info = Info { port, keys: dict.keys().cloned().collect(), ..Default::default() };
    info.device_id = string("deviceID").or_else(|| string("deviceid"));
    info.source_version = string("sourceVersion").or_else(|| string("srcvers"));
    info.public_key = dict
        .get("pk")
        .and_then(|v| v.as_data())
        .map(|d| d.iter().map(|b| format!("{b:02x}")).collect())
        .or_else(|| string("pk"));
    Ok(info)
}
