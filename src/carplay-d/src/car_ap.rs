//! Car-Hosted 5GHz CarPlay SoftAP (`ve-cp0`) & Embedded Routerless DHCPv4 Responder.
//!
//! Why this exists:
//! Apple Wireless CarPlay iAP2 `0x5703` always instructs iOS to join the advertised SSID as a
//! Wi-Fi Station (client). If the car connects to the iPhone's own Personal Hotspot and hands that
//! same SSID back over Bluetooth, iOS shuts down its Personal Hotspot AP to scan for itself.
//!
//! On Tesla AMD Ryzen (Qualcomm QCA6595 `cnss_pci`; wiphy name is dynamic, e.g. `phy0`/`phy95`):
//!   - the wiphy supports Dual-MAC DBS STA+AP concurrency (`#{ managed } <= 2, #{ AP } <= 2, #channels <= 2`)
//!     and UNII-3 5GHz channels `149..165` (`5745..5825 MHz`, `33 dBm`, zero NO-IR/DFS).
//!   - `/etc/connman/main*.conf` blacklists `ve-*` (`NetworkInterfaceBlacklist`), so naming our
//!     virtual AP interface `ve-cp0` keeps ConnMan, `wlan0` (car Wi-Fi), and `eth0.2` (car 4G LTE)
//!     100% undisturbed.
//!   - `/usr/sbin/wpa_supplicant` v2.10 (`AP-ENABLED`) runs with `-u -O /var/run/wpa_supplicant`
//!     and grants `root` full `fi.w1.wpa_supplicant1` D-Bus access.
//!   - Tesla's `dnsmasq` is built with `no-DHCP`, so we embed a pure-Rust routerless DHCPv4 server
//!     strictly bound (`SO_BINDTODEVICE`) to `ve-cp0` (`192.168.49.1/24`), omitting DHCP Option 3
//!     (Router) and Option 6 (DNS) so iOS keeps using its own 5G cellular data for internet while
//!     streaming 60fps CarPlay over 5GHz Wi-Fi.

use std::collections::HashMap;
use std::ffi::CString;
use std::fs;
use std::mem;
use std::net::Ipv4Addr;
use std::os::fd::RawFd;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::thread::JoinHandle;
use std::time::Duration;

use parking_lot::Mutex;
use serde::Serialize;
use zbus::zvariant::{OwnedObjectPath, Value};

pub const CAR_AP_IFACE: &str = "ve-cp0";
pub const CAR_AP_IPV4: Ipv4Addr = Ipv4Addr::new(192, 168, 49, 1);
pub const CAR_AP_SUBNET_CIDR: &str = "192.168.49.1/24";
const CAR_AP_BROADCAST: Ipv4Addr = Ipv4Addr::new(192, 168, 49, 255);
const CAR_AP_NETMASK: Ipv4Addr = Ipv4Addr::new(255, 255, 255, 0);
const DHCP_LEASE_SECS: u32 = 43_200; // 12 hours
const DHCP_MAGIC_COOKIE: [u8; 4] = [99, 130, 83, 99];

#[derive(Clone, Debug, Serialize)]
pub struct CarSoftApStatus {
    pub supported: bool,
    pub active: bool,
    pub iface: String,
    pub ssid: String,
    pub channel: u8,
    pub frequency_mhz: u32,
    pub band: String,
    pub ipv4: String,
    pub bssid: Option<String>,
    pub dhcp_leases: usize,
    pub last_client_ip: Option<String>,
    pub error: Option<String>,
}

impl CarSoftApStatus {
    pub fn idle() -> Self {
        Self {
            supported: is_softap_supported(),
            active: false,
            iface: CAR_AP_IFACE.to_owned(),
            ssid: String::new(),
            channel: 0,
            frequency_mhz: 0,
            band: String::new(),
            ipv4: CAR_AP_IPV4.to_string(),
            bssid: None,
            dhcp_leases: 0,
            last_client_ip: None,
            error: None,
        }
    }

    pub fn bssid_bytes(&self) -> Option<[u8; 6]> {
        let s = self.bssid.as_deref()?;
        parse_mac_bytes(s)
    }
}

/// Resolve the actual wireless wiphy name (e.g. `phy0` or `phy95`) at call time.
///
/// The wiphy index is dynamically assigned by the kernel/driver and can differ between
/// boots or firmware versions (some INFOZ builds expose `phy95` instead of `phy0`), so it
/// must never be hardcoded. Prefer the phy backing `wlan0`; fall back to the first
/// `/sys/class/ieee80211/phy*` entry if `wlan0` is not present.
pub fn wireless_phy_name() -> Option<String> {
    if let Ok(target) = fs::read_link("/sys/class/net/wlan0/phy80211") {
        if let Some(name) = target.file_name().and_then(|n| n.to_str()) {
            if name.starts_with("phy") && Path::new("/sys/class/ieee80211").join(name).exists() {
                return Some(name.to_owned());
            }
        }
    }
    let mut phys: Vec<String> = fs::read_dir("/sys/class/ieee80211")
        .ok()?
        .filter_map(|e| e.ok())
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.starts_with("phy"))
        .collect();
    phys.sort();
    phys.into_iter().next()
}

pub fn is_softap_supported() -> bool {
    wireless_phy_name().is_some()
        && Path::new("/usr/sbin/iw").exists()
        && system_dbus_socket_path().is_some()
}

fn system_dbus_socket_path() -> Option<&'static str> {
    for p in ["/var/run/dbus/system_bus_socket", "/run/dbus/system_bus_socket"] {
        if Path::new(p).exists() {
            return Some(p);
        }
    }
    None
}

