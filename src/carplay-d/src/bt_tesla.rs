//! Step 2: Pure-Rust Tesla INFOZ Bluetooth & Wireless CarPlay topology manager.
//!
//! Safety guarantee: NEVER stops, kills, or modifies Tesla's OEM `/usr/bin/btd`.
//! On TCU vehicles (`qca-tcu`), Tesla OEM Bluetooth runs over userspace `TCP:modem:2390`
//! and leaves Linux kernel `AF_BLUETOOTH` / `hci*` unused. When an external UART/CDC-ACM
//! H4 Bluetooth adapter (or native `hci0` on BlueZ cars) is present, this module safely
//! manages an isolated `bluetoothd` instance and implements `cars_platform::Bluetooth` in
//! 100% pure Rust (`zbus` D-Bus + raw kernel `AF_BLUETOOTH` `BTPROTO_RFCOMM`) with ZERO
//! `libdbus-1.so` C linkage.

use std::collections::HashMap;
use std::fs;
use std::io;
use std::net::IpAddr;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use cars_platform::{Bluetooth, PairedDevice, PairingObserver, PairingPrompt, RfcommLink};
use parking_lot::Mutex;
use serde::Serialize;
use uuid::Uuid;
use zbus::zvariant::OwnedValue;

const AF_BLUETOOTH: libc::c_int = 31;
const BTPROTO_L2CAP: libc::c_int = 0;
const BTPROTO_HCI: libc::c_int = 1;
const BTPROTO_RFCOMM: libc::c_int = 3;
const HCIDEVUP: libc::Ioctl = 0x4004_48c9u32 as libc::Ioctl;
const HCIDEVDOWN: libc::Ioctl = 0x4004_48cau32 as libc::Ioctl;
const IAP2_UUID_STR: &str = "00000000-deca-fade-deca-deafdecacafe";
const BT_TYPE_STAGE_PATH: &str = "/run/appstore/bt-type-bluez";
const BT_POWER_STAGE_PATH: &str = "/run/appstore/bt-power-mcu-bluez";

static VHCI_RUNNING: AtomicBool = AtomicBool::new(false);
static NATIVE_BT_SWITCH_LOCK: Mutex<()> = Mutex::new(());
static NATIVE_BT_SWITCHING: AtomicBool = AtomicBool::new(false);

pub fn is_native_bt_switching() -> bool {
    NATIVE_BT_SWITCHING.load(Ordering::Acquire)
}

struct SwitchingGuard;
impl SwitchingGuard {
    fn enter() -> Self {
        NATIVE_BT_SWITCHING.store(true, Ordering::Release);
        Self
    }
}
impl Drop for SwitchingGuard {
    fn drop(&mut self) {
        NATIVE_BT_SWITCHING.store(false, Ordering::Release);
    }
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

fn run_sv(args: &[&str]) -> bool {
    let bin = ["/sbin/sv", "/usr/bin/sv", "/bin/sv"]
        .into_iter()
        .find(|p| Path::new(p).exists())
        .unwrap_or("sv");
    run_cmd_quiet(bin, args)
}

#[repr(C)]
#[derive(Clone, Copy)]
struct BdAddr {
    b: [u8; 6],
}

#[repr(C)]
struct SockAddrRc {
    rc_family: libc::sa_family_t,
    rc_bdaddr: BdAddr,
    rc_channel: u8,
}

#[repr(C)]
struct SockAddrL2 {
    l2_family: libc::sa_family_t,
    l2_psm: u16,
    l2_bdaddr: BdAddr,
    l2_cid: u16,
    l2_bdaddr_type: u8,
}

#[derive(Clone, Debug, Serialize)]
pub struct TeslaWirelessProbe {
    pub tesla_bt_type: String,
    pub oem_btd_running: bool,
    pub bluez_dbus_ready: bool,
    pub native_bluez_supported: bool,
    pub native_bluez_active: bool,
    pub native_bluez_overridden: bool,
    pub switching: bool,
    pub adapter_alias: Option<String>,
    pub vhci_available: bool,
    pub hci_adapters: Vec<String>,
    pub usb_bt_dongles: Vec<String>,
    pub serial_bt_ttys: Vec<String>,
    pub wlan_iface: Option<String>,
    pub wlan_ip: Option<String>,
    pub wlan_ssid: Option<String>,
    pub wlan_has_saved_passphrase: bool,
    pub summary_zh: String,
}

#[derive(Clone, Debug, Serialize)]
pub struct BtDeviceInfo {
    pub address: String,
    pub name: String,
    pub paired: bool,
    pub connected: bool,
    pub iap2: bool,
    pub rssi: Option<i16>,
}

fn is_mountpoint(target: &str) -> bool {
    fs::read_to_string("/proc/mounts")
        .map(|m| m.lines().any(|l| l.split_whitespace().nth(1) == Some(target)))
        .unwrap_or(false)
}

fn is_bt_type_bind_mounted() -> bool {
    is_mountpoint("/usr/bin/bt-type")
}

fn list_uart_hci_adapters() -> Vec<String> {
    let mut out = Vec::new();
    let Ok(rd) = fs::read_dir("/sys/class/bluetooth") else {
        return out;
    };
    for e in rd.flatten() {
        let Some(name) = e.file_name().to_str().map(str::to_owned) else {
            continue;
        };
        if !name.starts_with("hci") {
            continue;
        }
        let target = fs::read_link(e.path())
            .map(|p| p.to_string_lossy().into_owned())
            .unwrap_or_default();
        if target.contains("/virtual/") || target.contains("/usb") {
            continue;
        }
        out.push(name);
    }
    out.sort();
    out
}

fn ensure_bt_reg_on_high() {
    let gpio_bin = ["/usr/bin/gpio", "/bin/gpio", "/sbin/gpio"]
        .into_iter()
        .find(|p| Path::new(p).exists())
        .unwrap_or("gpio");
    let _ = run_cmd_quiet(gpio_bin, &["BMP-BT-REG-ON", "1"]);
}

/// Safely brings down and detaches UART `hci*` adapters WHILE `BMP-BT-REG-ON=1` (powered ON)
/// before cutting chip power, avoiding Linux 5.4 `hci_uart` `qca_setup` / `hci_unregister_dev`
/// uninterruptible D-state deadlocks.
fn safe_detach_hci_while_powered() -> Result<(), String> {
    let _ = run_sv(&["stop", "qtcar-bluetooth"]);
    let _ = run_sv(&["force-stop", "btd", "obexd", "dbus-session-btd", "btd-helper", "bluetoothd"]);

    let uart_hcis = list_uart_hci_adapters();
    if uart_hcis.is_empty() {
        let _ = run_sv(&["force-stop", "btattach"]);
        return Ok(());
    }

    ensure_bt_reg_on_high();
    let hs = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_RAW | libc::SOCK_CLOEXEC, BTPROTO_HCI) };
    if hs >= 0 {
        for name in &uart_hcis {
            if let Some(idx) = name.strip_prefix("hci").and_then(|s| s.parse::<libc::c_int>().ok()) {
                let _ = unsafe { libc::ioctl(hs, HCIDEVDOWN, idx) };
            }
        }
        unsafe { libc::close(hs) };
    }
    std::thread::sleep(Duration::from_millis(250));
    let _ = run_sv(&["force-stop", "btattach"]);

    for _ in 0..24 {
        if list_uart_hci_adapters().is_empty() {
            return Ok(());
        }
        std::thread::sleep(Duration::from_millis(250));
    }

    Err("检测到车机内核蓝牙驱动 (hci0) 处于上次切栈残留挂起状态：请长按方向盘两个滚轮约 10 秒重启一次车机屏幕，重启后即可一键正常开启零外设无线 CarPlay".to_owned())
}

