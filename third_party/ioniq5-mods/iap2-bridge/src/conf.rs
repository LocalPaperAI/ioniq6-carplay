//! `key=value` config (one per line, `#` comments). Every field has a default; the head unit's own
//! Bluetooth address and name are read from vbtd's VBTConfig.json when the config leaves them out.

use std::collections::HashMap;

pub const IAP_SERVER_UUID: &str = "00000000-DECA-FADE-DECA-DEAFDECACAFF";
pub const IAP_CLIENT_UUID: &str = "00000000-DECA-FADE-DECA-DEAFDECACAFE";
pub const CARPLAY_UUID: &str = "EC884348-CD41-40A2-9727-575D50BF1FD3";
const VBT_CONFIG: &str = "/app/data/vbt/VBTConfig.json";

#[derive(Debug, Clone)]
pub struct Conf {
    pub ssid: String,
    pub passphrase: String,
    pub channel: u32,
    pub wifi_iface: String,
    pub name: String,
    pub bt_mac: [u8; 6],
    pub bt_mac_source: String,
    pub fifo: String,
    pub tx_fifo: String,
    pub mfi_dev: String,
    pub mfi_addr: u16,
    pub airplay_ports: Vec<u32>,
    pub device_id: Option<String>,
    pub public_key: String,
    pub source_version: String,
    pub session_env: String,
    pub listen: Vec<(String, String)>,
    pub phone_uuid: String,
    pub connect_out: bool,
    /// seconds after ListenSPP for one car-side ConnectSPP each, if the phone has opened nothing yet
    /// (start at boot: the phone may have connected before our iAP2 record existed)
    pub connect_early: Vec<u64>,
    /// seconds after the phone's Bluetooth connects (vbtd Device Connected) for one car-side
    /// ConnectSPP to that device, if the phone has opened nothing by then (start at boot, cold
    /// start 2026-11-28: the phone connected A2DP and joined the Wi-Fi but never opened iAP2)
    pub connect_after_bt: Option<u64>,
    pub state_file: String,
    /// iAP2 link: the largest packet we accept. The phone sends packets up to this size, and over
    /// RFCOMM a 64 KB one (album art, run 5) took ~20 s - longer than the retransmit budget.
    pub link_max_packet: u16,
    pub link_rto_ms: u16,
    pub link_retries: u8,
    /// FIFOs to libcpaac.so for iAP2 inside the CarPlay session (see tunnel.rs); absent = off
    pub tunnel_up: String,
    pub tunnel_down: String,
    /// "pk=<hex>" written by libcpaac.so: the receiver's pairing public key (this SDK advertises none)
    pub shim_identity: String,
    /// the micom UART for CarPlay directions on the cluster/HUD (hud.rs); empty = decode + log only
    pub hud_tty: String,
    /// cluster CAN profile: "auto" (default), "3gen" (IONIQ 5/6: 0x4CC/0x4E8/0x6E7), or "2d" (Inster: 0x115/0x123/0x1E7/0x49B)
    pub hud_profile: String,
    /// flag file touched while CarPlay guides, for libhudshim.so in micommanager; empty = none
    pub hud_own: String,
    /// Apple Maps EV routing (ev.rs): plugs in the identification + battery status; `ev=0` = off
    pub ev: bool,
    /// a fixed battery charge in % and range in km for the phone, instead of the car's own
    pub ev_soc: Option<f64>,
    pub ev_range: Option<u16>,
    /// the charge from the car (0x2FC), written by the bridge script's DLT keeper
    pub ev_soc_file: String,
}