async fn open_system_dbus() -> Result<zbus::Connection, String> {
    if let Some(sock) = system_dbus_socket_path() {
        let addr = format!("unix:path={sock}");
        if let Ok(builder) = zbus::connection::Builder::address(addr.as_str()) {
            if let Ok(conn) = builder.build().await {
                return Ok(conn);
            }
        }
    }
    zbus::Connection::system()
        .await
        .map_err(|e| format!("D-Bus 连接失败: {e}"))
}

fn parse_mac_bytes(s: &str) -> Option<[u8; 6]> {
    let parts: Vec<&str> = s.trim().split(':').collect();
    if parts.len() != 6 {
        return None;
    }
    let mut out = [0u8; 6];
    for (i, p) in parts.iter().enumerate() {
        out[i] = u8::from_str_radix(p, 16).ok()?;
    }
    Some(out)
}

fn format_mac(b: [u8; 6]) -> String {
    format!(
        "{:02x}:{:02x}:{:02x}:{:02x}:{:02x}:{:02x}",
        b[0], b[1], b[2], b[3], b[4], b[5]
    )
}

fn derive_ap_mac() -> [u8; 6] {
    let mut base = fs::read_to_string("/sys/class/net/wlan0/address")
        .ok()
        .and_then(|s| parse_mac_bytes(&s))
        .unwrap_or([0x4c, 0xfc, 0xaa, 0x49, 0x16, 0xd9]);
    // Locally administered unicast MAC distinct from wlan0 and p2p0
    base[0] = (base[0] | 0x02) & 0xfe;
    base[5] ^= 0x35;
    base
}

