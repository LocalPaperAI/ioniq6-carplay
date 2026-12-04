//! The car receiver's identity from its own Bonjour advertisement. GET /info answers "455 Method Not
//! Valid In This State" on this libAirPlay, but the receiver registers `_airplay._tcp` with mdnsd on
//! every interface, TXT carrying deviceid / pk / srcvers. We send a legacy-unicast PTR query (from an
//! ephemeral port, so mdnsd answers us directly) out of the AP interface and to loopback, and read
//! the TXT + SRV records back.

use std::net::{Ipv4Addr, SocketAddrV4, UdpSocket};
use std::os::fd::AsRawFd;
use std::time::{Duration, Instant};

#[derive(Debug, Default, Clone)]
pub struct Found {
    pub instance: String,
    pub port: Option<u16>,
    pub device_id: Option<String>,
    pub public_key: Option<String>,
    pub source_version: Option<String>,
    pub txt: Vec<String>,
}

const SERVICE: &str = "_airplay._tcp.local";

pub fn query(iface_ip: Option<Ipv4Addr>) -> Result<Found, String> {
    let sock = UdpSocket::bind(SocketAddrV4::new(Ipv4Addr::UNSPECIFIED, 0)).map_err(|e| e.to_string())?;
    sock.set_read_timeout(Some(Duration::from_millis(300))).map_err(|e| e.to_string())?;
    let _ = sock.set_multicast_loop_v4(true);
    let q = build_query(SERVICE);
    let mut targets = vec![SocketAddrV4::new(Ipv4Addr::LOCALHOST, 5353)];
    if let Some(ip) = iface_ip {
        set_multicast_if(&sock, ip);
        targets.push(SocketAddrV4::new(Ipv4Addr::new(224, 0, 0, 251), 5353));
    }
    // short: this also runs when a phone connects, and the local mdnsd answers in milliseconds
    let mut found = Found::default();
    let deadline = Instant::now() + Duration::from_millis(1200);
    let mut last_send = Instant::now() - Duration::from_secs(1);
    let mut buf = [0u8; 9000];
    while Instant::now() < deadline {
        if last_send.elapsed() >= Duration::from_millis(400) {
            for t in &targets {
                let _ = sock.send_to(&q, t);
            }
            last_send = Instant::now();
        }
        let Ok((n, _)) = sock.recv_from(&mut buf) else { continue };
        parse_response(&buf[..n], &mut found);
        if found.device_id.is_some() && found.public_key.is_some() {
            return Ok(found);
        }
    }
    if found.txt.is_empty() {
        Err("no _airplay._tcp answer (tried loopback and the AP interface)".into())
    } else {
        Ok(found)
    }
}

fn set_multicast_if(sock: &UdpSocket, ip: Ipv4Addr) {
    let addr = libc::in_addr { s_addr: u32::from_ne_bytes(ip.octets()) };
    unsafe {
        libc::setsockopt(
            sock.as_raw_fd(),
            libc::IPPROTO_IP,
            libc::IP_MULTICAST_IF,
            &addr as *const _ as *const libc::c_void,
            size_of::<libc::in_addr>() as libc::socklen_t,
        );
    }
}

fn build_query(name: &str) -> Vec<u8> {
    let mut m = vec![0x13, 0x37, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0]; // id, flags, qd=1
    for label in name.split('.') {
        m.push(label.len() as u8);
        m.extend_from_slice(label.as_bytes());
    }
    m.extend_from_slice(&[0, 0, 12, 0, 1]); // root, PTR, IN
    m
}

fn read_name(msg: &[u8], mut pos: usize) -> Option<(String, usize)> {
    let mut labels = Vec::new();
    let mut end = None;
    for _ in 0..64 {
        let len = *msg.get(pos)? as usize;
        if len & 0xC0 == 0xC0 {
            let ptr = ((len & 0x3F) << 8) | *msg.get(pos + 1)? as usize;
            end.get_or_insert(pos + 2);
            pos = ptr;
            continue;
        }
        if len == 0 {
            return Some((labels.join("."), end.unwrap_or(pos + 1)));
        }
        labels.push(String::from_utf8_lossy(msg.get(pos + 1..pos + 1 + len)?).to_string());
        pos += 1 + len;
    }
    None
}

fn parse_response(msg: &[u8], out: &mut Found) {
    if msg.len() < 12 || msg[2] & 0x80 == 0 {
        return; // not a response
    }
    let count = |i: usize| u16::from_be_bytes([msg[i], msg[i + 1]]) as usize;
    let (qd, rr) = (count(4), count(6) + count(8) + count(10));
    let mut pos = 12;
    for _ in 0..qd {
        let Some((_, p)) = read_name(msg, pos) else { return };
        pos = p + 4;
    }
    for _ in 0..rr {
        let Some((name, p)) = read_name(msg, pos) else { return };
        let Some(hdr) = msg.get(p..p + 10) else { return };
        let rtype = u16::from_be_bytes([hdr[0], hdr[1]]);
        let rdlen = u16::from_be_bytes([hdr[8], hdr[9]]) as usize;
        let rdata_at = p + 10;
        let Some(rdata) = msg.get(rdata_at..rdata_at + rdlen) else { return };
        pos = rdata_at + rdlen;
        if !name.to_ascii_lowercase().contains("_airplay._tcp") {
            continue;
        }
        match rtype {
            12 => {
                if let Some((inst, _)) = read_name(msg, rdata_at) {
                    out.instance = inst;
                }
            }
            33 if rdata.len() >= 6 => out.port = Some(u16::from_be_bytes([rdata[4], rdata[5]])),
            16 => {
                let mut i = 0;
                while i < rdata.len() {
                    let l = rdata[i] as usize;
                    let Some(s) = rdata.get(i + 1..i + 1 + l) else { break };
                    let kv = String::from_utf8_lossy(s).to_string();
                    if let Some((k, v)) = kv.split_once('=') {
                        match k.to_ascii_lowercase().as_str() {
                            "deviceid" => out.device_id = Some(v.to_string()),
                            "pk" => out.public_key = Some(v.to_string()),
                            "srcvers" => out.source_version = Some(v.to_string()),
                            _ => {}
                        }
                    }
                    out.txt.push(kv);
                    i += 1 + l;
                }
            }
            _ => {}
        }
    }
}