impl Conf {
    pub fn load(path: &str) -> Result<Conf, String> {
        let text = std::fs::read_to_string(path).map_err(|e| format!("read {path}: {e}"))?;
        let kv: HashMap<String, String> = text
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
            .filter_map(|l| l.split_once('='))
            .map(|(k, v)| (k.trim().to_string(), v.trim().to_string()))
            .collect();
        let get = |k: &str, d: &str| kv.get(k).cloned().unwrap_or_else(|| d.to_string());
        let vbt = std::fs::read_to_string(VBT_CONFIG).unwrap_or_default();

        // config, else VBTConfig.json, else the last real BdAddr vbtd logged; a missing address only
        // costs the Bluetooth transport component, so warn and keep going for the diagnostics
        let (bt_mac, bt_mac_source) = [
            (kv.get("bt_mac").cloned(), "config"),
            (json_str(&vbt, "Device Address"), "VBTConfig.json"),
            (vbt_log_bdaddr(), "vbt.log BdAddr"),
        ]
        .into_iter()
        .find_map(|(m, src)| Some((parse_mac(&m?)?, src.to_string())))
        .unwrap_or(([0; 6], "NONE - identification will carry a zero Bluetooth address".to_string()));
        let name = kv
            .get("name")
            .cloned()
            .or_else(|| json_str(&vbt, "Default Device Name"))
            .unwrap_or_else(|| "Ioniq 5".to_string());

        let listen = get("listen", &format!("{IAP_SERVER_UUID}:iAP2,{CARPLAY_UUID}:CarPlay"))
            .split(',')
            .filter_map(|e| e.trim().rsplit_once(':'))
            .map(|(u, n)| (u.to_string(), n.to_string()))
            .collect();
        let airplay_ports = get("airplay_ports", "7000")
            .split(',')
            .filter_map(|p| p.trim().parse().ok())
            .collect();

        Ok(Conf {
            ssid: get("ssid", "Ioniq5-CarPlay"),
            passphrase: get("passphrase", "change-me-carplay"),
            channel: get("channel", "6").parse().map_err(|_| "bad channel")?,
            wifi_iface: get("wifi_iface", "wlan0"),
            name,
            bt_mac,
            bt_mac_source,
            fifo: get("fifo", "/run/iap2bt/rx"),
            tx_fifo: get("tx_fifo", "/run/iap2bt/tx"),
            mfi_dev: get("mfi_dev", "/dev/i2c-1"),
            mfi_addr: parse_num(&get("mfi_addr", "0x10")).ok_or("bad mfi_addr")? as u16,
            airplay_ports,
            device_id: kv.get("device_id").cloned().filter(|s| !s.is_empty()),
            public_key: get("public_key", ""),
            source_version: get("source_version", ""),
            session_env: get("session_env", "/tmp/session_appmgr.env"),
            listen,
            phone_uuid: get("phone_uuid", IAP_CLIENT_UUID),
            // the phone opens the CAFF channel itself; our extra CAFE connections only muddied run 1
            connect_out: get("connect_out", "0") == "1",
            connect_early: get("connect_early", "")
                .split(',')
                .filter(|s| !s.trim().is_empty())
                .map(|s| s.trim().parse().map_err(|_| "bad connect_early"))
                .collect::<Result<_, _>>()?,
            connect_after_bt: match get("connect_after_bt", "").trim() {
                "" => None,
                s => Some(s.parse().map_err(|_| "bad connect_after_bt")?),
            },
            state_file: get("state_file", "/run/iap2bt/state"),
            tunnel_up: get("tunnel_up", "/run/iap2bt/cptun.up"),
            tunnel_down: get("tunnel_down", "/run/iap2bt/cptun.down"),
            shim_identity: get("shim_identity", "/run/iap2bt/cpaac.pk"),
            hud_tty: get("hud_tty", "/dev/ttyS1"),
            hud_profile: get("hud_profile", "auto"),
            hud_own: get("hud_own", "/run/om_hud_own"),
            ev: get("ev", "1") != "0",
            ev_soc: match get("ev_soc", "").trim() {
                "" => None,
                s => Some(s.parse().ok().filter(|p| (0.0..=100.0).contains(p)).ok_or("bad ev_soc")?),
            },
            ev_range: match get("ev_range", "").trim() {
                "" => None,
                s => Some(s.parse().map_err(|_| "bad ev_range")?),
            },
            ev_soc_file: get("ev_soc_file", "/rw_data/om/ev-soc"),
            link_max_packet: get("link_max_packet", "1024").parse().map_err(|_| "bad link_max_packet")?,
            link_rto_ms: get("link_rto_ms", "3000").parse().map_err(|_| "bad link_rto_ms")?,
            link_retries: get("link_retries", "10").parse().map_err(|_| "bad link_retries")?,
        })
    }
}

/// `"key" : "value"` from VBTConfig.json without pulling in a JSON parser.
fn json_str(json: &str, key: &str) -> Option<String> {
    let rest = &json[json.find(&format!("\"{key}\""))? + key.len() + 2..];
    let rest = &rest[rest.find(':')? + 1..];
    let rest = &rest[rest.find('"')? + 1..];
    Some(rest[..rest.find('"')?].to_string())
}

/// The adapter address BSA logs at start-up (`[bsa_dm.c:...] BdAddr 02:00:00:00:00:7F`), skipping
/// its BE:EF:BE:EF:00:01 placeholder.
fn vbt_log_bdaddr() -> Option<String> {
    let log = std::fs::read("/log_data/BT/vbt.log").ok()?;
    String::from_utf8_lossy(&log)
        .lines()
        .filter(|l| l.contains("BdAddr"))
        .filter_map(|l| l.split_whitespace().find(|t| parse_mac(t).is_some()).map(str::to_string))
        .filter(|m| !m.eq_ignore_ascii_case("BE:EF:BE:EF:00:01") && m != "00:00:00:00:00:00")
        .last()
}

pub fn parse_mac(s: &str) -> Option<[u8; 6]> {
    let v: Vec<u8> = s
        .split(':')
        .map(|h| u8::from_str_radix(h, 16).ok())
        .collect::<Option<_>>()?;
    v.try_into().ok()
}

fn parse_num(s: &str) -> Option<u32> {
    match s.strip_prefix("0x") {
        Some(h) => u32::from_str_radix(h, 16).ok(),
        None => s.parse().ok(),
    }
}

#[cfg(test)]
mod tests {
    fn load(extra: &str) -> Result<super::Conf, String> {
        static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let n = N.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("iap2bt-conf-{}-{n}", std::process::id()));
        std::fs::write(&path, format!("ssid=x\npassphrase=12345678\n{extra}")).unwrap();
        let c = super::Conf::load(path.to_str().unwrap());
        let _ = std::fs::remove_file(&path);
        c
    }

    #[test]
    fn connect_early_parses() {
        assert_eq!(load("").unwrap().connect_early, Vec::<u64>::new());
        assert_eq!(load("connect_early=20\n").unwrap().connect_early, vec![20]);
        assert_eq!(load("connect_early= 20, 45 \n").unwrap().connect_early, vec![20, 45]);
        assert!(load("connect_early=soon\n").is_err());
    }

    #[test]
    fn connect_after_bt_parses() {
        assert_eq!(load("").unwrap().connect_after_bt, None);
        assert_eq!(load("connect_after_bt=3\n").unwrap().connect_after_bt, Some(3));
        assert!(load("connect_after_bt=x\n").is_err());
    }

    #[test]
    fn ev_settings_parse() {
        let c = load("").unwrap();
        assert!(c.ev && c.ev_soc.is_none() && c.ev_range.is_none() && c.ev_soc_file == "/rw_data/om/ev-soc");
        let c = load("ev=0\nev_soc=56\nev_range=250\n").unwrap();
        assert!(!c.ev && c.ev_soc == Some(56.0) && c.ev_range == Some(250));
        assert!(load("ev_soc=101\n").is_err());
    }
}