fn run_cmd(bin: &str, args: &[&str]) -> bool {
    Command::new(bin)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

#[derive(Debug, Clone, Copy, Default)]
struct Wlan0LinkInfo {
    freq_mhz: Option<u32>,
    beacon_int: Option<u32>,
}

fn read_wlan0_link() -> Wlan0LinkInfo {
    let mut info = Wlan0LinkInfo::default();
    let Ok(out) = Command::new("/usr/sbin/iw")
        .args(["dev", "wlan0", "link"])
        .output()
    else {
        return info;
    };
    if !out.status.success() {
        return info;
    }
    let txt = String::from_utf8_lossy(&out.stdout);
    for line in txt.lines() {
        let t = line.trim();
        if let Some(rest) = t.strip_prefix("freq:") {
            if let Some(f) = rest.trim().split('.').next().and_then(|s| s.parse::<u32>().ok()) {
                if (2412..=2484).contains(&f) || (5180..=5885).contains(&f) {
                    info.freq_mhz = Some(f);
                }
            }
        } else if let Some(rest) = t.strip_prefix("int:") {
            if let Some(bi) = rest.split_whitespace().next().and_then(|s| s.parse::<u32>().ok()) {
                if (15..=1000).contains(&bi) {
                    info.beacon_int = Some(bi);
                }
            }
        }
    }
    info
}

fn freq_to_channel(freq_mhz: u32) -> u8 {
    match freq_mhz {
        2412..=2472 if (freq_mhz - 2407) % 5 == 0 => ((freq_mhz - 2407) / 5) as u8,
        2484 => 14,
        5160..=5895 if (freq_mhz - 5000) % 5 == 0 => ((freq_mhz - 5000) / 5) as u8,
        _ => 0,
    }
}

#[derive(Debug, Clone)]
struct IwApInfo {
    is_ap: bool,
    channel: u8,
    frequency_mhz: u32,
    addr: Option<String>,
}

fn read_iw_ap_info(iface: &str) -> Option<IwApInfo> {
    let out = Command::new("/usr/sbin/iw")
        .args(["dev", iface, "info"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let txt = String::from_utf8_lossy(&out.stdout);
    let mut is_ap = false;
    let mut channel = 0u8;
    let mut frequency_mhz = 0u32;
    let mut addr = None;
    for line in txt.lines() {
        let t = line.trim();
        if t == "type AP" {
            is_ap = true;
        } else if let Some(rest) = t.strip_prefix("addr ") {
            let m = rest.trim();
            if parse_mac_bytes(m).is_some() {
                addr = Some(m.to_ascii_lowercase());
            }
        } else if let Some(rest) = t.strip_prefix("channel ") {
            // e.g. "channel 149 (5745 MHz), width: 20 MHz, center1: 5745 MHz"
            let mut parts = rest.split_whitespace();
            if let Some(ch_s) = parts.next() {
                channel = ch_s.parse::<u8>().unwrap_or(0);
            }
            if let Some(open) = rest.find('(') {
                let after = &rest[open + 1..];
                if let Some(f_s) = after.split_whitespace().next() {
                    frequency_mhz = f_s.parse::<u32>().unwrap_or(0);
                }
            }
        }
    }
    Some(IwApInfo {
        is_ap,
        channel,
        frequency_mhz,
        addr,
    })
}

fn iface_has_ipv4(iface: &str, target: Ipv4Addr) -> bool {
    let Ok(ifaces) = if_addrs::get_if_addrs() else {
        return false;
    };
    ifaces
        .into_iter()
        .any(|i| i.name == iface && i.ip() == std::net::IpAddr::V4(target))
}

async fn wpa_remove_iface(ifname: &str) {
    let Ok(conn) = open_system_dbus().await else { return };
    let Ok(root) = zbus::Proxy::new(
        &conn,
        "fi.w1.wpa_supplicant1",
        "/fi/w1/wpa_supplicant1",
        "fi.w1.wpa_supplicant1",
    )
    .await
    else {
        return;
    };
    if let Ok(path) = root.call::<_, _, OwnedObjectPath>("GetInterface", &(ifname,)).await {
        let _: Result<(), _> = root.call("RemoveInterface", &(path,)).await;
    }
}

async fn wpa_ensure_iface(ifname: &str) -> Result<OwnedObjectPath, String> {
    let conn = open_system_dbus().await?;
    let root = zbus::Proxy::new(
        &conn,
        "fi.w1.wpa_supplicant1",
        "/fi/w1/wpa_supplicant1",
        "fi.w1.wpa_supplicant1",
    )
    .await
    .map_err(|e| format!("无法连接 wpa_supplicant D-Bus: {e}"))?;

    if let Ok(existing) = root.call::<_, _, OwnedObjectPath>("GetInterface", &(ifname,)).await {
        return Ok(existing);
    }

    let mut args: HashMap<&str, Value<'_>> = HashMap::new();
    args.insert("Ifname", Value::from(ifname));
    args.insert("Driver", Value::from("nl80211"));
    root.call::<_, _, OwnedObjectPath>("CreateInterface", &(args,))
        .await
        .map_err(|e| format!("wpa_supplicant CreateInterface({ifname}) 失败: {e}"))
}

async fn wpa_configure_ap_dbus(
    if_path: &OwnedObjectPath,
    ssid: &str,
    passphrase: &str,
    freq_mhz: u32,
    beacon_int: Option<u32>,
    narrow_20mhz: bool,
) -> Result<(), String> {
    let conn = open_system_dbus().await?;
    let iface = zbus::Proxy::new(
        &conn,
        "fi.w1.wpa_supplicant1",
        if_path.as_str(),
        "fi.w1.wpa_supplicant1.Interface",
    )
    .await
    .map_err(|e| format!("打开 wpa_supplicant Interface 失败: {e}"))?;

    let _: Result<(), _> = iface.call("RemoveAllNetworks", &()).await;
    // Keep default ap_scan=1: wpa_supplicant v2.10 handles mode=2 AP directly under nl80211
    // and warns that ap_scan=2 can break nl80211 concurrency.

    let build_net_args = |with_ht20: bool, with_bi: bool| {
        let mut net_args: HashMap<&str, Value<'_>> = HashMap::new();
        // In wpa_supplicant D-Bus `set_network_properties`, `ssid` & `psk` strings are auto-quoted.
        net_args.insert("ssid", Value::from(ssid));
        net_args.insert("mode", Value::I32(2));
        net_args.insert("frequency", Value::I32(freq_mhz as i32));
        net_args.insert("key_mgmt", Value::from("WPA-PSK"));
        net_args.insert("proto", Value::from("RSN"));
        net_args.insert("pairwise", Value::from("CCMP"));
        net_args.insert("group", Value::from("CCMP"));
        net_args.insert("psk", Value::from(passphrase));
        if with_ht20 {
            net_args.insert("ht40", Value::I32(0));
            net_args.insert("max_oper_chwidth", Value::I32(0));
        }
        if with_bi {
            if let Some(bi) = beacon_int.filter(|&b| (15..=1000).contains(&b)) {
                net_args.insert("beacon_int", Value::I32(bi as i32));
            }
        }
        net_args
    };

    let want_bi = beacon_int.is_some();
    let net_path: OwnedObjectPath = match iface
        .call("AddNetwork", &(build_net_args(narrow_20mhz, want_bi),))
        .await
    {
        Ok(p) => p,
        Err(_) if narrow_20mhz => match iface.call("AddNetwork", &(build_net_args(false, want_bi),)).await {
            Ok(p) => p,
            Err(_) if want_bi => iface
                .call("AddNetwork", &(build_net_args(false, false),))
                .await
                .map_err(|e| format!("wpa_supplicant AddNetwork 失败: {e}"))?,
            Err(e) => return Err(format!("wpa_supplicant AddNetwork 失败: {e}")),
        },
        Err(_) if want_bi => iface
            .call("AddNetwork", &(build_net_args(false, false),))
            .await
            .map_err(|e| format!("wpa_supplicant AddNetwork 失败: {e}"))?,
        Err(e) => return Err(format!("wpa_supplicant AddNetwork 失败: {e}")),
    };

    let net = zbus::Proxy::new(
        &conn,
        "fi.w1.wpa_supplicant1",
        net_path.as_str(),
        "fi.w1.wpa_supplicant1.Network",
    )
    .await
    .map_err(|e| format!("打开 wpa_supplicant Network 失败: {e}"))?;
    let _ = net.set_property("Enabled", true).await;

    let _: () = iface
        .call("SelectNetwork", &(net_path,))
        .await
        .map_err(|e| format!("wpa_supplicant SelectNetwork 失败: {e}"))?;
    Ok(())
}

fn wpa_cli_cmd(iface: &str, args: &[&str]) -> Option<String> {
    if !Path::new("/usr/sbin/wpa_cli").exists() {
        return None;
    }
    let out = Command::new("/usr/sbin/wpa_cli")
        .args(["-p", "/var/run/wpa_supplicant", "-i", iface])
        .args(args)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&out.stdout).trim().to_owned())
}

fn wpa_configure_ap_cli(iface: &str, ssid: &str, passphrase: &str, freq_mhz: u32) -> bool {
    let sock_path = format!("/var/run/wpa_supplicant/{iface}");
    if !Path::new(&sock_path).exists() {
        return false;
    }
    let _ = wpa_cli_cmd(iface, &["remove_network", "all"]);
    let Some(id_raw) = wpa_cli_cmd(iface, &["add_network"]) else {
        return false;
    };
    let Some(id) = id_raw.lines().last().map(str::trim).filter(|s| s.chars().all(|c| c.is_ascii_digit()) && !s.is_empty()) else {
        return false;
    };
    let quoted_ssid = format!("\"{ssid}\"");
    let quoted_psk = format!("\"{passphrase}\"");
    let freq_s = freq_mhz.to_string();
    let _ = wpa_cli_cmd(iface, &["ap_scan", "2"]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "ssid", &quoted_ssid]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "mode", "2"]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "frequency", &freq_s]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "key_mgmt", "WPA-PSK"]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "proto", "RSN"]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "pairwise", "CCMP"]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "group", "CCMP"]);
    let _ = wpa_cli_cmd(iface, &["set_network", id, "psk", &quoted_psk]);
    let _ = wpa_cli_cmd(iface, &["enable_network", id]);
    wpa_cli_cmd(iface, &["select_network", id]).is_some()
}

