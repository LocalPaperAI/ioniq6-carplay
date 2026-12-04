//! vbtd over D-Bus. vbtd is a CommonAPI-DBus service on the app manager's session bus; its object
//! paths were never observed (the VM has no Bluetooth chip, so vbtd never registers there), so
//! nothing here is hardcoded: we find vbtd's connections by process id, introspect them, and pick
//! objects by the methods they offer (Adapter: ListenSPP, Device: ConnectSPP, SerialPort: SendData).

use zbus::Connection;
use zbus::fdo::DBusProxy;
use zbus::names::BusName;

#[derive(Debug, Clone)]
pub struct Obj {
    pub bus: String,
    pub path: String,
    pub iface: String,
    pub methods: Vec<String>,
}

impl Obj {
    pub fn has(&self, m: &str) -> bool {
        self.methods.iter().any(|x| x == m)
    }
}

pub fn session_address(env_file: &str) -> Option<String> {
    std::fs::read_to_string(env_file)
        .ok()?
        .lines()
        .find_map(|l| l.strip_prefix("DBUS_SESSION_BUS_ADDRESS="))
        .map(|a| a.trim().trim_matches('"').to_string())
}

pub async fn connect(address: &str) -> zbus::Result<Connection> {
    zbus::connection::Builder::address(address).build().await
}

/// The running vbtd: /proc/<pid>/exe resolves into /app/bin/vbtd-NN (or the bind-mounted copy).
pub fn vbtd_pid() -> Option<u32> {
    std::fs::read_dir("/proc").ok()?.flatten().find_map(|e| {
        let pid: u32 = e.file_name().to_str()?.parse().ok()?;
        let comm = std::fs::read_to_string(format!("/proc/{pid}/comm")).ok()?;
        comm.trim().starts_with("vbtd").then_some(pid)
    })
}

pub async fn discover(conn: &Connection, pid: u32) -> Vec<Obj> {
    let mut out = Vec::new();
    let Ok(dbus) = DBusProxy::new(conn).await else {
        return out;
    };
    let names = dbus.list_names().await.unwrap_or_default();
    for name in names {
        let n = name.as_str().to_string();
        let Ok(bus) = BusName::try_from(n.as_str()) else { continue };
        if dbus.get_connection_unix_process_id(bus).await.ok() != Some(pid) {
            continue;
        }
        let mut stack = vec!["/".to_string()];
        while let Some(path) = stack.pop() {
            let Some(xml) = introspect(conn, &n, &path).await else { continue };
            let (ifaces, children) = parse(&xml);
            for (iface, methods) in ifaces {
                // the same object answers under every name vbtd owns (well-known and :1.N);
                // keep one, or ListenSPP would run twice per UUID
                let dup = out.iter().any(|o: &Obj| o.path == path && o.iface == iface);
                if !iface.starts_with("org.freedesktop.DBus.") && !dup {
                    out.push(Obj { bus: n.clone(), path: path.clone(), iface, methods });
                }
            }
            for c in children {
                stack.push(if path == "/" { format!("/{c}") } else { format!("{path}/{c}") });
            }
        }
    }
    out
}

async fn introspect(conn: &Connection, bus: &str, path: &str) -> Option<String> {
    let reply = conn
        .call_method(Some(bus), path, Some("org.freedesktop.DBus.Introspectable"), "Introspect", &())
        .await
        .ok()?;
    reply.body().deserialize::<String>().ok()
}

/// Minimal introspection XML scan (both quote styles): interfaces with their methods, child nodes.
fn parse(xml: &str) -> (Vec<(String, Vec<String>)>, Vec<String>) {
    let attr = |tag: &str, s: &str| -> Option<String> {
        let rest = &s[s.find(tag)? + tag.len()..];
        let q = rest.chars().next()?;
        let rest = &rest[1..];
        Some(rest[..rest.find(q)?].to_string())
    };
    let mut ifaces = Vec::new();
    let mut children = Vec::new();
    for (i, piece) in xml.split('<').enumerate() {
        if i == 0 {
            continue;
        }
        if piece.starts_with("interface ") {
            if let Some(n) = attr("name=", piece) {
                ifaces.push((n, Vec::new()));
            }
        } else if piece.starts_with("method ") {
            if let (Some(m), Some(last)) = (attr("name=", piece), ifaces.last_mut()) {
                last.1.push(m);
            }
        } else if piece.starts_with("node ")
            && let Some(n) = attr("name=", piece)
            && !n.is_empty()
            && !n.starts_with('/')
        {
            children.push(n);
        }
    }
    (ifaces, children)
}

pub async fn call_i32<B>(conn: &Connection, o: &Obj, method: &str, body: &B) -> Result<i32, String>
where
    B: serde::Serialize + zbus::zvariant::DynamicType,
{
    let reply = conn
        .call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, body)
        .await
        .map_err(|e| e.to_string())?;
    reply.body().deserialize::<i32>().map_err(|e| e.to_string())
}

pub async fn attr(conn: &Connection, o: &Obj, method: &str) -> Option<String> {
    let reply = conn
        .call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, &())
        .await
        .ok()?;
    reply.body().deserialize::<String>().ok()
}

/// A boolean attribute getter (CommonAPI `getXAttribute`, out type "b"), e.g. a Device's Connected.
pub async fn attr_bool(conn: &Connection, o: &Obj, method: &str) -> Option<bool> {
    let reply = conn
        .call_method(Some(o.bus.as_str()), o.path.as_str(), Some(o.iface.as_str()), method, &())
        .await
        .ok()?;
    reply.body().deserialize::<bool>().ok()
}