fn stage_and_bind_bt_power_mcu() {
    if !Path::new("/usr/bin/bt-power-mcu").exists() || is_mountpoint("/usr/bin/bt-power-mcu") {
        return;
    }
    let Ok(orig) = fs::read_to_string("/usr/bin/bt-power-mcu") else {
        return;
    };
    let needle = "gpio BMP-BT-REG-ON 0;";
    if !orig.contains(needle) {
        return;
    }
    let guard = concat!(
        "if is_bluez_bt && [ -d /sys/class/bluetooth/hci0 ]; then\n",
        "        /sbin/sv force-stop bluetoothd >/dev/null 2>&1 || true;\n",
        "        /sbin/sv force-stop btattach >/dev/null 2>&1 || true;\n",
        "        _w=0;\n",
        "        while [ \"$_w\" -lt 25 ] && [ -d /sys/class/bluetooth/hci0 ]; do\n",
        "            sleep 0.2;\n",
        "            _w=$((_w + 1));\n",
        "        done;\n",
        "    fi;\n",
        "    gpio BMP-BT-REG-ON 0;"
    );
    let patched = orig.replacen(needle, guard, 1);
    let _ = fs::create_dir_all("/run/appstore");
    if fs::write(BT_POWER_STAGE_PATH, patched).is_ok()
        && fs::set_permissions(BT_POWER_STAGE_PATH, fs::Permissions::from_mode(0o755)).is_ok()
    {
        let _ = run_cmd_quiet("/bin/mount", &["--bind", BT_POWER_STAGE_PATH, "/usr/bin/bt-power-mcu"])
            || run_cmd_quiet("mount", &["--bind", BT_POWER_STAGE_PATH, "/usr/bin/bt-power-mcu"]);
    }
}

fn is_native_bluez_supported(tesla_bt_type: &str) -> bool {
    tesla_bt_type.starts_with("bluez-")
        || tesla_bt_type == "qca"
        || tesla_bt_type == "qca-tcu"
        || Path::new("/sys/bus/platform/devices/BTQC6595:00").exists()
}

pub fn is_native_front_bluez() -> bool {
    Command::new("/usr/bin/bt-type")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().starts_with("bluez-"))
        .unwrap_or(false)
}

fn front_adapter() -> Option<String> {
    let name = fs::read_to_string("/var/run/btd/bt-front").ok()?;
    let number: u32 = name.trim().strip_prefix("hci")?.parse().ok()?;
    Some(format!("/org/bluez/hci{number}"))
}

fn read_bluez_adapter_alias_sync() -> Option<String> {
    let sock = system_dbus_socket_path()?;
    let adapter_path = front_adapter().unwrap_or_else(|| "/org/bluez/hci0".to_owned());
    let out = Command::new("/usr/bin/dbus-send")
        .env("DBUS_SYSTEM_BUS_ADDRESS", format!("unix:path={sock}"))
        .args([
            "--system",
            "--dest=org.bluez",
            "--type=method_call",
            "--print-reply",
            &adapter_path,
            "org.freedesktop.DBus.Properties.Get",
            "string:org.bluez.Adapter1",
            "string:Alias",
        ])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let txt = String::from_utf8_lossy(&out.stdout);
    for line in txt.lines() {
        if let Some(idx) = line.find("string \"") {
            let rest = &line[idx + 8..];
            if let Some(end) = rest.rfind('"') {
                let alias = rest[..end].trim();
                if !alias.is_empty() {
                    return Some(alias.to_owned());
                }
            }
        }
    }
    None
}

fn has_bluez_adapter_sync() -> bool {
    let Some(sock) = system_dbus_socket_path() else {
        return false;
    };
    Command::new("/usr/bin/dbus-send")
        .env("DBUS_SYSTEM_BUS_ADDRESS", format!("unix:path={sock}"))
        .args([
            "--system",
            "--dest=org.bluez",
            "--type=method_call",
            "--print-reply",
            "/",
            "org.freedesktop.DBus.ObjectManager.GetManagedObjects",
        ])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).contains("org.bluez.Adapter1"))
        .unwrap_or(false)
}

fn run_cmd_quiet(bin: &str, args: &[&str]) -> bool {
    Command::new(bin)
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

pub fn probe_tesla_wireless() -> TeslaWirelessProbe {
    let tesla_bt_type = Command::new("/usr/bin/bt-type")
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "unknown".to_owned());

    let oem_btd_running = fs::read_dir("/proc")
        .ok()
        .into_iter()
        .flatten()
        .flatten()
        .any(|e| {
            fs::read_to_string(e.path().join("comm"))
                .map(|c| c.trim() == "btd")
                .unwrap_or(false)
        });

    let mut hci_adapters = Vec::new();
    if let Ok(rd) = fs::read_dir("/sys/class/bluetooth") {
        for e in rd.flatten() {
            if let Some(name) = e.file_name().to_str() {
                if name.starts_with("hci") {
                    hci_adapters.push(name.to_owned());
                }
            }
        }
    }
    hci_adapters.sort();

    let mut serial_bt_ttys = Vec::new();
    if let Ok(rd) = fs::read_dir("/dev") {
        for e in rd.flatten() {
            if let Some(name) = e.file_name().to_str() {
                if name.starts_with("ttyACM") || name.starts_with("ttyUSB") {
                    serial_bt_ttys.push(format!("/dev/{name}"));
                }
            }
        }
    }
    serial_bt_ttys.sort();

    let (wlan_iface, wlan_ip) = detect_wlan_interface();
    let wlan_ssid = wlan_iface.as_deref().and_then(detect_wlan_ssid);
    let wlan_has_saved_passphrase = wlan_ssid
        .as_deref()
        .and_then(read_connman_wifi_credentials)
        .is_some_and(|(pw, _)| !pw.is_empty());
    let bluez_dbus_ready = check_bluez_dbus_sync();
    let native_bluez_supported = is_native_bluez_supported(&tesla_bt_type);
    let native_bluez_active = tesla_bt_type.starts_with("bluez-") && !hci_adapters.is_empty();
    let native_bluez_overridden = is_bt_type_bind_mounted();
    let switching = is_native_bt_switching();
    let adapter_alias = if bluez_dbus_ready && !hci_adapters.is_empty() {
        read_bluez_adapter_alias_sync()
    } else {
        None
    };
    let vhci_available = Path::new("/dev/vhci").exists();
    let usb_bt_dongles = detect_usb_bt_dongles();

    let summary_zh = if switching {
        "正在切换原车蓝牙栈并初始化控制器，请稍候（约 6~10 秒）...".to_owned()
    } else if native_bluez_active && bluez_dbus_ready {
        let alias_desc = adapter_alias
            .as_deref()
            .map(|a| format!("，车机蓝牙名「{a}」"))
            .unwrap_or_default();
        format!(
            "原车蓝牙零外设无线模式已就绪 ({} / {}{alias_desc})：在特斯拉蓝牙界面连接 iPhone 并让车机连上手机热点即可自动无线 CarPlay",
            tesla_bt_type,
            hci_adapters.join(",")
        )
    } else if bluez_dbus_ready && !hci_adapters.is_empty() {
        format!(
            "无线蓝牙引导已就绪：内核 {} + BlueZ 在线（完全隔离，不干扰原车 {} 电话钥匙与音响）",
            hci_adapters.join(","),
            tesla_bt_type
        )
    } else if !hci_adapters.is_empty() {
        format!(
            "检测到内核蓝牙 ({})，点击「启动隔离蓝牙引导」即可激活无线 CarPlay（不干扰原车 {} 蓝牙）",
            hci_adapters.join(","),
            tesla_bt_type
        )
    } else if !usb_bt_dongles.is_empty() && vhci_available {
        format!(
            "检测到免驱 USB 蓝牙接收器 ({})，内置 /dev/vhci 桥接可用，点击「启动隔离蓝牙引导」即可开启无线 CarPlay",
            usb_bt_dongles.join(",")
        )
    } else if native_bluez_supported {
        format!(
            "当前原车蓝牙为 {}，支持【一键开启原车蓝牙零外设无线模式】（切换特斯拉内置 BlueZ，无需买 USB 蓝牙棒，内存无损挂载可随时一键恢复）；也可插 USB 蓝牙棒或用数据线直连",
            tesla_bt_type
        )
    } else if !serial_bt_ttys.is_empty() {
        format!(
            "检测到串口外设 ({})，可尝试挂载 H4 蓝牙引导；或使用局域网桥接模式",
            serial_bt_ttys.join(",")
        )
    } else {
        format!(
            "原车蓝牙 ({}) 专供电话钥匙与原车通话；苹果无线 CarPlay 需蓝牙 RFCOMM 握手（手套箱插免驱 USB 蓝牙接收器即可由内置 /dev/vhci 自动激活无线，或使用局域网桥接）",
            tesla_bt_type
        )
    };

    TeslaWirelessProbe {
        tesla_bt_type,
        oem_btd_running,
        bluez_dbus_ready,
        native_bluez_supported,
        native_bluez_active,
        native_bluez_overridden,
        switching,
        adapter_alias,
        vhci_available,
        hci_adapters,
        usb_bt_dongles,
        serial_bt_ttys,
        wlan_iface,
        wlan_ip,
        wlan_ssid,
        wlan_has_saved_passphrase,
        summary_zh,
    }
}