// ---------------- Embedded Pure-Rust Routerless DHCPv4 Server ----------------

struct DhcpState {
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

struct OwnedSock(RawFd);
impl Drop for OwnedSock {
    fn drop(&mut self) {
        if self.0 >= 0 {
            unsafe { libc::close(self.0) };
            self.0 = -1;
        }
    }
}

fn fnv1a_mac(mac: &[u8; 6]) -> u32 {
    let mut h: u32 = 0x811c_9dc5;
    for &b in mac {
        h ^= u32::from(b);
        h = h.wrapping_mul(0x0100_0193);
    }
    h
}

pub fn assign_client_ipv4(mac: &[u8; 6]) -> Ipv4Addr {
    let last_octet = 20u8 + (fnv1a_mac(mac) % 180) as u8;
    Ipv4Addr::new(192, 168, 49, last_octet)
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct DhcpReply {
    msg_type: u8,
    assigned_ip: Ipv4Addr,
    dest_ip: Ipv4Addr,
    bytes: Vec<u8>,
}

/// Parses a DHCPv4 request packet and builds a routerless (no Option 3 / no Option 6)
/// DHCPOFFER / DHCPACK / DHCPNAK response so iOS preserves its 5G cellular internet route.
fn build_dhcp_reply(req: &[u8]) -> Option<DhcpReply> {
    if req.len() < 244 {
        return None;
    }
    // op=BOOTREQUEST(1), htype=Ethernet(1), hlen=6
    if req[0] != 1 || req[1] != 1 || req[2] != 6 {
        return None;
    }
    if req[236..240] != DHCP_MAGIC_COOKIE {
        return None;
    }

    let mut chaddr = [0u8; 6];
    chaddr.copy_from_slice(&req[28..34]);
    let ciaddr = Ipv4Addr::new(req[12], req[13], req[14], req[15]);

    let mut msg_type: Option<u8> = None;
    let mut requested_ip: Option<Ipv4Addr> = None;
    let mut server_id: Option<Ipv4Addr> = None;

    let mut i = 240usize;
    while i < req.len() {
        let code = req[i];
        if code == 0 {
            i += 1;
            continue;
        }
        if code == 255 {
            break;
        }
        if i + 1 >= req.len() {
            break;
        }
        let len = req[i + 1] as usize;
        if i + 2 + len > req.len() {
            break;
        }
        let val = &req[i + 2..i + 2 + len];
        match code {
            53 if len >= 1 => msg_type = Some(val[0]),
            50 if len == 4 => requested_ip = Some(Ipv4Addr::new(val[0], val[1], val[2], val[3])),
            54 if len == 4 => server_id = Some(Ipv4Addr::new(val[0], val[1], val[2], val[3])),
            _ => {}
        }
        i += 2 + len;
    }

    let kind = msg_type?;
    if kind != 1 && kind != 3 {
        // Only handle DHCPDISCOVER (1) and DHCPREQUEST (3)
        return None;
    }
    if let Some(sid) = server_id {
        if sid != CAR_AP_IPV4 {
            return None;
        }
    }

    let default_ip = assign_client_ipv4(&chaddr);
    let (reply_type, yiaddr) = if kind == 1 {
        (2u8, default_ip) // DHCPOFFER
    } else {
        // DHCPREQUEST: honor valid 192.168.49.x IP, or send DHCPNAK if client asked for foreign subnet
        let candidate = requested_ip.or_else(|| if !ciaddr.is_unspecified() { Some(ciaddr) } else { None });
        match candidate {
            Some(rip) => {
                let o = rip.octets();
                if o[0] == 192 && o[1] == 168 && o[2] == 49 && (2..=250).contains(&o[3]) {
                    (5u8, rip) // DHCPACK
                } else {
                    (6u8, Ipv4Addr::UNSPECIFIED) // DHCPNAK -> forces fast DISCOVER
                }
            }
            None => (5u8, default_ip),
        }
    };

    let mut out = vec![0u8; 300];
    out[0] = 2; // BOOTREPLY
    out[1] = 1; // Ethernet
    out[2] = 6; // MAC len
    out[3] = 0; // hops
    out[4..8].copy_from_slice(&req[4..8]); // xid
    out[10..12].copy_from_slice(&req[10..12]); // flags
    if reply_type != 6 {
        out[16..20].copy_from_slice(&yiaddr.octets()); // yiaddr
        out[20..24].copy_from_slice(&CAR_AP_IPV4.octets()); // siaddr
    }
    out[28..44].copy_from_slice(&req[28..44]); // chaddr
    out[236..240].copy_from_slice(&DHCP_MAGIC_COOKIE);

    let mut pos = 240usize;
    let mut push_opt = |code: u8, data: &[u8]| {
        if pos + 2 + data.len() + 1 > out.len() {
            out.resize(pos + 2 + data.len() + 16, 0);
        }
        out[pos] = code;
        out[pos + 1] = data.len() as u8;
        out[pos + 2..pos + 2 + data.len()].copy_from_slice(data);
        pos += 2 + data.len();
    };

    push_opt(53, &[reply_type]);
    push_opt(54, &CAR_AP_IPV4.octets());
    if reply_type != 6 {
        push_opt(51, &DHCP_LEASE_SECS.to_be_bytes());
        push_opt(1, &CAR_AP_NETMASK.octets());
        push_opt(28, &CAR_AP_BROADCAST.octets());
        // Deliberately NO Option 3 (Router) and NO Option 6 (DNS) -> iOS retains 5G cellular internet!
    }
    out[pos] = 255; // END

    let broadcast_flag = (u16::from_be_bytes([req[10], req[11]]) & 0x8000) != 0;
    let dest_ip = if reply_type != 6 && !broadcast_flag && !ciaddr.is_unspecified() && ciaddr == yiaddr {
        ciaddr
    } else {
        Ipv4Addr::BROADCAST
    };

    Some(DhcpReply {
        msg_type: reply_type,
        assigned_ip: yiaddr,
        dest_ip,
        bytes: out,
    })
}

fn spawn_routerless_dhcp(
    iface: String,
    leases: Arc<AtomicUsize>,
    last_client_ip: Arc<Mutex<Option<String>>>,
    on_log: Arc<dyn Fn(String) + Send + Sync>,
) -> Result<DhcpState, String> {
    let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0) };
    if fd < 0 {
        return Err(format!("创建 DHCP socket 失败: {}", std::io::Error::last_os_error()));
    }
    let sock = OwnedSock(fd);

