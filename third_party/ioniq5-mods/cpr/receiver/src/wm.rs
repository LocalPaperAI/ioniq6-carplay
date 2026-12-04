//! The window manager, through cpr_wm (the unit's libivi-window-manager-api; see native/cpr_wm.c).
//!
//! Our surface has no app behind it, so the HMI never brings it to the front: we ask for it when the
//! phone's screen plays, and hand the screen back when it stops. The window manager does not do that
//! by itself - a surface that leaves the front with nothing asked leaves a black screen (VM, 2026-11-30)
//! - so cpr_on.sh notes which surface was in front (`<run>/fg.prev`, from the DLT trace) and we ask for
//! that one again; cpr_off.sh does the same.

use std::process::Command;

use crate::conf::Conf;
use crate::log;

fn run(conf: &Conf, args: &[String]) {
    match Command::new(&conf.wm).args(args).env("XDG_RUNTIME_DIR", "/var/run/user/root").output() {
        Ok(o) => log!("wm: {} -> {}{}", args.join(" "), String::from_utf8_lossy(&o.stdout).trim(),
                      String::from_utf8_lossy(&o.stderr).trim()),
        Err(e) => log!("wm: cannot run {}: {e}", conf.wm),
    }
}

pub fn to_front(conf: &Conf) {
    run(conf, &["fg".into(), conf.display.to_string(), conf.surface.to_string()]);
}

/// the home screen's surface (cpr_on.sh found it by name), else the one in front before ours
pub fn previous(conf: &Conf) -> Option<String> {
    ["fg.home", "fg.prev"].iter().find_map(|f| {
        std::fs::read_to_string(format!("{}/{f}", conf.run))
            .ok()
            .map(|s| s.trim().to_string())
            .filter(|s| !s.is_empty() && s.chars().all(|c| c.is_ascii_digit()) && *s != conf.surface.to_string())
    })
}

pub fn give_back(conf: &Conf) {
    match previous(conf) {
        Some(sid) => run(conf, &["fg".into(), conf.display.to_string(), sid]),
        None => log!("wm: no surface noted to give the screen back to"),
    }
}
