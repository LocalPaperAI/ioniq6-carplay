//! Broadcom bcmdhd "Android private command" ioctl (SIOCDEVPRIVATE+1 on the interface) - the only
//! way to reach driver commands such as `COUNTRY DK` on this head unit: the driver keeps its own
//! regulatory table (brcm_regdom, custom regulatory) and ignores `iw reg set` (run 7).

use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

const SIOCDEVPRIVATE_1: u64 = 0x89F1;

/// bcmdhd's android_wifi_priv_cmd for a 64-bit caller.
#[repr(C)]
struct PrivCmd {
    buf: *mut u8,
    used_len: i32,
    total_len: i32,
}

/// struct ifreq: 16-byte name + 24-byte union (we use its first member, ifr_data).
#[repr(C)]
struct IfReq {
    name: [u8; 16],
    data: *mut PrivCmd,
    _pad: [u8; 16],
}

/// Run one private command; Ok((ioctl result, reply text)).
pub fn run(iface: &str, cmd: &str) -> Result<(i32, String), String> {
    if iface.len() >= 16 || cmd.len() >= 500 {
        return Err("interface name or command too long".into());
    }
    let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM, 0) };
    if fd < 0 {
        return Err(format!("socket: {}", std::io::Error::last_os_error()));
    }
    let sock = unsafe { OwnedFd::from_raw_fd(fd) };
    let mut buf = vec![0u8; 512];
    buf[..cmd.len()].copy_from_slice(cmd.as_bytes());
    let mut pc = PrivCmd { buf: buf.as_mut_ptr(), used_len: cmd.len() as i32 + 1, total_len: buf.len() as i32 };
    let mut ifr = IfReq { name: [0; 16], data: &mut pc, _pad: [0; 16] };
    ifr.name[..iface.len()].copy_from_slice(iface.as_bytes());
    let rc = unsafe { libc::ioctl(sock.as_raw_fd(), SIOCDEVPRIVATE_1 as _, &mut ifr as *mut IfReq) };
    if rc < 0 {
        return Err(format!("ioctl: {}", std::io::Error::last_os_error()));
    }
    let end = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
    Ok((rc, String::from_utf8_lossy(&buf[..end]).trim().to_string()))
}