    let one: libc::c_int = 1;
    let tv = libc::timeval {
        tv_sec: 0,
        tv_usec: 500_000,
    };
    let cname = CString::new(iface.as_str()).map_err(|_| "非法网卡名".to_owned())?;
    unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_REUSEADDR,
            (&one as *const libc::c_int).cast(),
            mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_BROADCAST,
            (&one as *const libc::c_int).cast(),
            mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&tv as *const libc::timeval).cast(),
            mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
        if libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_BINDTODEVICE,
            cname.as_ptr().cast(),
            cname.as_bytes_with_nul().len() as libc::socklen_t,
        ) != 0
        {
            return Err(format!(
                "DHCP SO_BINDTODEVICE({iface}) 失败: {}",
                std::io::Error::last_os_error()
            ));
        }

        let mut sa: libc::sockaddr_in = mem::zeroed();
        sa.sin_family = libc::AF_INET as libc::sa_family_t;
        sa.sin_port = 67u16.to_be();
        sa.sin_addr = libc::in_addr { s_addr: 0 };
        if libc::bind(
            fd,
            (&sa as *const libc::sockaddr_in).cast(),
            mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
        ) != 0
        {
            return Err(format!(
                "DHCP bind({iface}:67) 失败: {}",
                std::io::Error::last_os_error()
            ));
        }
    }

    let stop = Arc::new(AtomicBool::new(false));
    let stop_bg = stop.clone();
    let handle = std::thread::Builder::new()
        .name("carplay-dhcp".to_owned())
        .spawn(move || {
            let _sock = sock;
            let mut buf = [0u8; 1500];
            while !stop_bg.load(Ordering::Acquire) {
                let n = unsafe { libc::recv(_sock.0, buf.as_mut_ptr().cast(), buf.len(), 0) };
                if n <= 0 {
                    continue;
                }
                if let Some(reply) = build_dhcp_reply(&buf[..n as usize]) {
                    let mut dst: libc::sockaddr_in = unsafe { mem::zeroed() };
                    dst.sin_family = libc::AF_INET as libc::sa_family_t;
                    dst.sin_port = 68u16.to_be();
                    dst.sin_addr = libc::in_addr {
                        s_addr: u32::from_ne_bytes(reply.dest_ip.octets()),
                    };
                    let _ = unsafe {
                        libc::sendto(
                            _sock.0,
                            reply.bytes.as_ptr().cast(),
                            reply.bytes.len(),
                            0,
                            (&dst as *const libc::sockaddr_in).cast(),
                            mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
                        )
                    };
                    if reply.msg_type == 5 {
                        leases.fetch_add(1, Ordering::AcqRel);
                        let ip_str = reply.assigned_ip.to_string();
                        *last_client_ip.lock() = Some(ip_str.clone());
                        on_log(format!(
                            "[车载热点] 已为手机分配无网关快连地址 {ip_str}（手机保持自身 5G 流量上网）"
                        ));
                    }
                }
            }
        })
        .map_err(|e| format!("启动 DHCP 线程失败: {e}"))?;

    Ok(DhcpState {
        stop,
        handle: Some(handle),
    })
}

