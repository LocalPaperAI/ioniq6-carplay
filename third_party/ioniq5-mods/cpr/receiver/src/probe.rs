//! What the car does with our audio, for the log (the routing is the open question of this build:
//! cpr plays into plug:main_mixer without telling the car's audio manager - RUN-SHEET 1c).
//! - every open ALSA playback device (`/proc/asound/card*/pcm*p/sub*`): state, hardware pointer,
//!   delay and avail - samples flowing into the device behind main_mixer show as a running state
//!   with a moving hardware pointer; a delay that keeps growing or shrinking is clock drift;
//! - the AV mode ApplicationManager reports (which source the car thinks is playing).

use std::fs;
use std::process::Command;

/// the open playback devices, one line each
pub fn alsa() -> String {
    let mut out = Vec::new();
    let Ok(cards) = fs::read_dir("/proc/asound") else { return "no /proc/asound".into() };
    let mut cards: Vec<_> = cards.flatten().map(|e| e.path()).filter(|p| {
        p.file_name().is_some_and(|n| n.to_string_lossy().starts_with("card"))
    }).collect();
    cards.sort();
    for card in cards {
        let Ok(pcms) = fs::read_dir(&card) else { continue };
        let mut pcms: Vec<_> = pcms.flatten().map(|e| e.path())
            .filter(|p| p.file_name().is_some_and(|n| { let n = n.to_string_lossy(); n.starts_with("pcm") && n.ends_with('p') }))
            .collect();
        pcms.sort();
        for pcm in pcms {
            let Ok(subs) = fs::read_dir(&pcm) else { continue };
            for sub in subs.flatten().map(|e| e.path()).filter(|p| p.is_dir()) {
                let status = fs::read_to_string(sub.join("status")).unwrap_or_default();
                if status.trim().is_empty() || status.trim() == "closed" {
                    continue;
                }
                let field = |k: &str| status.lines().find_map(|l| l.trim().strip_prefix(k).map(|v| v.trim_start_matches([' ', ':', '\t']).trim().to_string()));
                let hw = fs::read_to_string(sub.join("hw_params")).unwrap_or_default();
                let hwf = |k: &str| hw.lines().find_map(|l| l.strip_prefix(k).map(|v| v.trim_start_matches([':', ' ']).trim().to_string()));
                let name = sub.strip_prefix("/proc/asound").map(|p| p.display().to_string()).unwrap_or_default();
                out.push(format!("{name} {} hw_ptr {} delay {} avail {} ({} {} Hz x{}, period {} buffer {})",
                    field("state").unwrap_or_default(), field("hw_ptr").unwrap_or_default(),
                    field("delay").unwrap_or_default(), field("avail").unwrap_or_default(),
                    hwf("format").unwrap_or_default(), hwf("rate").unwrap_or_default().split_whitespace().next().unwrap_or(""),
                    hwf("channels").unwrap_or_default(), hwf("period_size").unwrap_or_default(), hwf("buffer_size").unwrap_or_default()));
            }
        }
    }
    if out.is_empty() { "no playback device open".into() } else { out.join(" | ") }
}

/// ApplicationManager's AV mode and audio owner (the numbers cpr_on.sh logs too)
pub fn avmode() -> String {
    let bus = fs::read_to_string("/tmp/session_appmgr.env").unwrap_or_default().lines()
        .find_map(|l| l.strip_prefix("DBUS_SESSION_BUS_ADDRESS=").map(|v| v.trim_matches(['\'', '"']).to_string()))
        .unwrap_or_default();
    let ask = |m: &str| {
        Command::new("dbus-send").env("DBUS_SESSION_BUS_ADDRESS", &bus)
            .args(["--session", "--print-reply", "--dest=com.lge.hyundai.avn.appmanager", "/Information",
                   &format!("com.lge.avn.appmanager.info.{m}")])
            .output().ok()
            .and_then(|o| String::from_utf8_lossy(&o.stdout).split_whitespace().last().map(str::to_string))
            .unwrap_or_else(|| "?".into())
    };
    format!("AV mode {}, audio {}", ask("ask_current_micom_avmode"), ask("ask_appmanager_audio"))
}

#[cfg(test)]
mod tests {
    #[test]
    fn the_alsa_snapshot_reads_proc_without_failing() {
        let s = super::alsa();
        println!("alsa: {s}");
        assert!(!s.is_empty());
    }
}