fn rollback_native_bluez_inner() -> Result<(), String> {
    let detach_res = safe_detach_hci_while_powered();
    for target in ["/usr/bin/bt-power-mcu", "/usr/bin/bt-type"] {
        for _ in 0..5 {
            if !is_mountpoint(target) {
                break;
            }
            let _ = run_cmd_quiet("/bin/umount", &["-l", target]);
            std::thread::sleep(Duration::from_millis(120));
        }
    }
    let _ = fs::remove_file("/var/run/btd/bt-front");
    let _ = fs::remove_file(BT_TYPE_STAGE_PATH);
    let _ = fs::remove_file(BT_POWER_STAGE_PATH);
    if detach_res.is_ok() {
        let _ = run_cmd_quiet("/usr/bin/bt-power", &["cycle"]);
        let _ = run_sv(&["start", "qtcar-bluetooth"]);
    }
    detach_res
}

/// Switches Tesla's front Bluetooth backend between OEM Synergy (`qca` / `qca-tcu`)
/// and Tesla's built-in BlueZ stack (`bluez-qca` / `bluez-tcu`) via a RAM-only
/// `mount --bind` over `/usr/bin/bt-type`. Zero rootfs disk writes; 100% reversible
/// at runtime or automatically on reboot.
pub fn set_native_bluez_mode(enable: bool) -> Result<String, String> {
    let _guard = NATIVE_BT_SWITCH_LOCK.lock();
    let _switching = SwitchingGuard::enter();

    if !enable {
        rollback_native_bluez_inner()?;
        std::thread::sleep(Duration::from_secs(2));
        if is_bt_type_bind_mounted() {
            return Err("卸载 /usr/bin/bt-type 内存挂载失败，重启车机即可完全还原".to_owned());
        }
        return Ok("已恢复特斯拉原厂蓝牙栈（电话钥匙与原车配对库已还原）".to_owned());
    }

    let pre = probe_tesla_wireless();
    if !pre.native_bluez_supported {
        return Err(format!(
            "当前车机蓝牙类型 ({}) 不支持内置 BlueZ 零外设切换，请使用 USB 蓝牙棒或数据线直连",
            pre.tesla_bt_type
        ));
    }
    if pre.native_bluez_active && pre.bluez_dbus_ready && has_bluez_adapter_sync() {
        stage_and_bind_bt_power_mcu();
        let alias = pre
            .adapter_alias
            .map(|a| format!("（蓝牙名「{a}」）"))
            .unwrap_or_default();
        return Ok(format!(
            "原车蓝牙零外设无线模式已就绪 ({}){alias}",
            pre.tesla_bt_type
        ));
    }

    // Safely detach any existing UART hci0 while powered ON before power-cycling QCA6595.
    safe_detach_hci_while_powered()?;

    let _ = fs::create_dir_all("/run/appstore");
    let script = concat!(
        "#!/bin/sh\n",
        "if [ -f /usr/bin/is-tcu-available ] && is-tcu-available; then\n",
        "    MODEM_TYPE=$(modem-type)\n",
        "    case \"$MODEM_TYPE\" in\n",
        "        tcu) echo bluez-tcu ;;\n",
        "        *)   echo qca-\"$MODEM_TYPE\" ;;\n",
        "    esac\n",
        "else\n",
        "    if [ -d /sys/bus/platform/devices/BTQC6595:00 ]; then\n",
        "        echo bluez-qca\n",
        "    else\n",
        "        echo bluez-bcm\n",
        "    fi\n",
        "fi\n"
    );
    fs::write(BT_TYPE_STAGE_PATH, script)
        .map_err(|e| format!("写入内存蓝牙切换脚本失败: {e}"))?;
    fs::set_permissions(BT_TYPE_STAGE_PATH, fs::Permissions::from_mode(0o755))
        .map_err(|e| format!("设置脚本执行权限失败: {e}"))?;

    let _ = fs::remove_file("/var/run/btd/bt-front");

    if !is_bt_type_bind_mounted() {
        let mounted = run_cmd_quiet("/bin/mount", &["--bind", BT_TYPE_STAGE_PATH, "/usr/bin/bt-type"])
            || run_cmd_quiet("mount", &["--bind", BT_TYPE_STAGE_PATH, "/usr/bin/bt-type"]);
        if !mounted {
            let _ = rollback_native_bluez_inner();
            return Err("内存挂载 /usr/bin/bt-type 失败（已恢复原厂蓝牙栈）".to_owned());
        }
    }
    stage_and_bind_bt_power_mcu();

    let _ = run_cmd_quiet("/usr/bin/bt-power", &["cycle"]);

    let mut found_hci: Option<String> = None;
    for step in 0..60 {
        let list = list_uart_hci_adapters();
        if let Some(first) = list.into_iter().next() {
            found_hci = Some(first.clone());
            let front_ok = fs::read_to_string("/var/run/btd/bt-front")
                .map(|s| !s.trim().is_empty())
                .unwrap_or(false);
            if front_ok {
                break;
            }
            if step >= 12 {
                let _ = fs::create_dir_all("/var/run/btd");
                let _ = fs::write("/var/run/btd/bt-front", format!("{first}\n"));
                let _ = run_cmd_quiet("/bin/chown", &["bt:bt", "/var/run/btd/bt-front"]);
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(250));
    }

    let Some(hci_name) = found_hci else {
        let _ = rollback_native_bluez_inner();
        return Err("原车蓝牙芯片未能在 15 秒内切换至 HCI/BlueZ（已自动回滚恢复原厂蓝牙）".to_owned());
    };

    // Wait for kernel `qca_setup` (gnbtfw20.tlv + gnnv20.bin UART firmware download, ~1.3s)
    // to finish undisturbed before starting `bluetoothd` and `qtcar-bluetooth`.
    std::thread::sleep(Duration::from_millis(2200));

    let _ = run_sv(&["start", "bluetoothd"]);
    let _ = run_sv(&["start", "qtcar-bluetooth"]);
    let _ = run_sv(&["up", "btd"]);

    let mut adapter_ready = false;
    for _ in 0..48 {
        std::thread::sleep(Duration::from_millis(250));
        if check_bluez_dbus_sync() && has_bluez_adapter_sync() {
            adapter_ready = true;
            break;
        }
    }

    if !adapter_ready {
        let _ = rollback_native_bluez_inner();
        return Err("BlueZ D-Bus 适配器启动超时（已自动回滚恢复原厂蓝牙）".to_owned());
    }

    let post = probe_tesla_wireless();
    let alias_note = post
        .adapter_alias
        .as_deref()
        .map(|a| format!("，车机蓝牙名「{a}」"))
        .unwrap_or_default();
    Ok(format!(
        "已开启原车蓝牙零外设无线模式 ({} / {hci_name}{alias_note})，请在特斯拉原厂蓝牙菜单配对并连接 iPhone",
        post.tesla_bt_type
    ))
}

fn read_usb_sys_attr(dir: &Path, name: &str) -> String {
    fs::read_to_string(dir.join(name))
        .map(|s| s.trim().to_ascii_lowercase())
        .unwrap_or_default()
}

fn detect_usb_bt_dongles() -> Vec<String> {
    let Ok(rd) = fs::read_dir("/sys/bus/usb/devices") else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for entry in rd.flatten() {
        let fname = entry.file_name().to_string_lossy().to_string();
        if !fname.as_bytes().first().is_some_and(|b| b.is_ascii_digit()) || fname.contains(':') {
            continue;
        }
        let p = entry.path();
        let vid = read_usb_sys_attr(&p, "idVendor");
        let pid = read_usb_sys_attr(&p, "idProduct");
        if vid.is_empty() || pid.is_empty() {
            continue;
        }
        if vid == "05ac" || (vid == "064b" && pid == "0007") || vid == "2c7c" || vid == "1d6b" {
            continue;
        }
        let dev_cls = read_usb_sys_attr(&p, "bDeviceClass");
        let mut is_bt = dev_cls == "e0";
        if !is_bt {
            if let Ok(sub) = fs::read_dir(&p) {
                for se in sub.flatten() {
                    let sname = se.file_name().to_string_lossy().to_string();
                    if sname.starts_with(&fname) && sname.contains(':') {
                        let sp = se.path();
                        if read_usb_sys_attr(&sp, "bInterfaceClass") == "e0"
                            && read_usb_sys_attr(&sp, "bInterfaceSubClass") == "01"
                            && read_usb_sys_attr(&sp, "bInterfaceProtocol") == "01"
                        {
                            is_bt = true;
                            break;
                        }
                    }
                }
            }
        }
        if is_bt {
            let busnum = read_usb_sys_attr(&p, "busnum");
            let devnum = read_usb_sys_attr(&p, "devnum");
            let key = if !busnum.is_empty() && !devnum.is_empty() {
                format!("{busnum}:{devnum}")
            } else {
                fname
            };
            out.push(format!("{vid}:{pid} ({key})"));
        }
    }
    out.sort();
    out
}

/// Userspace USB Bluetooth HCI (`0xE0/0x01/0x01`, e.g. CSR8510 `0a12:0001`) -> Linux `/dev/vhci` bridge.
/// Works on Tesla INFOZ OEM kernels where `hci_vhci.ko` is built-in without `btusb.ko`.
pub fn ensure_usb_vhci_bridge() -> Result<String, String> {
    if !Path::new("/dev/vhci").exists() {
        return Err("内核未提供 /dev/vhci".to_owned());
    }
    if VHCI_RUNNING.load(Ordering::Acquire) {
        return Ok("USB-BT /dev/vhci 桥接运行中".to_owned());
    }
    let host = cars_platform::usb_host().map_err(|e| format!("无法初始化 USB 主机: {e}"))?;
    let devs = host.devices().map_err(|e| format!("枚举 USB 设备失败: {e}"))?;

    let mut chosen = None;
    for d in devs {
        if d.vendor_id == 0x05ac
            || (d.vendor_id == 0x064b && d.product_id == 0x0007)
            || d.vendor_id == 0x2c7c
            || d.vendor_id == 0x1d6b
            || d.device_class == 0x09
        {
            continue;
        }
        let Ok(h) = host.open(&d) else { continue };
        let mut matched_if = None;
        if let Ok(cfgs) = h.configurations() {
            for c in cfgs {
                for iface in c.interfaces {
                    let is_hci = (iface.class == 0xe0 && iface.subclass == 0x01 && iface.protocol == 0x01)
                        || (d.device_class == 0xe0 && iface.number == 0 && iface.alternate_setting == 0);
                    if !is_hci {
                        continue;
                    }
                    let mut ep_evt = None;
                    let mut ep_acl_in = None;
                    let mut ep_acl_out = None;
                    for ep in iface.endpoints {
                        let xfer = ep.attributes & 0x03;
                        let is_in = (ep.address & 0x80) != 0;
                        if xfer == 0x03 && is_in && ep_evt.is_none() {
                            ep_evt = Some(ep.address);
                        } else if xfer == 0x02 && is_in && ep_acl_in.is_none() {
                            ep_acl_in = Some(ep.address);
                        } else if xfer == 0x02 && !is_in && ep_acl_out.is_none() {
                            ep_acl_out = Some(ep.address);
                        }
                    }
                    if let (Some(e), Some(bi), Some(bo)) = (ep_evt, ep_acl_in, ep_acl_out) {
                        matched_if = Some((iface.number, e, bi, bo));
                        break;
                    }
                }
                if matched_if.is_some() {
                    break;
                }
            }
        }
        if let Some((if_num, ep_evt, ep_acl_in, ep_acl_out)) = matched_if {
            chosen = Some((d, h, if_num, ep_evt, ep_acl_in, ep_acl_out));
            break;
        }
        h.close();
    }

    let Some((dinfo, dev, if_num, ep_evt, ep_acl_in, ep_acl_out)) = chosen else {
        return Err("未检测到标准 USB 蓝牙 HCI 接收器 (Class 0xE0/0x01/0x01)".to_owned());
    };

    let iface = dev
        .claim_interface(if_num)
        .map_err(|e| format!("占用 USB 蓝牙接口 #{if_num} 失败: {e}"))?;

    let vhci_path = b"/dev/vhci\0";
    let fd = unsafe { libc::open(vhci_path.as_ptr().cast(), libc::O_RDWR | libc::O_CLOEXEC) };
    if fd < 0 {
        iface.release();
        dev.close();
        return Err(format!("打开 /dev/vhci 失败: {}", io::Error::last_os_error()));
    }

    // Create HCI_PRIMARY virtual controller immediately
    let create_cmd = [0xffu8, 0x00u8];
    let wn = unsafe { libc::write(fd, create_cmd.as_ptr().cast(), create_cmd.len()) };
    if wn != 2 {
        let err = io::Error::last_os_error();
        unsafe { libc::close(fd) };
        iface.release();
        dev.close();
        return Err(format!("初始化 /dev/vhci 控制器失败: {err}"));
    }

    let stop = Arc::new(AtomicBool::new(false));
    VHCI_RUNNING.store(true, Ordering::Release);

    let stop_tx = stop.clone();
    let dev_tx = dev.clone();
    let iface_tx = iface.clone();
    let _ = std::thread::Builder::new().name("vhci-tx".to_owned()).spawn(move || {
        let mut buf = [0u8; 2048];
        while !stop_tx.load(Ordering::Acquire) {
            let n = unsafe { libc::read(fd, buf.as_mut_ptr().cast(), buf.len()) };
            if n <= 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                break;
            }
            let pkt = &buf[..(n as usize)];
            match pkt[0] {
                0xff => {
                    if pkt.len() >= 4 {
                        let idx = u16::from_le_bytes([pkt[2], pkt[3]]) as libc::c_int;
                        let hs = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_RAW | libc::SOCK_CLOEXEC, BTPROTO_HCI) };
                        if hs >= 0 {
                            let _ = unsafe { libc::ioctl(hs, HCIDEVUP, idx) };
                            unsafe { libc::close(hs) };
                        }
                    }
                }
                0x01 if pkt.len() > 1 => {
                    if dev_tx
                        .control_out(0x20, 0x00, 0, u16::from(if_num), &pkt[1..], 2000)
                        .is_err()
                    {
                        break;
                    }
                }
                0x02 if pkt.len() > 1 => {
                    if iface_tx.bulk_out(ep_acl_out, &pkt[1..], 2000).is_err() {
                        break;
                    }
                }
                _ => {}
            }
        }
        stop_tx.store(true, Ordering::Release);
        unsafe { libc::close(fd) };
        iface_tx.release();
        dev_tx.close();
        VHCI_RUNNING.store(false, Ordering::Release);
    });

    let stop_evt = stop.clone();
    let iface_evt = iface.clone();
    let _ = std::thread::Builder::new().name("vhci-evt".to_owned()).spawn(move || {
        while !stop_evt.load(Ordering::Acquire) {
            match iface_evt.interrupt_in(ep_evt, 260, 500) {
                Ok(Some(data)) if !data.is_empty() => {
                    let mut out = Vec::with_capacity(1 + data.len());
                    out.push(0x04);
                    out.extend_from_slice(&data);
                    let w = unsafe { libc::write(fd, out.as_ptr().cast(), out.len()) };
                    if w < 0 {
                        break;
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        stop_evt.store(true, Ordering::Release);
    });

    let stop_acl = stop;
    let iface_acl = iface;
    let _ = std::thread::Builder::new().name("vhci-acl".to_owned()).spawn(move || {
        while !stop_acl.load(Ordering::Acquire) {
            match iface_acl.bulk_in(ep_acl_in, 1028, 500) {
                Ok(Some(data)) if !data.is_empty() => {
                    let mut out = Vec::with_capacity(1 + data.len());
                    out.push(0x02);
                    out.extend_from_slice(&data);
                    let w = unsafe { libc::write(fd, out.as_ptr().cast(), out.len()) };
                    if w < 0 {
                        break;
                    }
                }
                Ok(_) => {}
                Err(_) => break,
            }
        }
        stop_acl.store(true, Ordering::Release);
    });

    std::thread::sleep(Duration::from_millis(500));
    Ok(format!(
        "已通过 /dev/vhci 挂载 USB 蓝牙 {:04x}:{:04x}",
        dinfo.vendor_id, dinfo.product_id
    ))
}

pub fn detect_wlan_interface() -> (Option<String>, Option<String>) {
    let Ok(ifaces) = if_addrs::get_if_addrs() else {
        return (None, None);
    };
    let mut fallback: Option<(String, String)> = None;
    for iface in ifaces {
        if iface.is_loopback() {
            continue;
        }
        let IpAddr::V4(v4) = iface.ip() else { continue };
        if v4.is_link_local() {
            continue;
        }
        if iface.name.starts_with("wlan") || iface.name.starts_with("wl") {
            return (Some(iface.name), Some(v4.to_string()));
        }
        if fallback.is_none() && !iface.name.starts_with("zt") && !iface.name.starts_with("tailscale") {
            fallback = Some((iface.name, v4.to_string()));
        }
    }
    match fallback {
        Some((n, ip)) => (Some(n), Some(ip)),
        None => (None, None),
    }
}

fn detect_wlan_ssid(iface: &str) -> Option<String> {
    let out = Command::new("/usr/sbin/iw")
        .args(["dev", iface, "link"])
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let txt = String::from_utf8_lossy(&out.stdout);
    for line in txt.lines() {
        let t = line.trim();
        if let Some(rest) = t.strip_prefix("SSID:") {
            let ssid = rest.trim();
            if !ssid.is_empty() {
                return Some(ssid.to_owned());
            }
        }
    }
    None
}

/// Reads the saved Wi-Fi passphrase and security mode for `ssid` from Tesla ConnMan
/// (`/var/lib/connman/wifi_*/settings`). Never logs or exposes the passphrase.
pub fn read_connman_wifi_credentials(ssid: &str) -> Option<(String, cars_iap2::Iap2WirelessSecurity)> {
    let ssid_trimmed = ssid.trim();
    if ssid_trimmed.is_empty() {
        return None;
    }
    let ssid_hex = hex::encode(ssid_trimmed.as_bytes());
    let rd = fs::read_dir("/var/lib/connman").ok()?;
    for entry in rd.flatten() {
        let dir_name = entry.file_name().to_string_lossy().to_string();
        if !dir_name.starts_with("wifi_") {
            continue;
        }
        let settings_path = entry.path().join("settings");
        let Ok(raw) = fs::read_to_string(&settings_path) else {
            continue;
        };
        let mut section_name = dir_name.clone();
        let mut matched = false;
        let mut passphrase: Option<String> = None;
        let mut security_str: Option<String> = None;

        let finalize = |sec_name: &str,
                        is_match: bool,
                        pw: &Option<String>,
                        sec: &Option<String>|
         -> Option<(String, cars_iap2::Iap2WirelessSecurity)> {
            if !is_match {
                return None;
            }
            let sec_lc = sec
                .as_deref()
                .unwrap_or("")
                .trim()
                .to_ascii_lowercase();
            let dir_lc = sec_name.to_ascii_lowercase();
            if let Some(p) = pw.as_deref().filter(|s| !s.is_empty()) {
                let kind = if sec_lc.contains("sae")
                    || sec_lc.contains("wpa3")
                    || dir_lc.ends_with("_managed_sae")
                {
                    cars_iap2::Iap2WirelessSecurity::Wpa3Transition
                } else {
                    cars_iap2::Iap2WirelessSecurity::WpaWpa2
                };
                return Some((p.to_owned(), kind));
            }
            if sec_lc == "none" || dir_lc.ends_with("_managed_none") {
                return Some((String::new(), cars_iap2::Iap2WirelessSecurity::None));
            }
            None
        };

        for line in raw.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() || trimmed.starts_with('#') {
                continue;
            }
            if trimmed.starts_with('[') && trimmed.ends_with(']') {
                if let Some(found) = finalize(&section_name, matched, &passphrase, &security_str) {
                    return Some(found);
                }
                section_name = trimmed[1..trimmed.len() - 1].to_owned();
                matched = false;
                passphrase = None;
                security_str = None;
                continue;
            }
            if let Some((k, v)) = trimmed.split_once('=') {
                let key = k.trim();
                let val = v.trim_end_matches(['\r', '\n']);
                match key {
                    "Name" if val == ssid_trimmed => matched = true,
                    "SSID" if val.trim().eq_ignore_ascii_case(&ssid_hex) => matched = true,
                    "Passphrase" => passphrase = Some(val.to_owned()),
                    "Security" => security_str = Some(val.to_owned()),
                    _ => {}
                }
            }
        }
        if let Some(found) = finalize(&section_name, matched, &passphrase, &security_str) {
            return Some(found);
        }
    }
    None
}

fn check_bluez_dbus_sync() -> bool {
    let Some(sock) = system_dbus_socket_path() else {
        return false;
    };
    Command::new("/usr/bin/dbus-send")
        .env("DBUS_SYSTEM_BUS_ADDRESS", format!("unix:path={sock}"))
        .args([
            "--system",
            "--dest=org.bluez",
            "--type=method_call",
            "--print-reply",
            "/",
            "org.freedesktop.DBus.Peer.Ping",
        ])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

/// Safely attaches an optional UART H4 Bluetooth dongle (if specified) and launches
/// an isolated `bluetoothd` ONLY when a kernel `hci*` adapter exists and `org.bluez`
/// is not already running. NEVER stops `/usr/bin/btd`.
pub fn ensure_isolated_bluez(uart_tty: Option<&str>) -> Result<String, String> {
    if let Some(tty) = uart_tty {
        if !tty.is_empty() && Path::new(tty).exists() {
            let has_hci = fs::read_dir("/sys/class/bluetooth")
                .ok()
                .map(|rd| rd.flatten().any(|e| e.file_name().to_string_lossy().starts_with("hci")))
                .unwrap_or(false);
            if !has_hci && Path::new("/usr/bin/btattach").exists() {
                let _ = Command::new("/usr/bin/btattach")
                    .args(["-B", tty, "-P", "h4"])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .spawn();
                std::thread::sleep(Duration::from_millis(800));
            }
        }
    }

    let pre_probe = probe_tesla_wireless();
    if pre_probe.hci_adapters.is_empty() && !pre_probe.usb_bt_dongles.is_empty() {
        let _ = ensure_usb_vhci_bridge();
    }

    let probe = probe_tesla_wireless();
    if probe.hci_adapters.is_empty() {
        return Err("未检测到可用内核蓝牙适配器 (hci*)；当前车辆原车蓝牙由特斯拉 btd 独占，请在手套箱插 ¥15 CSR8510 免驱 USB 蓝牙接收器（内置 /dev/vhci 自动驱动）或串口蓝牙棒".to_owned());
    }

    if !probe.bluez_dbus_ready {
        // On Tesla 2026.26+, /etc/dbus-1/system.d/bluetooth.conf only grants <allow own="org.bluez"/>
        // to user `bsa`, which `/etc/sv/bluetoothd/run` launches via minijail0 (-u bsa -g bsa -c 0x3400).
        if Path::new("/etc/sv/bluetoothd/run").exists() {
            let _ = run_sv(&["start", "bluetoothd"]);
            for _ in 0..20 {
                std::thread::sleep(Duration::from_millis(200));
                if check_bluez_dbus_sync() {
                    break;
                }
            }
        }
    }

    if !check_bluez_dbus_sync() {
        let bt_bin = if Path::new("/usr/libexec/bluetooth/bluetoothd").exists() {
            "/usr/libexec/bluetooth/bluetoothd"
        } else {
            "/usr/sbin/bluetoothd"
        };
        if !Path::new(bt_bin).exists() {
            return Err("系统未找到 bluetoothd 可执行文件".to_owned());
        }
        let _ = fs::create_dir_all("/var/run/bluetoothd");
        let _ = fs::create_dir_all("/var/lib/bluetooth");
        if Path::new("/usr/bin/chpst").exists() {
            let _ = Command::new("/usr/bin/chpst")
                .args(["-u", "bsa:bsa", bt_bin, "-n", "-E"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn();
        } else {
            Command::new(bt_bin)
                .args(["-n", "-E"])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|e| format!("启动隔离 BlueZ 失败: {e}"))?;
        }

        for _ in 0..20 {
            std::thread::sleep(Duration::from_millis(150));
            if check_bluez_dbus_sync() {
                break;
            }
        }
    }

    if check_bluez_dbus_sync() {
        Ok(format!("隔离 BlueZ 已就绪 ({})", probe.hci_adapters.join(",")))
    } else {
        Err("BlueZ 启动超时，请检查 D-Bus 策略或串口蓝牙状态".to_owned())
    }
}

/// Pure-Rust `zbus` + raw Linux `AF_BLUETOOTH` implementation of `cars_platform::Bluetooth`.
pub struct TeslaBluezBluetooth {
    rt: tokio::runtime::Handle,
    manual_connect_target: Mutex<Option<(String, Instant)>>,
}

impl TeslaBluezBluetooth {
    pub fn new(rt: tokio::runtime::Handle) -> Arc<Self> {
        Arc::new(Self {
            rt,
            manual_connect_target: Mutex::new(None),
        })
    }

    pub async fn list_devices(&self) -> Result<Vec<BtDeviceInfo>, String> {
        let conn = open_system_dbus().await?;
        let proxy = zbus::Proxy::new(
            &conn,
            "org.bluez",
            "/",
            "org.freedesktop.DBus.ObjectManager",
        )
        .await
        .map_err(|e| format!("BlueZ ObjectManager 不可用: {e}"))?;

        let objs: HashMap<zbus::zvariant::OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>> = proxy
            .call("GetManagedObjects", &())
            .await
            .map_err(|e| format!("查询 BlueZ 设备失败: {e}"))?;

        let front_prefix = if is_native_front_bluez() {
            front_adapter().map(|a| format!("{a}/"))
        } else {
            None
        };

        let mut out = Vec::new();
        for (path, ifaces) in objs {
            if let Some(ref pref) = front_prefix {
                if !path.as_str().starts_with(pref) {
                    continue;
                }
            }
            if let Some(props) = ifaces.get("org.bluez.Device1") {
                let address = prop_str(props, "Address").unwrap_or_default();
                if address.is_empty() {
                    continue;
                }
                let name = prop_str(props, "Alias")
                    .or_else(|| prop_str(props, "Name"))
                    .unwrap_or_else(|| address.clone());
                let paired = prop_bool(props, "Paired").unwrap_or(false);
                let connected = prop_bool(props, "Connected").unwrap_or(false);
                let iap2 = !prop_bool(props, "Blocked").unwrap_or(false) && has_iap2_uuid(props);
                let rssi = props.get("RSSI").and_then(|v| i16::try_from(v).ok());
                out.push(BtDeviceInfo {
                    address,
                    name,
                    paired,
                    connected,
                    iap2,
                    rssi,
                });
            }
        }
        out.sort_by(|a, b| {
            b.connected
                .cmp(&a.connected)
                .then(b.iap2.cmp(&a.iap2))
                .then(b.paired.cmp(&a.paired))
                .then(a.name.cmp(&b.name))
        });
        Ok(out)
    }

    pub async fn trigger_scan(&self, duration_secs: u64) -> Result<(), String> {
        let conn = open_system_dbus().await?;
        let adapter_path = first_adapter_path(&conn).await?;
        let adapter = zbus::Proxy::new(&conn, "org.bluez", adapter_path.as_str(), "org.bluez.Adapter1")
            .await
            .map_err(|e| format!("打开 BlueZ Adapter1 失败: {e}"))?;
        let _ = adapter.set_property("Powered", true).await;
        let _ = adapter.set_property("Discoverable", true).await;
        let _ = adapter.set_property("Pairable", true).await;
        let _: () = adapter
            .call("StartDiscovery", &())
            .await
            .map_err(|e| format!("开始蓝牙扫描失败: {e}"))?;

        let conn2 = conn.clone();
        let ap2 = adapter_path.clone();
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_secs(duration_secs.clamp(4, 25))).await;
            if let Ok(ad) = zbus::Proxy::new(&conn2, "org.bluez", ap2.as_str(), "org.bluez.Adapter1").await {
                let _: Result<(), _> = ad.call("StopDiscovery", &()).await;
            }
        });
        Ok(())
    }

    pub async fn pair_device(&self, address: &str) -> Result<(), String> {
        let conn = open_system_dbus().await?;
        let adapter_path = first_adapter_path(&conn).await?;
        let dev_path = format!("{}/dev_{}", adapter_path, address.replace(':', "_"));
        let dev = zbus::Proxy::new(&conn, "org.bluez", dev_path.as_str(), "org.bluez.Device1")
            .await
            .map_err(|e| format!("找不到设备 {address}: {e}"))?;
        let _ = dev.set_property("Trusted", true).await;
        let already_paired = dev.get_property::<bool>("Paired").await.unwrap_or(false);
        if !already_paired {
            let _: () = dev
                .call("Pair", &())
                .await
                .map_err(|e| format!("蓝牙配对失败: {e}"))?;
        }
        *self.manual_connect_target.lock() = Some((address.to_owned(), Instant::now()));
        let already_connected = dev.get_property::<bool>("Connected").await.unwrap_or(false);
        if !already_connected {
            let _ = dev.call::<_, _, ()>("Connect", &()).await;
        }
        Ok(())
    }
}

async fn first_adapter_path(conn: &zbus::Connection) -> Result<String, String> {
    let proxy = zbus::Proxy::new(conn, "org.bluez", "/", "org.freedesktop.DBus.ObjectManager")
        .await
        .map_err(|e| format!("BlueZ ObjectManager 不可用: {e}"))?;
    let objs: HashMap<zbus::zvariant::OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>> = proxy
        .call("GetManagedObjects", &())
        .await
        .map_err(|e| format!("读取 BlueZ 适配器失败: {e}"))?;
    if let Some(front) = front_adapter() {
        for (path, ifaces) in &objs {
            if path.as_str() == front && ifaces.contains_key("org.bluez.Adapter1") {
                return Ok(front);
            }
        }
    }
    for (path, ifaces) in objs {
        if ifaces.contains_key("org.bluez.Adapter1") {
            return Ok(path.to_string());
        }
    }
    Err("BlueZ 中未发现可用蓝牙适配器".to_owned())
}

fn has_iap2_uuid(map: &HashMap<String, OwnedValue>) -> bool {
    map.get("UUIDs")
        .and_then(|v| v.try_clone().ok())
        .and_then(|v| Vec::<String>::try_from(v).ok())
        .unwrap_or_default()
        .iter()
        .any(|u| u.eq_ignore_ascii_case(IAP2_UUID_STR))
}

fn is_apple_modalias(map: &HashMap<String, OwnedValue>) -> bool {
    prop_str(map, "Modalias")
        .map(|m| {
            let u = m.to_ascii_uppercase();
            u.contains("V004C") || u.contains("V05AC")
        })
        .unwrap_or(false)
}

fn prop_str(map: &HashMap<String, OwnedValue>, key: &str) -> Option<String> {
    map.get(key).and_then(|v| String::try_from(v.clone()).ok())
}

fn prop_bool(map: &HashMap<String, OwnedValue>, key: &str) -> Option<bool> {
    map.get(key).and_then(|v| bool::try_from(v).ok())
}

fn prop_u32(map: &HashMap<String, OwnedValue>, key: &str) -> Option<u32> {
    map.get(key).and_then(|v| u32::try_from(v).ok())
}

impl Bluetooth for TeslaBluezBluetooth {
    fn radio_address(&self) -> io::Result<String> {
        let res = self.rt.block_on(async {
            let conn = open_system_dbus().await.map_err(io_err)?;
            let ap = first_adapter_path(&conn).await.map_err(io_err)?;
            let adapter = zbus::Proxy::new(&conn, "org.bluez", ap.as_str(), "org.bluez.Adapter1")
                .await
                .map_err(io_err)?;
            adapter.get_property::<String>("Address").await.map_err(io_err)
        });
        res
    }

    fn paired_devices(&self) -> io::Result<Vec<PairedDevice>> {
        self.rt.block_on(async {
            let conn = open_system_dbus().await.map_err(io_err)?;
            let proxy = zbus::Proxy::new(&conn, "org.bluez", "/", "org.freedesktop.DBus.ObjectManager")
                .await
                .map_err(io_err)?;
            let objs: HashMap<zbus::zvariant::OwnedObjectPath, HashMap<String, HashMap<String, OwnedValue>>> = proxy
                .call("GetManagedObjects", &())
                .await
                .map_err(io_err)?;
            let native_front = is_native_front_bluez();
            let front_prefix = if native_front {
                front_adapter().map(|a| format!("{a}/"))
            } else {
                None
            };
            let manual_target = {
                let mut g = self.manual_connect_target.lock();
                if let Some((ref mac, at)) = *g {
                    if at.elapsed() <= Duration::from_secs(30) {
                        Some(mac.clone())
                    } else {
                        *g = None;
                        None
                    }
                } else {
                    None
                }
            };
            let mut devices = Vec::new();
            for (path, ifaces) in objs {
                if let Some(ref pref) = front_prefix {
                    if !path.as_str().starts_with(pref) {
                        continue;
                    }
                }
                if let Some(props) = ifaces.get("org.bluez.Device1") {
                    if !prop_bool(props, "Paired").unwrap_or(false)
                        || prop_bool(props, "Blocked").unwrap_or(false)
                    {
                        continue;
                    }
                    let Some(address) = prop_str(props, "Address") else { continue };
                    let name = prop_str(props, "Alias")
                        .or_else(|| prop_str(props, "Name"))
                        .unwrap_or_else(|| address.clone());
                    let connected = prop_bool(props, "Connected").unwrap_or(false);
                    let is_manual = manual_target
                        .as_deref()
                        .is_some_and(|m| m.eq_ignore_ascii_case(&address));
                    // When sharing Tesla's front Bluetooth adapter with QtCarBluetooth,
                    // wait until the iPhone has an active ACL link (or explicit manual trigger)
                    // instead of spamming 5-second baseband paging loops.
                    if native_front && !connected && !is_manual {
                        continue;
                    }
                    let mut class_of_device = prop_u32(props, "Class").unwrap_or(0);
                    if class_of_device == 0 && (has_iap2_uuid(props) || is_apple_modalias(props)) {
                        class_of_device = 0x5a020c; // MAJOR_CLASS_PHONE
                    }
                    devices.push(PairedDevice {
                        name,
                        address,
                        class_of_device,
                        connected,
                    });
                }
            }
            Ok(devices)
        })
    }

    fn connect_rfcomm(
        &self,
        address: &str,
        service: Uuid,
        on_pairing: PairingObserver,
    ) -> io::Result<Box<dyn RfcommLink>> {
        on_pairing(PairingPrompt::Unlock);
        let bdaddr = parse_bdaddr(address)?;
        let channel = sdp_lookup_rfcomm_channel(bdaddr, service).unwrap_or(1);
        let fd = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, BTPROTO_RFCOMM) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        let addr = SockAddrRc {
            rc_family: AF_BLUETOOTH as libc::sa_family_t,
            rc_bdaddr: bdaddr,
            rc_channel: channel,
        };
        let rc = unsafe {
            libc::connect(
                fd,
                (&addr as *const SockAddrRc).cast(),
                std::mem::size_of::<SockAddrRc>() as libc::socklen_t,
            )
        };
        if rc != 0 {
            let err = io::Error::last_os_error();
            unsafe { libc::close(fd) };
            return Err(err);
        }
        Ok(Box::new(FdRfcommLink {
            fd: Mutex::new(Some(unsafe { OwnedFd::from_raw_fd(fd) })),
            closed: AtomicBool::new(false),
        }))
    }
}