/// Offline self-test verifying the routerless DHCPv4 DISCOVER -> OFFER & REQUEST -> ACK codec.
pub fn selftest_dhcp_packet() -> Result<(), String> {
    let mac = [0x90, 0x4c, 0xc5, 0x89, 0xa5, 0x8d];
    let expected_ip = assign_client_ipv4(&mac);
    if expected_ip.octets()[0..3] != [192, 168, 49] || expected_ip.octets()[3] < 20 {
        return Err(format!("invalid assigned IP {expected_ip}"));
    }

    let make_pkt = |kind: u8, req_ip: Option<Ipv4Addr>| -> Vec<u8> {
        let mut p = vec![0u8; 300];
        p[0] = 1;
        p[1] = 1;
        p[2] = 6;
        p[4..8].copy_from_slice(&[0x12, 0x34, 0x56, 0x78]);
        p[28..34].copy_from_slice(&mac);
        p[236..240].copy_from_slice(&DHCP_MAGIC_COOKIE);
        p[240..243].copy_from_slice(&[53, 1, kind]);
        let mut pos = 243;
        if let Some(ip) = req_ip {
            p[pos..pos + 2].copy_from_slice(&[50, 4]);
            p[pos + 2..pos + 6].copy_from_slice(&ip.octets());
            pos += 6;
            p[pos..pos + 2].copy_from_slice(&[54, 4]);
            p[pos + 2..pos + 6].copy_from_slice(&CAR_AP_IPV4.octets());
            pos += 6;
        }
        p[pos] = 255;
        p
    };

    let offer = build_dhcp_reply(&make_pkt(1, None)).ok_or("DHCPDISCOVER produced no offer")?;
    if offer.msg_type != 2 || offer.assigned_ip != expected_ip {
        return Err(format!("unexpected DHCPOFFER: {offer:?}"));
    }
    let ack = build_dhcp_reply(&make_pkt(3, Some(expected_ip))).ok_or("DHCPREQUEST produced no ack")?;
    if ack.msg_type != 5 || ack.assigned_ip != expected_ip {
        return Err(format!("unexpected DHCPACK: {ack:?}"));
    }
    // Verify ZERO Option 3 (Router) and ZERO Option 6 (DNS) in reply options
    let mut i = 240usize;
    while i < ack.bytes.len() {
        let code = ack.bytes[i];
        if code == 255 {
            break;
        }
        if code == 0 {
            i += 1;
            continue;
        }
        if code == 3 || code == 6 {
            return Err(format!("routerless DHCP unexpectedly emitted option {code}"));
        }
        let len = ack.bytes[i + 1] as usize;
        i += 2 + len;
    }
    // Foreign-subnet REQUEST must receive DHCPNAK (6)
    let nak = build_dhcp_reply(&make_pkt(3, Some(Ipv4Addr::new(172, 20, 10, 8))))
        .ok_or("foreign DHCPREQUEST produced no NAK")?;
    if nak.msg_type != 6 {
        return Err(format!("expected DHCPNAK(6), got {}", nak.msg_type));
    }
    Ok(())
}

// ---------------- Manager ----------------

struct ActiveApInner {
    ssid: String,
    passphrase: String,
    channel: u8,
    frequency_mhz: u32,
    bssid: Option<String>,
    dhcp: DhcpState,
}

pub struct CarSoftApManager {
    rt: tokio::runtime::Handle,
    inner: Mutex<Option<ActiveApInner>>,
    last_error: Mutex<Option<String>>,
    leases: Arc<AtomicUsize>,
    last_client_ip: Arc<Mutex<Option<String>>>,
    on_log: Arc<dyn Fn(String) + Send + Sync>,
}

impl CarSoftApManager {
    fn run_async<F, T>(&self, fut: F) -> T
    where
        F: std::future::Future<Output = T> + Send + 'static,
        T: Send + 'static,
    {
        if tokio::runtime::Handle::try_current().is_ok() {
            let rt = self.rt.clone();
            std::thread::spawn(move || rt.block_on(fut))
                .join()
                .expect("car_ap async helper thread panicked")
        } else {
            self.rt.block_on(fut)
        }
    }

    pub fn new(rt: tokio::runtime::Handle, on_log: Arc<dyn Fn(String) + Send + Sync>) -> Arc<Self> {
        Arc::new(Self {
            rt,
            inner: Mutex::new(None),
            last_error: Mutex::new(None),
            leases: Arc::new(AtomicUsize::new(0)),
            last_client_ip: Arc::new(Mutex::new(None)),
            on_log,
        })
    }

    pub fn status(&self) -> CarSoftApStatus {
        let g = self.inner.lock();
        let leases = self.leases.load(Ordering::Acquire);
        let last_client_ip = self.last_client_ip.lock().clone();
        let err = self.last_error.lock().clone();
        if let Some(ref a) = *g {
            let live_iw = read_iw_ap_info(CAR_AP_IFACE);
            let live = live_iw.as_ref().map(|i| i.is_ap).unwrap_or(false)
                && iface_has_ipv4(CAR_AP_IFACE, CAR_AP_IPV4);
            let cur_freq = live_iw
                .as_ref()
                .filter(|i| i.is_ap && i.frequency_mhz > 0)
                .map(|i| i.frequency_mhz)
                .unwrap_or(a.frequency_mhz);
            let cur_ch = live_iw
                .as_ref()
                .filter(|i| i.is_ap && i.frequency_mhz > 0)
                .map(|i| {
                    if i.channel > 0 {
                        i.channel
                    } else {
                        freq_to_channel(i.frequency_mhz)
                    }
                })
                .unwrap_or(a.channel);
            CarSoftApStatus {
                supported: is_softap_supported(),
                active: live,
                iface: CAR_AP_IFACE.to_owned(),
                ssid: a.ssid.clone(),
                channel: cur_ch,
                frequency_mhz: cur_freq,
                band: if cur_freq >= 5000 {
                    "5 GHz".to_owned()
                } else {
                    "2.4 GHz".to_owned()
                },
                ipv4: CAR_AP_IPV4.to_string(),
                bssid: live_iw
                    .as_ref()
                    .and_then(|i| i.addr.clone())
                    .or_else(|| a.bssid.clone()),
                dhcp_leases: leases,
                last_client_ip,
                error: if live { None } else { err },
            }
        } else {
            let mut st = CarSoftApStatus::idle();
            st.dhcp_leases = leases;
            st.last_client_ip = last_client_ip;
            st.error = err;
            st
        }
    }

