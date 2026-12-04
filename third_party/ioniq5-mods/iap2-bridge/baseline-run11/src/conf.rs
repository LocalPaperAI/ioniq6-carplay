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
    pub state_file: String,
    /// iAP2 link: the largest packet we accept. The phone sends packets up to this size, and over
    /// RFCOMM a 64 KB one (album art, run 5) took ~20 s - longer than the retransmit budget.
    pub link_max_packet: u16,
    pub link_rto_ms: u16,
    pub link_retries: u8,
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
            state_file: get("state_file", "/run/iap2bt/state"),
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