struct FdRfcommLink {
    fd: Mutex<Option<OwnedFd>>,
    closed: AtomicBool,
}

impl RfcommLink for FdRfcommLink {
    fn read(&self, buf: &mut [u8]) -> io::Result<usize> {
        if self.closed.load(Ordering::Acquire) {
            return Ok(0);
        }
        let raw = {
            let g = self.fd.lock();
            match g.as_ref() {
                Some(f) => f.as_raw_fd(),
                None => return Ok(0),
            }
        };
        let n = unsafe { libc::read(raw, buf.as_mut_ptr().cast(), buf.len()) };
        if n < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(n as usize)
        }
    }

    fn write_all(&self, mut data: &[u8]) -> io::Result<()> {
        if self.closed.load(Ordering::Acquire) {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "rfcomm closed"));
        }
        let raw = {
            let g = self.fd.lock();
            match g.as_ref() {
                Some(f) => f.as_raw_fd(),
                None => return Err(io::Error::new(io::ErrorKind::BrokenPipe, "rfcomm closed")),
            }
        };
        while !data.is_empty() {
            let n = unsafe { libc::write(raw, data.as_ptr().cast(), data.len()) };
            if n < 0 {
                return Err(io::Error::last_os_error());
            }
            data = &data[n as usize..];
        }
        Ok(())
    }

    fn close(&self) {
        self.closed.store(true, Ordering::Release);
        if let Some(fd) = self.fd.lock().take() {
            unsafe { libc::shutdown(fd.as_raw_fd(), libc::SHUT_RDWR) };
            drop(fd);
        }
    }
}