    pub fn clear_last_client_ip(&self) {
        *self.last_client_ip.lock() = None;
    }

    pub fn stop(&self) {
        let mut g = self.inner.lock();
        if let Some(mut old) = g.take() {
            old.dhcp.stop.store(true, Ordering::Release);
            if let Some(h) = old.dhcp.handle.take() {
                let _ = h.join();
            }
        }
        *self.last_client_ip.lock() = None;
        self.leases.store(0, Ordering::Release);
        self.run_async(wpa_remove_iface(CAR_AP_IFACE));
        let _ = run_cmd("/usr/sbin/iw", &["dev", CAR_AP_IFACE, "del"]);
    }

    pub fn ensure_started(&self, ssid: &str, passphrase: &str) -> Result<CarSoftApStatus, String> {
        let ssid_clean = ssid.trim();
        if ssid_clean.is_empty() || passphrase.len() < 8 {
            return Err("车载热点名称为空或密码不足 8 位".to_owned());
        }
        if !is_softap_supported() {
            return Err("当前车机未发现无线 phy / iw / D-Bus，无法创建内置 5GHz 虚拟热点".to_owned());
        }
        let Some(phy) = wireless_phy_name() else {
            return Err("当前车机未发现无线 phy，无法创建内置 5GHz 虚拟热点".to_owned());
        };

        let mut g = self.inner.lock();
        if let Some(ref cur) = *g {
            let still_live = cur.ssid == ssid_clean
                && cur.passphrase == passphrase
                && read_iw_ap_info(CAR_AP_IFACE).map(|i| i.is_ap).unwrap_or(false)
                && iface_has_ipv4(CAR_AP_IFACE, CAR_AP_IPV4);
            if still_live {
                return Ok(CarSoftApStatus {
                    supported: true,
                    active: true,
                    iface: CAR_AP_IFACE.to_owned(),
                    ssid: cur.ssid.clone(),
                    channel: cur.channel,
                    frequency_mhz: cur.frequency_mhz,
                    band: if cur.frequency_mhz >= 5000 { "5 GHz".to_owned() } else { "2.4 GHz".to_owned() },
                    ipv4: CAR_AP_IPV4.to_string(),
                    bssid: cur.bssid.clone(),
                    dhcp_leases: self.leases.load(Ordering::Acquire),
                    last_client_ip: self.last_client_ip.lock().clone(),
                    error: None,
                });
            }
        }

        // Tear down stale state before creating fresh AP
        if let Some(mut old) = g.take() {
            old.dhcp.stop.store(true, Ordering::Release);
            if let Some(h) = old.dhcp.handle.take() {
                let _ = h.join();
            }
        }
        self.run_async(wpa_remove_iface(CAR_AP_IFACE));
        let _ = run_cmd("/usr/sbin/iw", &["dev", CAR_AP_IFACE, "del"]);
        std::thread::sleep(Duration::from_millis(150));

        let ap_mac = derive_ap_mac();
        let ap_mac_str = format_mac(ap_mac);

        let wlan0 = read_wlan0_link();
        let mut freqs: Vec<u32> = Vec::new();
        let push_uniq = |list: &mut Vec<u32>, f: u32| {
            if !list.contains(&f) {
                list.push(f);
            }
        };
        if let Some(f5) = wlan0.freq_mhz.filter(|&f| f >= 5000) {
            // wlan0 is already on 5GHz: try same-channel 5GHz SCC (with matching BI + HT20) first,
            // then immediately fall back to the independent 2.4GHz DBS MAC (Ch 6 / Ch 1).
            push_uniq(&mut freqs, f5);
            push_uniq(&mut freqs, 2437);
            push_uniq(&mut freqs, 2412);
            push_uniq(&mut freqs, 5745);
        } else {
            // wlan0 is idle or on 2.4GHz: 5GHz DBS MAC is completely free.
            push_uniq(&mut freqs, 5745); // 5GHz Ch 149 (UNII-3 33dBm)
            push_uniq(&mut freqs, 5805); // 5GHz Ch 161
            push_uniq(&mut freqs, 2437); // 2.4GHz Ch 6 fallback
        }

        let mut started_info: Option<IwApInfo> = None;
        let mut last_cfg_err: Option<String> = None;

        for (attempt_idx, freq) in freqs.into_iter().enumerate() {
            if attempt_idx > 0 {
                self.run_async(wpa_remove_iface(CAR_AP_IFACE));
                let _ = run_cmd("/usr/sbin/iw", &["dev", CAR_AP_IFACE, "del"]);
                std::thread::sleep(Duration::from_millis(150));
            }

            let created = run_cmd(
                "/usr/sbin/iw",
                &["phy", phy.as_str(), "interface", "add", CAR_AP_IFACE, "type", "managed", "addr", &ap_mac_str],
            ) || run_cmd(
                "/usr/sbin/iw",
                &["phy", phy.as_str(), "interface", "add", CAR_AP_IFACE, "type", "managed"],
            ) || run_cmd(
                "/usr/sbin/iw",
                &["phy", phy.as_str(), "interface", "add", CAR_AP_IFACE, "type", "__ap"],
            );
            if !created {
                last_cfg_err = Some(format!("iw phy {phy} 创建虚拟热点网卡 ve-cp0 失败"));
                continue;
            }
            let _ = run_cmd("/sbin/sysctl", &["-w", "net.ipv6.conf.ve-cp0.disable_ipv6=0"]);
            let _ = run_cmd("/sbin/ip", &["link", "set", "dev", CAR_AP_IFACE, "up"]);

            let if_path = match self.run_async(wpa_ensure_iface(CAR_AP_IFACE)) {
                Ok(p) => p,
                Err(e) => {
                    last_cfg_err = Some(e);
                    continue;
                }
            };

            let path_c = if_path.clone();
            let ssid_c = ssid_clean.to_owned();
            let pass_c = passphrase.to_owned();
            let bi = wlan0.beacon_int;
            let narrow_20mhz = wlan0.freq_mhz.is_some();
            if let Err(e) = self.run_async(async move {
                wpa_configure_ap_dbus(&path_c, &ssid_c, &pass_c, freq, bi, narrow_20mhz).await
            }) {
                last_cfg_err = Some(e);
            }
            for _ in 0..14 {
                std::thread::sleep(Duration::from_millis(200));
                if let Some(info) = read_iw_ap_info(CAR_AP_IFACE) {
                    if info.is_ap && info.frequency_mhz > 0 {
                        started_info = Some(info);
                        break;
                    }
                }
            }
            if started_info.is_some() {
                break;
            }
            // Fallback via wpa_cli control socket if D-Bus AP setup did not transition to AP mode
            if wpa_configure_ap_cli(CAR_AP_IFACE, ssid_clean, passphrase, freq) {
                for _ in 0..10 {
                    std::thread::sleep(Duration::from_millis(200));
                    if let Some(info) = read_iw_ap_info(CAR_AP_IFACE) {
                        if info.is_ap && info.frequency_mhz > 0 {
                            started_info = Some(info);
                            break;
                        }
                    }
                }
            }
            if started_info.is_some() {
                break;
            }
        }

        let Some(ap_info) = started_info else {
            self.run_async(wpa_remove_iface(CAR_AP_IFACE));
            let _ = run_cmd("/usr/sbin/iw", &["dev", CAR_AP_IFACE, "del"]);
            let err = format!(
                "车机 5GHz/2.4GHz 虚拟热点启动超时 ({})",
                last_cfg_err.unwrap_or_else(|| "ve-cp0 未进入 AP 模式".to_owned())
            );
            *self.last_error.lock() = Some(err.clone());
            return Err(err);
        };

        let _ = run_cmd("/sbin/sysctl", &["-w", "net.ipv6.conf.ve-cp0.disable_ipv6=0"]);
        let _ = run_cmd("/sbin/ip", &["link", "set", "dev", CAR_AP_IFACE, "up"]);
        if !run_cmd(
            "/sbin/ip",
            &["addr", "replace", CAR_AP_SUBNET_CIDR, "brd", "192.168.49.255", "dev", CAR_AP_IFACE],
        ) {
            self.run_async(wpa_remove_iface(CAR_AP_IFACE));
            let _ = run_cmd("/usr/sbin/iw", &["dev", CAR_AP_IFACE, "del"]);
            let err = "为 ve-cp0 配置 192.168.49.1/24 失败".to_owned();
            *self.last_error.lock() = Some(err.clone());
            return Err(err);
        }

        let dhcp = match spawn_routerless_dhcp(
            CAR_AP_IFACE.to_owned(),
            self.leases.clone(),
            self.last_client_ip.clone(),
            self.on_log.clone(),
        ) {
            Ok(d) => d,
            Err(e) => {
                self.run_async(wpa_remove_iface(CAR_AP_IFACE));
                let _ = run_cmd("/usr/sbin/iw", &["dev", CAR_AP_IFACE, "del"]);
                *self.last_error.lock() = Some(e.clone());
                return Err(e);
            }
        };

        let ch = if ap_info.channel > 0 {
            ap_info.channel
        } else {
            freq_to_channel(ap_info.frequency_mhz)
        };
        let bssid = ap_info.addr.or(Some(ap_mac_str));
        let band = if ap_info.frequency_mhz >= 5000 {
            "5 GHz".to_owned()
        } else {
            "2.4 GHz".to_owned()
        };

        *g = Some(ActiveApInner {
            ssid: ssid_clean.to_owned(),
            passphrase: passphrase.to_owned(),
            channel: ch,
            frequency_mhz: ap_info.frequency_mhz,
            bssid: bssid.clone(),
            dhcp,
        });
        *self.last_error.lock() = None;

        Ok(CarSoftApStatus {
            supported: true,
            active: true,
            iface: CAR_AP_IFACE.to_owned(),
            ssid: ssid_clean.to_owned(),
            channel: ch,
            frequency_mhz: ap_info.frequency_mhz,
            band,
            ipv4: CAR_AP_IPV4.to_string(),
            bssid,
            dhcp_leases: self.leases.load(Ordering::Acquire),
            last_client_ip: self.last_client_ip.lock().clone(),
            error: None,
        })
    }
}
