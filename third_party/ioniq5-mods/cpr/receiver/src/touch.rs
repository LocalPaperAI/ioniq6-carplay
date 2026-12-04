//! Touches straight from the touchscreen's evdev device (root reads /dev/input). The compositor hands
//! touches to the topmost surface, which is the video sink's and ignores them, so the HMI underneath
//! gets nothing while our screen is in front; nothing is grabbed, so the HMI works as soon as it is.
//! Multi-touch (type B slots) and single-touch (ABS_X/ABS_Y + BTN_TOUCH) devices both work; the axis
//! ranges come from EVIOCGABS. Each report is the first two contacts, normalised to 0..1.

use std::fs::File;
use std::io::Read;
use std::os::fd::AsRawFd;

use livi_cp::stack::Touch;
use tokio::sync::mpsc;

use crate::log;

const EV_SYN: u16 = 0;
const EV_KEY: u16 = 1;
const EV_ABS: u16 = 3;
const SYN_REPORT: u16 = 0;
const BTN_TOUCH: u16 = 0x14a;
const ABS_X: u16 = 0;
const ABS_Y: u16 = 1;
const ABS_MT_SLOT: u16 = 0x2f;
const ABS_MT_POSITION_X: u16 = 0x35;
const ABS_MT_POSITION_Y: u16 = 0x36;
const ABS_MT_TRACKING_ID: u16 = 0x39;
const INPUT_PROP_DIRECT: u32 = 1;
const SLOTS: usize = 2;

/// a sysfs capability bitmap ("abs", "properties": hex words, most significant first) has `bit`
fn has_bit(words: &str, bit: u32) -> bool {
    let w: Vec<&str> = words.split_whitespace().rev().collect();
    let (i, b) = ((bit / 64) as usize, bit % 64);
    w.get(i).and_then(|x| u64::from_str_radix(x, 16).ok()).is_some_and(|v| v >> b & 1 == 1)
}

/// the first direct-input device with absolute X/Y
pub fn find() -> Option<String> {
    let mut found: Vec<String> = Vec::new();
    for e in std::fs::read_dir("/sys/class/input").ok()?.flatten() {
        let name = e.file_name().to_string_lossy().to_string();
        if !name.starts_with("event") {
            continue;
        }
        let dev = e.path().join("device");
        let read = |f: &str| std::fs::read_to_string(dev.join(f)).unwrap_or_default();
        let abs = read("capabilities/abs");
        let direct = has_bit(&read("properties"), INPUT_PROP_DIRECT);
        if direct && (has_bit(&abs, ABS_MT_POSITION_X.into()) || has_bit(&abs, ABS_X.into())) {
            log!("touch: {name} = {:?} (direct, abs {})", read("name").trim(), abs.trim());
            found.push(name);
        }
    }
    found.sort();
    found.first().map(|n| format!("/dev/input/{n}"))
}

/// EVIOCGABS(axis): min and max
fn range(f: &File, axis: u16) -> Option<(i32, i32)> {
    let mut info = [0i32; 6];
    let req: libc::c_ulong = (2 << 30) | (24 << 16) | ((b'E' as libc::c_ulong) << 8) | (0x40 + axis as libc::c_ulong);
    let r = unsafe { libc::ioctl(f.as_raw_fd(), req as _, info.as_mut_ptr()) };
    (r >= 0 && info[2] > info[1]).then_some((info[1], info[2]))
}

/// reads the device on its own thread; every report goes to `tx`
pub fn start(path: String, flip: (bool, bool), tx: mpsc::UnboundedSender<Vec<Touch>>) {
    std::thread::spawn(move || {
        let mut f = match File::open(&path) {
            Ok(f) => f,
            Err(e) => return log!("touch: cannot open {path}: {e}"),
        };
        let mt = range(&f, ABS_MT_POSITION_X).is_some();
        let (xa, ya) = if mt { (ABS_MT_POSITION_X, ABS_MT_POSITION_Y) } else { (ABS_X, ABS_Y) };
        let rx = range(&f, xa).unwrap_or((0, 32767));
        let ry = range(&f, ya).unwrap_or((0, 32767));
        log!("touch: reading {path} ({}), x {}..{}, y {}..{}", if mt { "multi-touch" } else { "single-touch" }, rx.0, rx.1, ry.0, ry.1);
        let norm = |v: i32, (lo, hi): (i32, i32), flip: bool| {
            let n = ((v - lo) as f64 / (hi - lo) as f64).clamp(0.0, 1.0);
            if flip { 1.0 - n } else { n }
        };
        let mut slot = 0usize;
        let mut pos = [(0i32, 0i32); SLOTS];
        let mut down = [false; SLOTS];
        let mut changed = false;
        let mut ev = [0u8; 24];
        let mut reports = 0u64;
        while f.read_exact(&mut ev).is_ok() {
            let typ = u16::from_ne_bytes([ev[16], ev[17]]);
            let code = u16::from_ne_bytes([ev[18], ev[19]]);
            let value = i32::from_ne_bytes([ev[20], ev[21], ev[22], ev[23]]);
            match (typ, code) {
                (EV_ABS, ABS_MT_SLOT) => slot = value.max(0) as usize,
                (EV_ABS, ABS_MT_TRACKING_ID) if slot < SLOTS => { down[slot] = value >= 0; changed = true; }
                (EV_ABS, c) if c == xa && slot < SLOTS => { pos[if mt { slot } else { 0 }].0 = value; changed = true; }
                (EV_ABS, c) if c == ya && slot < SLOTS => { pos[if mt { slot } else { 0 }].1 = value; changed = true; }
                (EV_KEY, BTN_TOUCH) if !mt => { down[0] = value != 0; changed = true; }
                (EV_SYN, SYN_REPORT) if changed => {
                    changed = false;
                    let touches: Vec<Touch> = (0..SLOTS)
                        .map(|i| Touch { x: norm(pos[i].0, rx, flip.0), y: norm(pos[i].1, ry, flip.1), down: down[i] })
                        .collect();
                    reports += 1;
                    if reports <= 3 || reports % 500 == 0 {
                        log!("touch: report {reports}: {:.3},{:.3} {}", touches[0].x, touches[0].y, if touches[0].down { "down" } else { "up" });
                    }
                    if tx.send(touches).is_err() {
                        return;
                    }
                }
                _ => {}
            }
        }
        log!("touch: {path} closed");
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sysfs_bitmaps() {
        assert!(has_bit("3", 0) && has_bit("3", 1) && !has_bit("3", 2));
        // a multi-touch panel: X, Y, MT_SLOT, MT_POSITION_X/Y, MT_TRACKING_ID in the lowest word
        let mt = "260800000000003";
        assert!(has_bit(mt, 0x35) && has_bit(mt, 0x36) && has_bit(mt, 0x39) && has_bit(mt, 0) && !has_bit(mt, 2));
        assert!(has_bit("1 0", 64) && !has_bit("1 0", 0));
        assert!(has_bit("2", INPUT_PROP_DIRECT));
    }
}