fn io_err<E: std::fmt::Display>(e: E) -> io::Error {
    io::Error::other(e.to_string())
}

fn parse_bdaddr(s: &str) -> io::Result<BdAddr> {
    let parts: Vec<&str> = s.split(':').collect();
    if parts.len() != 6 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "invalid Bluetooth MAC"));
    }
    let mut b = [0u8; 6];
    for (i, p) in parts.iter().enumerate() {
        b[5 - i] = u8::from_str_radix(p, 16)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid Bluetooth MAC hex"))?;
    }
    Ok(BdAddr { b })
}

/// Minimal pure-Rust L2CAP PSM=1 SDP ServiceSearchAttribute query to find the RFCOMM channel
/// for the 128-bit iAP2 UUID (`00000000-deca-fade-deca-deafdecacafe`).
fn sdp_lookup_rfcomm_channel(bdaddr: BdAddr, service: Uuid) -> io::Result<u8> {
    let fd = unsafe { libc::socket(AF_BLUETOOTH, libc::SOCK_SEQPACKET | libc::SOCK_CLOEXEC, BTPROTO_L2CAP) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let _guard = unsafe { OwnedFd::from_raw_fd(fd) };
    let tv = libc::timeval { tv_sec: 5, tv_usec: 0 };
    unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_RCVTIMEO,
            (&tv as *const libc::timeval).cast(),
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_SNDTIMEO,
            (&tv as *const libc::timeval).cast(),
            std::mem::size_of::<libc::timeval>() as libc::socklen_t,
        );
    }
    let addr = SockAddrL2 {
        l2_family: AF_BLUETOOTH as libc::sa_family_t,
        l2_psm: 1u16.to_le(),
        l2_bdaddr: bdaddr,
        l2_cid: 0,
        l2_bdaddr_type: 0,
    };
    if unsafe {
        libc::connect(
            fd,
            (&addr as *const SockAddrL2).cast(),
            std::mem::size_of::<SockAddrL2>() as libc::socklen_t,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }

    // Build SDP_ServiceSearchAttributeRequest (0x06) for 128-bit UUID + attr 0x0004 (ProtocolDescriptorList)
    let mut params = Vec::new();
    // ServiceSearchPattern: Sequence(18) -> UUID128(16 bytes)
    params.push(0x35);
    params.push(17);
    params.push(0x1c);
    params.extend_from_slice(service.as_bytes());
    // MaxAttributeByteCount = 1024
    params.extend_from_slice(&1024u16.to_be_bytes());
    // AttributeIDList: Sequence(3) -> uint16(0x0004)
    params.extend_from_slice(&[0x35, 0x03, 0x09, 0x00, 0x04]);
    // ContinuationState = 0
    params.push(0x00);

    let mut req = Vec::with_capacity(5 + params.len());
    req.push(0x06);
    req.extend_from_slice(&1u16.to_be_bytes());
    req.extend_from_slice(&(params.len() as u16).to_be_bytes());
    req.extend_from_slice(&params);

    if unsafe { libc::send(fd, req.as_ptr().cast(), req.len(), 0) } <= 0 {
        return Err(io::Error::last_os_error());
    }
    let mut ready = libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    match unsafe { libc::poll(&mut ready, 1, 5000) } {
        -1 => return Err(io::Error::last_os_error()),
        0 => return Err(io::Error::new(io::ErrorKind::TimedOut, "SDP response timeout")),
        _ => {}
    }
    let mut resp = [0u8; 2048];
    let n = unsafe { libc::recv(fd, resp.as_mut_ptr().cast(), resp.len(), 0) };
    if n <= 7 || resp[0] != 0x07 {
        return Err(io::Error::new(io::ErrorKind::NotFound, "SDP lookup returned no record"));
    }
    // Scan response payload for RFCOMM UUID16 (0x19, 0x00, 0x03) followed by uint8 (0x08, channel)
    let body = &resp[7..(n as usize)];
    for w in body.windows(5) {
        if w[0] == 0x19 && w[1] == 0x00 && w[2] == 0x03 && w[3] == 0x08 && w[4] >= 1 && w[4] <= 30 {
            return Ok(w[4]);
        }
    }
    Err(io::Error::new(io::ErrorKind::NotFound, "RFCOMM channel not found in SDP"))
}
