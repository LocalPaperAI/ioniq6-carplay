//! UDP capture on the AP interface - the head unit has no tcpdump. Run 25: over Wi-Fi the receiver
//! logs "Time negotiate receive error: -6722" (its timing requests to the phone's timingPort get no
//! answer), over USB timing works; this shows on the wire who sends what on the timing and
//! keep-alive ports. Every UDP datagram over IPv4/IPv6, both directions, cut to SNAP bytes, as a
//! pcap file (Ethernet link type); stops after `secs` or MAX_BYTES.

use std::io::Write;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::time::{Duration, Instant};

const SNAP: usize = 160;
const MAX_BYTES: u64 = 30 << 20;

/// The UDP datagrams of an Ethernet frame (IPv4, or IPv6 without extension headers).
fn is_udp(f: &[u8]) -> bool {
    match f.get(12..14) {
        Some([0x08, 0x00]) => f.get(14).is_some_and(|v| v >> 4 == 4) && f.get(23) == Some(&17),
        Some([0x86, 0xdd]) => f.get(20) == Some(&17),
        _ => false,
    }
}

pub fn run(iface: &str, out: &str, secs: u64) -> Result<(u64, u64), String> {
    let name = std::ffi::CString::new(iface).map_err(|e| e.to_string())?;
    let index = unsafe { libc::if_nametoindex(name.as_ptr()) };
    if index == 0 {
        return Err(format!("no interface {iface}"));
    }
    let proto = (libc::ETH_P_ALL as u16).to_be();
    let raw = unsafe { libc::socket(libc::AF_PACKET, libc::SOCK_RAW | libc::SOCK_CLOEXEC, i32::from(proto)) };
    if raw < 0 {
        return Err(format!("packet socket: {}", std::io::Error::last_os_error()));
    }
    let sock = unsafe { OwnedFd::from_raw_fd(raw) };
    let mut sll: libc::sockaddr_ll = unsafe { std::mem::zeroed() };
    sll.sll_family = libc::AF_PACKET as u16;
    sll.sll_protocol = proto;
    sll.sll_ifindex = index as i32;
    let tv = libc::timeval { tv_sec: 1, tv_usec: 0 };
    unsafe {
        if libc::bind(sock.as_raw_fd(), &sll as *const _ as *const libc::sockaddr, std::mem::size_of_val(&sll) as u32) != 0 {
            return Err(format!("bind {iface}: {}", std::io::Error::last_os_error()));
        }
        libc::setsockopt(sock.as_raw_fd(), libc::SOL_SOCKET, libc::SO_RCVTIMEO, &tv as *const _ as *const libc::c_void,
                         std::mem::size_of_val(&tv) as u32);
    }
    let mut w = std::io::BufWriter::new(std::fs::File::create(out).map_err(|e| format!("{out}: {e}"))?);
    // pcap global header: magic, v2.4, tz 0, sigfigs 0, snaplen, LINKTYPE_ETHERNET
    let mut hdr = Vec::with_capacity(24);
    for v in [0xa1b2_c3d4u32] { hdr.extend_from_slice(&v.to_le_bytes()); }
    hdr.extend_from_slice(&2u16.to_le_bytes());
    hdr.extend_from_slice(&4u16.to_le_bytes());
    for v in [0u32, 0, SNAP as u32, 1] { hdr.extend_from_slice(&v.to_le_bytes()); }
    w.write_all(&hdr).map_err(|e| e.to_string())?;
    let (start, mut last_flush) = (Instant::now(), Instant::now());
    let (mut kept, mut bytes) = (0u64, 24u64);
    let mut buf = vec![0u8; 65536];
    while start.elapsed() < Duration::from_secs(secs) && bytes < MAX_BYTES {
        let n = unsafe { libc::recv(sock.as_raw_fd(), buf.as_mut_ptr() as *mut libc::c_void, buf.len(), 0) };
        if n > 0 && is_udp(&buf[..n as usize]) {
            let n = n as usize;
            let cap = n.min(SNAP);
            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default();
            let mut rec = Vec::with_capacity(16 + cap);
            for v in [now.as_secs() as u32, now.subsec_micros(), cap as u32, n as u32] { rec.extend_from_slice(&v.to_le_bytes()); }
            rec.extend_from_slice(&buf[..cap]);
            w.write_all(&rec).map_err(|e| e.to_string())?;
            kept += 1;
            bytes += rec.len() as u64;
        }
        if last_flush.elapsed() >= Duration::from_secs(1) {
            let _ = w.flush();
            last_flush = Instant::now();
        }
    }
    w.flush().map_err(|e| e.to_string())?;
    Ok((kept, bytes))
}

#[cfg(test)]
mod tests {
    use super::is_udp;

    #[test]
    fn picks_udp_only() {
        let mut v4 = vec![0u8; 42];
        v4[12..14].copy_from_slice(&[0x08, 0x00]);
        v4[14] = 0x45;
        v4[23] = 17;
        assert!(is_udp(&v4));
        v4[23] = 6;
        assert!(!is_udp(&v4));
        let mut v6 = vec![0u8; 62];
        v6[12..14].copy_from_slice(&[0x86, 0xdd]);
        v6[20] = 17;
        assert!(is_udp(&v6));
        v6[20] = 6;
        assert!(!is_udp(&v6));
        assert!(!is_udp(&[0u8; 10]));
    }
}
