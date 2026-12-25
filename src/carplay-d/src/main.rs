//! PlaidBox Native CarPlay Daemon (`carplay-d` v1.0.0)
//!
//! Pure-Rust, zero-dongle, offline-MFi wired USB (`nusb` + `smoltcp` NCM) & wireless
//! (`zbus` BlueZ + `wlan0` mDNS AirPlay + LAN upstream relay) CarPlay engine for Tesla INFOZ.
//! Exposes a zero-hop multi-netns HTTP/WebSocket API on `127.0.0.1:49530` across host + all 4
//! Tesla Chromium network namespaces.

mod bt_tesla;
mod car_ap;
mod mdns_tesla;
mod media_ws;
mod mfi_store;
mod netns;
mod selftest;
mod upstream_relay;

use std::collections::{HashMap, VecDeque};
use std::fs;
use std::net::{IpAddr, SocketAddr};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use axum::Router;
use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Query, Request, State};
use axum::http::{Method, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Json};
use axum::routing::{get, post};
use base64::Engine as _;
use cars_airplay::{
    AirPlayConfig, AirPlayIdentity, AirPlayMediaHandler, AirPlaySession, AirPlaySessionListener, CarPlayMediaEngine,
    MediaSink, PairingStore,
};
use cars_core::net::{OsNetStack, ScopedAddress};
use cars_core::{Closeable, DuplexStream};
use cars_crypto::{OsRandom, RandomSource};
use cars_iap2::{CsmSession, Iap2WirelessControlResult, Iap2WirelessSecurity, WirelessControlArgs};
use cars_mfi::MfiAuthenticator;
use cars_platform::PairingObserver;
use cars_session::carplay::config::CarPlayConfig;
use cars_session::carplay::link::{CarPlayLinks, reporting_feedback};
use cars_session::data::feed::NoPhoneDataTap;
use cars_session::discovery::bonjour::DesktopBonjour;
use cars_session::listener::AirPlayListener;
use cars_session::phone::{
    Dock, Insets, KnobInput, LinkStatus, MediaKey, PhoneConnection, PhoneLink, ScreenSpec, TouchMode, TouchPoint,
};
use cars_session::wired::bootstrap::{HostIds, WiredBootstrap};
use cars_session::wired::parts::DirectUsbParts;
use cars_session::wireless::bootstrap::{RETRY_DELAY_MILLIS as WIRELESS_RETRY_MS, WirelessBootstrap, WirelessCarPlay};
use cars_session::wireless::parts::{DesktopParts, LastIphone, WirelessParts};
use cars_session::{
    SessionConfig, SessionError, WifiConfig, WirelessHotspotBackend, WirelessHotspotInfo, WirelessHotspotManager,
};
use cars_usb::direct::DirectPairRecords;
use cars_usb::{
    LockdownPairRecord, PairRecordSource, UsbConfigurationDesc, UsbDeviceHandle, UsbDeviceInfo, UsbError, UsbHost,
    UsbInterfaceHandle,
};
use futures_util::{SinkExt, StreamExt};
use parking_lot::{Mutex, RwLock};
use serde::{Deserialize, Serialize};
use tokio::sync::mpsc;

use crate::bt_tesla::{
    TeslaBluezBluetooth, TeslaWirelessProbe, ensure_isolated_bluez, is_native_bt_switching,
    probe_tesla_wireless, set_native_bluez_mode,
};
use crate::car_ap::{CAR_AP_IFACE, CAR_AP_IPV4, CarSoftApManager, CarSoftApStatus, is_softap_supported};
use crate::mdns_tesla::TeslaSharedMdns;
use crate::media_ws::{VideoStatsSnapshot, WebCodecsMediaSink};
use crate::mfi_store::{MfiStatus, MfiStore, QrPortalStatus, UploadMfiPayload};
use crate::netns::{NetnsStatus, spawn_multi_netns_acceptor};
use crate::selftest::{LiveSelfTest, run_cli_selftest};
use crate::upstream_relay::{UpstreamRelay, UpstreamRelayStatus};

const VERSION: &str = env!("CARGO_PKG_VERSION");
const CARPLAY_PORT: u16 = 49530;
const DATA_DIR: &str = "/opt/games/var/Plugin.carplay.native";
const SVC_RUN_DIR: &str = "/run/appstore/services/carplay.native";
const STATUSBAR_DIR: &str = "/run/appstore/statusbar";
const STATUSBAR_FILE: &str = "/run/appstore/statusbar/carplay.native.json";
const HEARTBEAT_FILE: &str = "/run/appstore/services/carplay.native/heartbeat.json";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub struct CarPlayPrefs {
    /// "auto" | "wired" | "wireless" | "lan_relay"
    #[serde(default = "def_mode")]
    pub mode: String,
    #[serde(default = "def_width")]
    pub width: u32,
    #[serde(default = "def_height")]
    pub height: u32,
    #[serde(default = "def_fps")]
    pub fps: u32,
    /// 175 (4x3 big icons) | 240 (5x4 standard) | 320 (6x4 high density)
    #[serde(default = "def_width_mm")]
    pub width_mm: u32,
    #[serde(default)]
    pub hevc: bool,
    /// false (default v1.0.4+) = stream CarPlay PCM/AAC/Opus audio via WebAudio to Tesla speakers (left wheel controls volume)
    /// true = omit CarPlay audio output so audio stays on Tesla OEM Bluetooth (paired with appAudioBehavior=1)
    #[serde(default)]
    pub tesla_bt_audio_bypass: bool,
    #[serde(default)]
    pub audio_migrated_v104: bool,
    #[serde(default)]
    pub res_migrated_v106: bool,
    /// "contain" (1:1 aspect ratio, zero black bars at 16:10) | "fill" (stretch to fill viewport)
    #[serde(default = "def_canvas_fit")]
    pub canvas_fit: String,
    #[serde(default = "def_true")]
    pub statusbar_visible: bool,
    #[serde(default)]
    pub wifi_ssid: String,
    #[serde(default)]
    pub wifi_passphrase: String,
    #[serde(default)]
    pub iphone_bt_mac: String,
    #[serde(default)]
    pub uart_bt_tty: String,
    #[serde(default)]
    pub upstream_ws_url: String,
    /// When true, switches Tesla's front Bluetooth (`qca`/`qca-tcu`) to built-in BlueZ (`bluez-qca`/`bluez-tcu`)
    /// via a RAM-only bind mount over `/usr/bin/bt-type` for zero-dongle wireless CarPlay.
    #[serde(default)]
    pub native_bluez_mode: bool,
    /// When true (default on QCA6595 hardware), car creates a dedicated 5GHz virtual SoftAP (`ve-cp0`,
    /// `192.168.49.1/24`) with a routerless DHCPv4 server so iPhone joins automatically via Bluetooth
    /// iAP2 without turning on Personal Hotspot and keeps its own 5G cellular data for internet.
    #[serde(default = "def_true")]
    pub car_softap_enabled: bool,
    #[serde(default)]
    pub car_softap_ssid: String,
    #[serde(default)]
    pub car_softap_passphrase: String,
}

fn def_mode() -> String { "auto".to_owned() }
fn def_width() -> u32 { 1920 }
fn def_height() -> u32 { 1200 }
fn def_fps() -> u32 { 60 }
fn def_width_mm() -> u32 { 240 }
fn def_canvas_fit() -> String { "contain".to_owned() }
fn def_true() -> bool { true }

impl Default for CarPlayPrefs {
    fn default() -> Self {
        Self {
            mode: def_mode(),
            width: def_width(),
            height: def_height(),
            fps: def_fps(),
            width_mm: def_width_mm(),
            hevc: false,
            tesla_bt_audio_bypass: false,
            audio_migrated_v104: true,
            res_migrated_v106: true,
            canvas_fit: def_canvas_fit(),
            statusbar_visible: true,
            wifi_ssid: String::new(),
            wifi_passphrase: String::new(),
            iphone_bt_mac: String::new(),
            uart_bt_tty: String::new(),
            upstream_ws_url: String::new(),
            native_bluez_mode: false,
            car_softap_enabled: true,
            car_softap_ssid: String::new(),
            car_softap_passphrase: String::new(),
        }
    }
}

fn generate_default_softap_ssid() -> String {
    let mut b = [0u8; 2];
    OsRandom.fill(&mut b);
    format!("Tesla-CarPlay-{:02X}{:02X}", b[0], b[1])
}

fn generate_default_softap_passphrase() -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789";
    let mut raw = [0u8; 10];
    OsRandom.fill(&mut raw);
    raw.iter()
        .map(|&v| ALPHABET[(v as usize) % ALPHABET.len()] as char)
        .collect()
}

impl CarPlayPrefs {
    fn sanitize(&mut self) -> bool {
        let mut dirty = false;
        let sw = self.width.clamp(800, 2560) & !1;
        let sh = self.height.clamp(480, 1600) & !1;
        if sw != self.width || sh != self.height {
            self.width = sw;
            self.height = sh;
            dirty = true;
        }
        if self.mode != "auto"
            && self.mode != "wired"
            && self.mode != "wireless"
            && self.mode != "lan_relay"
        {
            self.mode = "auto".to_owned();
            dirty = true;
        }
        if self.canvas_fit != "contain" && self.canvas_fit != "fill" {
            self.canvas_fit = "contain".to_owned();
            dirty = true;
        }
        if self.car_softap_ssid.trim().is_empty() {
            self.car_softap_ssid = generate_default_softap_ssid();
            dirty = true;
        }
        if self.car_softap_passphrase.len() < 8 {
            self.car_softap_passphrase = generate_default_softap_passphrase();
            dirty = true;
        }
        dirty
    }

    fn load(path: &Path) -> Self {
        let mut p: Self = fs::read_to_string(path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        let mut dirty = false;
        if !p.audio_migrated_v104 {
            p.tesla_bt_audio_bypass = false;
            p.audio_migrated_v104 = true;
            dirty = true;
        }
        if !p.res_migrated_v106 {
            if (p.width == 1920 && p.height == 1080) || p.width < 800 || p.height < 480 {
                p.width = 1920;
                p.height = 1200;
            }
            p.res_migrated_v106 = true;
            dirty = true;
        }
        if p.sanitize() {
            dirty = true;
        }
        if dirty {
            p.save(path);
        }
        p
    }

    fn save(&self, path: &Path) {
        if let Some(p) = path.parent() {
            let _ = fs::create_dir_all(p);
        }
        if let Ok(s) = serde_json::to_string_pretty(self) {
            let _ = fs::write(path, s);
        }
    }
}

#[derive(Clone, Debug, Serialize)]
struct UsbBusDevice {
    bus_dev: String,
    vid_pid: String,
    product: String,
    speed: String,
    authorized: bool,
    is_apple: bool,
    is_internal: bool,
    is_hub: bool,
    is_storage: bool,
}

// ---------------- Resilient Tesla USB Host (Handles Plug Bounce, 0x52 Disconnect-on-Accept & Sysfs Settle) ----------------

fn authorize_and_read_apple_sysfs() -> HashMap<String, String> {
    let mut serials = HashMap::new();
    let Ok(rd) = fs::read_dir("/sys/bus/usb/devices") else {
        return serials;
    };
    for entry in rd.flatten() {
        let fname = entry.file_name().to_string_lossy().to_string();
        if !fname.as_bytes().first().is_some_and(|b| b.is_ascii_digit()) || fname.contains(':') {
            continue;
        }
        let p = entry.path();
        if !read_sys_attr(&p, "idVendor").eq_ignore_ascii_case("05ac") {
            continue;
        }
        if read_sys_attr(&p, "authorized") == "0" {
            let _ = fs::write(p.join("authorized"), "1");
        }
        if read_sys_attr(&p, "power/control") == "auto" {
            let _ = fs::write(p.join("power/control"), "on");
        }
        let ser = read_sys_attr(&p, "serial");
        if !ser.is_empty() {
            let bus = read_sys_attr(&p, "busnum").parse::<u32>().ok();
            let dev = read_sys_attr(&p, "devnum").parse::<u32>().ok();
            if let (Some(b), Some(d)) = (bus, dev) {
                serials.insert(format!("{b:03}:{d:03}"), ser.clone());
                serials.insert(format!("{b}:{d:03}"), ser);
            }
        }
    }
    serials
}

struct ResilientTeslaUsbHost {
    inner: Arc<dyn UsbHost>,
    first_seen: Mutex<HashMap<String, Instant>>,
    on_log: Arc<dyn Fn(String) + Send + Sync>,
}

impl ResilientTeslaUsbHost {
    fn open_host(on_log: Arc<dyn Fn(String) + Send + Sync>) -> Result<Arc<dyn UsbHost>, UsbError> {
        let inner = cars_platform::usb_host()?;
        Ok(Arc::new(Self {
            inner,
            first_seen: Mutex::new(HashMap::new()),
            on_log,
        }))
    }
}

impl UsbHost for ResilientTeslaUsbHost {
    fn devices(&self) -> Result<Vec<UsbDeviceInfo>, UsbError> {
        let mut serial_map = authorize_and_read_apple_sysfs();
        let mut devs = self.inner.devices()?;

        // Stabilize newly inserted Apple devices (~320ms) so plug-in contact bounce & sysfs serial
        // attributes finish populating before IphoneUsbHost sends 0x52 or compares serials.
        let now = Instant::now();
        let apple_keys: Vec<String> = devs
            .iter()
            .filter(|d| d.vendor_id == 0x05ac)
            .map(|d| d.key.clone())
            .collect();
        let need_settle = {
            let mut seen = self.first_seen.lock();
            seen.retain(|k, _| apple_keys.contains(k));
            let mut wait_needed = false;
            for d in &devs {
                if d.vendor_id != 0x05ac {
                    continue;
                }
                let first = *seen.entry(d.key.clone()).or_insert(now);
                if first.elapsed() < Duration::from_millis(320) || d.serial.is_none() {
                    wait_needed = true;
                }
            }
            wait_needed
        };

        if need_settle {
            let deadline = Instant::now() + Duration::from_millis(320);
            while Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(80));
                serial_map = authorize_and_read_apple_sysfs();
                if let Ok(next) = self.inner.devices() {
                    devs = next;
                }
                let all_have_serial = devs
                    .iter()
                    .filter(|d| d.vendor_id == 0x05ac)
                    .all(|d| d.serial.is_some() || serial_map.contains_key(&d.key));
                let all_old_enough = {
                    let seen = self.first_seen.lock();
                    devs.iter()
                        .filter(|d| d.vendor_id == 0x05ac)
                        .all(|d| seen.get(&d.key).is_some_and(|t| t.elapsed() >= Duration::from_millis(280)))
                };
                if all_have_serial && all_old_enough {
                    break;
                }
            }
        }

        for d in &mut devs {
            if d.vendor_id == 0x05ac && d.serial.is_none()
                && let Some(ser) = serial_map.get(&d.key)
            {
                d.serial = Some(ser.clone());
            }
        }
        Ok(devs)
    }

    fn open(&self, device: &UsbDeviceInfo) -> Result<Arc<dyn UsbDeviceHandle>, UsbError> {
        let _ = authorize_and_read_apple_sysfs();
        let raw_handle = match self.inner.open(device) {
            Ok(h) => h,
            Err(UsbError::DeviceUnavailable(orig)) if device.vendor_id == 0x05ac => {
                let deadline = Instant::now() + Duration::from_millis(2_500);
                let mut found_h = None;
                while Instant::now() < deadline {
                    std::thread::sleep(Duration::from_millis(120));
                    let _ = authorize_and_read_apple_sysfs();
                    let Ok(devs) = self.inner.devices() else { continue };
                    let apple_devs: Vec<UsbDeviceInfo> = devs
                        .into_iter()
                        .filter(|d| d.vendor_id == 0x05ac)
                        .collect();
                    let candidate = apple_devs
                        .iter()
                        .find(|cand| device.serial.is_some() && cand.serial == device.serial)
                        .or_else(|| {
                            if device.serial.is_none() || apple_devs.len() == 1 {
                                apple_devs.first()
                            } else {
                                None
                            }
                        });
                    if let Some(cand) = candidate
                        && let Ok(h) = self.inner.open(cand)
                    {
                        found_h = Some(h);
                        break;
                    }
                }
                match found_h {
                    Some(h) => h,
                    None => return Err(UsbError::DeviceUnavailable(orig)),
                }
            }
            Err(e) => return Err(e),
        };
        Ok(Arc::new(ResilientTeslaUsbDevice {
            inner: raw_handle,
            host: self.inner.clone(),
            on_log: self.on_log.clone(),
        }))
    }
}

struct ResilientTeslaUsbDevice {
    inner: Arc<dyn UsbDeviceHandle>,
    host: Arc<dyn UsbHost>,
    on_log: Arc<dyn Fn(String) + Send + Sync>,
}

impl ResilientTeslaUsbDevice {
    fn key_still_attached(&self, key: &str) -> bool {
        self.host
            .devices()
            .map(|devs| devs.iter().any(|d| d.key == key && d.vendor_id == 0x05ac))
            .unwrap_or(false)
    }
}

impl UsbDeviceHandle for ResilientTeslaUsbDevice {
    fn info(&self) -> UsbDeviceInfo {
        self.inner.info()
    }

    fn configurations(&self) -> Result<Vec<UsbConfigurationDesc>, UsbError> {
        self.inner.configurations()
    }

    fn active_configuration(&self) -> Result<u8, UsbError> {
        self.inner.active_configuration()
    }

    fn set_configuration(&self, value: u8) -> Result<(), UsbError> {
        let mut last_err = None;
        for attempt in 0..3 {
            match self.inner.set_configuration(value) {
                Ok(()) => return Ok(()),
                Err(e) => {
                    last_err = Some(e);
                    if attempt < 2 {
                        std::thread::sleep(Duration::from_millis(120));
                    }
                }
            }
        }
        Err(last_err.unwrap_or_else(|| UsbError::Protocol("set_configuration failed".into())))
    }

    fn control_in(
        &self,
        request_type: u8,
        request: u8,
        value: u16,
        index: u16,
        length: usize,
        timeout_millis: u64,
    ) -> Result<Vec<u8>, UsbError> {
        // Apple CarPlay USB role-switch request (0xc0, 0x52, wValue=0, wIndex=4)
        if request_type == 0xc0 && request == 0x52 && index == 0x0004 {
            let key = self.inner.info().key;
            let req_to = timeout_millis.max(1_500);
            match self.inner.control_in(request_type, request, value, index, length, req_to) {
                Ok(bytes) => {
                    if bytes.is_empty() {
                        return Ok(vec![0u8]);
                    }
                    return Ok(bytes);
                }
                Err(first_err) => {
                    // On AMD Ryzen xHCI, iPhone often drops D+/D- immediately upon accepting 0x52
                    // to re-enumerate into CarPlay NCM mode, causing usbfs to return -ENODEV/-EPROTO.
                    std::thread::sleep(Duration::from_millis(200));
                    if !self.key_still_attached(&key) {
                        (self.on_log)(
                            "[有线 USB] 检测到 iPhone 已接受 CarPlay 模式切换并断开重枚举，正在等待 NCM 通道上线..."
                                .to_owned(),
                        );
                        return Ok(vec![0u8]);
                    }
                    // Device stayed attached: retry once to clear transient udev/gvfs EP0 contention
                    std::thread::sleep(Duration::from_millis(150));
                    match self.inner.control_in(request_type, request, value, index, length, req_to) {
                        Ok(bytes) => {
                            if bytes.is_empty() {
                                return Ok(vec![0u8]);
                            }
                            return Ok(bytes);
                        }
                        Err(_) => {
                            std::thread::sleep(Duration::from_millis(180));
                            if !self.key_still_attached(&key) {
                                (self.on_log)(
                                    "[有线 USB] iPhone 已进入 CarPlay USB 重枚举阶段，等待重新接入...".to_owned(),
                                );
                                return Ok(vec![0u8]);
                            }
                            if self.inner.control_in(0xc0, 0x45, 0, 0, 4, 800).is_ok() {
                                (self.on_log)(
                                    "[有线 USB] iPhone 处于锁屏或「USB 配件受限」状态拒绝切换 CarPlay：请先解锁手机屏幕，若仍无反应可点「重置手套箱 USB 供电」免拔插重连"
                                        .to_owned(),
                                );
                            }
                            return Err(first_err);
                        }
                    }
                }
            }
        }
        self.inner
            .control_in(request_type, request, value, index, length, timeout_millis)
    }

    fn control_out(
        &self,
        request_type: u8,
        request: u8,
        value: u16,
        index: u16,
        data: &[u8],
        timeout_millis: u64,
    ) -> Result<(), UsbError> {
        self.inner
            .control_out(request_type, request, value, index, data, timeout_millis)
    }

    fn claim_interface(&self, number: u8) -> Result<Arc<dyn UsbInterfaceHandle>, UsbError> {
        let mut last_err = None;
        for attempt in 0..3 {
            match self.inner.claim_interface(number) {
                Ok(h) => return Ok(h),
                Err(e) => {
                    last_err = Some(e);
                    if attempt < 2 {
                        std::thread::sleep(Duration::from_millis(120));
                    }
                }
            }
        }
        Err(last_err.unwrap_or_else(|| UsbError::DeviceUnavailable(format!("claim interface {number} failed"))))
    }

    fn close(&self) {
        self.inner.close();
    }
}

fn run_usb_power_bounded(arg: &str, max_wait: Duration) -> bool {
    let Ok(mut child) = std::process::Command::new("/usr/bin/usb-power").arg(arg).spawn() else {
        return false;
    };
    let deadline = Instant::now() + max_wait;
    loop {
        match child.try_wait() {
            Ok(Some(st)) => return st.success(),
            Ok(None) => {
                if Instant::now() >= deadline {
                    let _ = child.kill();
                    let _ = child.wait();
                    return false;
                }
                std::thread::sleep(Duration::from_millis(50));
            }
            Err(_) => return false,
        }
    }
}

#[derive(Clone, Debug, Serialize)]
struct StatusResponse {
    ok: bool,
    version: String,
    phase: String,
    phase_zh: String,
    connected_transport: String,
    selftest_running: bool,
    airplay_paired: bool,
    mfi: MfiStatus,
    qr_portal: QrPortalStatus,
    video: VideoStatsSnapshot,
    prefs: CarPlayPrefs,
    wireless_probe: TeslaWirelessProbe,
    car_ap: CarSoftApStatus,
    lan_relay: UpstreamRelayStatus,
    netns: NetnsStatus,
    usb_iphones: Vec<String>,
    usb_bus_devices: Vec<UsbBusDevice>,
    usb_power_disabled: bool,
    usb_diagnosis_zh: String,
    lockdown_paired: bool,
    lockdown_records: usize,
    logs: Vec<String>,
}

struct RunningSupervisors {
    wired: Option<Arc<WiredBootstrap>>,
    wireless: Option<Arc<WirelessBootstrap>>,
    lan_mdns_listener: Option<Arc<AirPlayListener>>,
    lan_bonjour: Option<Box<dyn Closeable>>,
}

impl RunningSupervisors {
    fn empty() -> Self {
        Self {
            wired: None,
            wireless: None,
            lan_mdns_listener: None,
            lan_bonjour: None,
        }
    }

    fn has_wireless_bt(&self) -> bool {
        self.wireless.is_some()
    }

    fn stop_wireless(&mut self) {
        if let Some(wl) = self.wireless.take() {
            wl.stop();
            wl.close();
        }
        if let Some(b) = self.lan_bonjour.take() {
            b.close();
        }
        if let Some(l) = self.lan_mdns_listener.take() {
            l.close();
        }
    }

    fn stop_all(&mut self) {
        if let Some(w) = self.wired.take() {
            w.stop();
            w.close();
        }
        self.stop_wireless();
    }
}

struct AppState {
    data_dir: PathBuf,
    prefs_path: PathBuf,
    prefs: RwLock<CarPlayPrefs>,
    mfi: Arc<MfiStore>,
    sink: Arc<WebCodecsMediaSink>,
    active_link: Arc<RwLock<Option<Arc<dyn PhoneLink>>>>,
    connected_transport: RwLock<String>,
    phase: RwLock<(String, String)>,
    logs: Arc<Mutex<VecDeque<String>>>,
    netns_status: Arc<RwLock<NetnsStatus>>,
    bt: Arc<TeslaBluezBluetooth>,
    car_ap: Arc<CarSoftApManager>,
    lan_relay: Arc<UpstreamRelay>,
    selftest: Arc<LiveSelfTest>,
    supervisors: Mutex<RunningSupervisors>,
    identity: AirPlayIdentity,
    pairings: Arc<PairingStore>,
    host_ids_path: PathBuf,
    host_ids: RwLock<HostIds>,
    last_iphone: LastIphone,
    last_wlan_ip: Mutex<Option<String>>,
    night_mode: AtomicBool,
    wireless_toggling: AtomicBool,
}

struct WirelessToggleGuard(Arc<AppState>);
impl Drop for WirelessToggleGuard {
    fn drop(&mut self) {
        self.0.wireless_toggling.store(false, Ordering::Release);
    }
}

impl AppState {
    fn log(&self, msg: impl Into<String>) {
        let s = msg.into();
        let ts = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs() % 86400)
            .unwrap_or(0);
        let hh = ts / 3600;
        let mm = (ts % 3600) / 60;
        let ss = ts % 60;
        let line = format!("[{hh:02}:{mm:02}:{ss:02}] {s}");
        tracing::info!("{line}");
        let mut q = self.logs.lock();
        if q.len() >= 80 {
            q.pop_front();
        }
        q.push_back(line);
    }

    fn set_phase(&self, code: &str, zh: &str) {
        *self.phase.write() = (code.to_owned(), zh.to_owned());
    }

    fn build_session_config(&self) -> SessionConfig {
        let p = self.prefs.read().clone();
        let w = (p.width.clamp(800, 2560) & !1) as i32;
        let h = (p.height.clamp(480, 1600) & !1) as i32;
        let mm_w = p.width_mm.clamp(120, 420) as i32;
        let mm_h = ((mm_w as f64) * (h as f64) / (w as f64)).round().max(80.0) as i32;
        let ap_st = self.car_ap.status();
        let wifi = if p.car_softap_enabled && ap_st.active && !p.car_softap_ssid.trim().is_empty() {
            Some(WifiConfig {
                ssid: p.car_softap_ssid.trim().to_owned(),
                passphrase: p.car_softap_passphrase.clone(),
                security: Iap2WirelessSecurity::WpaWpa2,
                interface: Some(CAR_AP_IFACE.to_owned()),
            })
        } else {
            let probe = probe_tesla_wireless();
            let ssid = if !p.wifi_ssid.trim().is_empty() {
                p.wifi_ssid.trim().to_owned()
            } else {
                probe.wlan_ssid.unwrap_or_default()
            };
            if !ssid.is_empty() {
                let (passphrase, security) = if !p.wifi_passphrase.is_empty() {
                    (p.wifi_passphrase.clone(), Iap2WirelessSecurity::WpaWpa2)
                } else if let Some((cm_pw, cm_sec)) = crate::bt_tesla::read_connman_wifi_credentials(&ssid) {
                    (cm_pw, cm_sec)
                } else {
                    (String::new(), Iap2WirelessSecurity::None)
                };
                Some(WifiConfig {
                    ssid,
                    passphrase,
                    security,
                    interface: probe.wlan_iface,
                })
            } else {
                None
            }
        };
        SessionConfig {
            device_name: "PlaidBox CarPlay".to_owned(),
            car_label: "Tesla".to_owned(),
            car_icons: Vec::new(),
            screen: ScreenSpec {
                width: w,
                height: h,
                fps: if p.fps >= 50 { 60 } else { 30 },
                physical_mm: (mm_w, mm_h),
                safe: Insets::default(),
                rounded_corners: false,
                dock: Dock::Auto,
                touch: TouchMode::Swipe,
                draw_outside_safe: true,
            },
            cluster: None,
            identity: self.identity.clone(),
            pairings: self.pairings.clone(),
            wifi,
            iphone_bluetooth_address: if p.iphone_bt_mac.trim().is_empty() {
                None
            } else {
                Some(p.iphone_bt_mac.trim().to_owned())
            },
            hevc: p.hevc,
            microphone: !p.tesla_bt_audio_bypass,
            buffered_music: !p.tesla_bt_audio_bypass,
            speech_without_8_and_16_khz: true,
            right_hand_drive: false,
            join_timeout_millis: 45_000,
        }
    }

    fn restart_supervisors(self: &Arc<Self>) {
        self.selftest.stop();
        self.lan_relay.stop();
        {
            let mut sup = self.supervisors.lock();
            sup.stop_all();
        }
        *self.active_link.write() = None;
        *self.connected_transport.write() = "none".to_owned();
        self.sink.clear_stream();
        set_wireless_firewall(false);

        let prefs = self.prefs.read().clone();
        if prefs.mode == "wired" || prefs.mode == "lan_relay" || !prefs.car_softap_enabled {
            self.car_ap.stop();
        }
        if prefs.mode == "lan_relay" {
            if prefs.upstream_ws_url.trim().is_empty() {
                self.set_phase("LAN_RELAY_WAIT_URL", "局域网桥接模式：请在设置中填入上游接收端 ws:// 地址");
                self.log("局域网桥接模式未配置上游 URL");
            } else {
                self.set_phase("LAN_RELAY_CONNECTING", "正在连接局域网无线 CarPlay 上游接收端...");
                self.log(format!("启动局域网桥接 -> {}", prefs.upstream_ws_url));
                self.lan_relay.start(prefs.upstream_ws_url.clone(), self.sink.clone());
            }
            return;
        }

        let Some(mfi_auth) = self.mfi.authenticator() else {
            self.set_phase("WAIT_MFI", "尚未导入离线 MFi 证书（identity.pk8 + certificate.p7b）");
            self.log("MFi 离线证书未就绪，引擎待机中（支持一键扫描 U 盘或手机扫码导入）");
            return;
        };

        let cfg = self.build_session_config();
        let mut sup = self.supervisors.lock();

        // Step 1: Pure-software DirectUsb Wired CarPlay (`auto` or `wired`)
        if prefs.mode == "auto" || prefs.mode == "wired" {
            let st_usb_log = Arc::downgrade(self);
            match ResilientTeslaUsbHost::open_host(Arc::new(move |msg| {
                if let Some(st) = st_usb_log.upgrade() {
                    st.log(msg);
                }
            })) {
                Ok(usb_host) => {
                    let lockdown_dir = self.data_dir.join("lockdown");
                    let _ = fs::create_dir_all(&lockdown_dir);
                    let pair_records: Arc<cars_usb::PairRecordsFor> = Arc::new(move |udid: Option<&str>| {
                        Ok(Arc::new(ResilientPairRecords::new(&lockdown_dir, udid)?) as Arc<dyn PairRecordSource>)
                    });
                    let parts = Arc::new(DirectUsbParts::new(usb_host, pair_records, Some(mfi_auth.clone())));
                    let listener = Arc::new(DaemonAirPlayListener {
                        state: Arc::downgrade(self),
                        transport: "wired_usb",
                    });
                    let sink_kf = self.sink.clone();
                    let wb = WiredBootstrap::new(
                        cfg.clone(),
                        self.sink.clone(),
                        listener,
                        Arc::new(NoPhoneDataTap),
                        1_000,
                        parts,
                        self.host_ids.read().clone(),
                        Arc::new(move |_| sink_kf.request_keyframe()),
                    );
                    let st_weak = Arc::downgrade(self);
                    wb.set_on_status(Arc::new(move |status| {
                        if let Some(st) = st_weak.upgrade() {
                            let (code, zh) = translate_link_status("有线", &status);
                            if *st.connected_transport.read() == "none" {
                                st.set_phase(code, &zh);
                            }
                            st.log(format!("[有线 USB] {zh}"));
                        }
                    }));
                    let st_weak2 = Arc::downgrade(self);
                    wb.set_on_link(Arc::new(move |lnk| {
                        if let Some(st) = st_weak2.upgrade() {
                            let active = lnk.is_some();
                            if let Some(l) = &lnk {
                                let _ = l.night_mode(st.night_mode.load(Ordering::Acquire));
                            }
                            *st.active_link.write() = lnk;
                            if active {
                                *st.connected_transport.write() = "wired_usb".to_owned();
                                let audio_zh = if st.prefs.read().tesla_bt_audio_bypass {
                                    "原车蓝牙音频直通"
                                } else {
                                    "车机原生音响直出"
                                };
                                st.set_phase("STREAMING", &format!("有线 USB CarPlay 60fps 投屏中（{audio_zh}）"));
                                st.log("[有线 USB] CarPlay 会话已上线");
                            } else if *st.connected_transport.read() == "wired_usb" {
                                *st.connected_transport.write() = "none".to_owned();
                                st.set_phase("WAIT_CABLE", "等待插入 iPhone 数据线至手套箱 USB 口...");
                            }
                        }
                    }));
                    wb.start();
                    sup.wired = Some(wb);
                    self.set_phase("WAIT_CABLE", "已就绪：请用数据线将 iPhone 插入手套箱 USB 口（零盒子直连）");
                    self.log("Step 1 有线 DirectUsb CarPlay 引擎已启动 (nusb + userspace USBMUX/NCM)");
                }
                Err(e) => {
                    self.log(format!("[有线 USB] 初始化 usbfs 失败: {e}"));
                }
            }
        }

        // Step 2: Pure-software Wireless CarPlay (`auto` or `wireless`)
        self.start_wireless_locked(&mut sup, &prefs, &mfi_auth);
    }

    /// Re-binds only the wireless AirPlay + mDNS / BlueZ supervisor (e.g. on Wi-Fi IP change or
    /// USB Bluetooth dongle hotplug) without interrupting an active or handshaking wired USB session.
    fn restart_wireless_only(self: &Arc<Self>) {
        if self.selftest.is_running() {
            return;
        }
        let prefs = self.prefs.read().clone();
        if prefs.mode != "auto" && prefs.mode != "wireless" {
            {
                let mut sup = self.supervisors.lock();
                sup.stop_wireless();
            }
            set_wireless_firewall(false);
            self.car_ap.stop();
            return;
        }
        if !prefs.car_softap_enabled {
            self.car_ap.stop();
        }
        let Some(mfi_auth) = self.mfi.authenticator() else {
            return;
        };
        let mut sup = self.supervisors.lock();
        sup.stop_wireless();
        set_wireless_firewall(false);
        self.start_wireless_locked(&mut sup, &prefs, &mfi_auth);
    }

    fn refresh_wireless_or_all(self: &Arc<Self>) {
        let mode = self.prefs.read().mode.clone();
        let has_wired = self.supervisors.lock().wired.is_some();
        if has_wired && (mode == "auto" || mode == "wired") {
            self.restart_wireless_only();
        } else {
            self.restart_supervisors();
        }
    }

    fn start_wireless_locked(
        self: &Arc<Self>,
        sup: &mut RunningSupervisors,
        prefs: &CarPlayPrefs,
        mfi_auth: &Arc<dyn cars_mfi::MfiAuthenticator>,
    ) {
        if prefs.mode == "auto" || prefs.mode == "wireless" {
            let probe = probe_tesla_wireless();
            *self.last_wlan_ip.lock() = probe.wlan_ip.clone();

            // Bring up Car-Hosted 5GHz SoftAP (`ve-cp0`) when enabled & supported on QCA6595
            if prefs.car_softap_enabled && is_softap_supported() {
                let was_active = self.car_ap.status().active;
                match self
                    .car_ap
                    .ensure_started(&prefs.car_softap_ssid, &prefs.car_softap_passphrase)
                {
                    Ok(ap_st) => {
                        if !was_active {
                            self.log(format!(
                                "[车载热点] 车机自建 {} 专属热点已就绪：{} (Ch {} / {} MHz · {} · 无网关 DHCP 保留手机 5G 上网)",
                                ap_st.band, ap_st.ssid, ap_st.channel, ap_st.frequency_mhz, ap_st.ipv4
                            ));
                        }
                    }
                    Err(e) => {
                        self.log(format!("[车载热点] 启动失败（已自动回退车机 Wi-Fi 路径）: {e}"));
                    }
                }
            }

            let car_ap_st = self.car_ap.status();
            let cfg = self.build_session_config();
            let want_lan_fallback = prefs.mode == "wireless" || car_ap_st.active || !self.pairings.is_empty();
            if probe.bluez_dbus_ready || car_ap_st.active || want_lan_fallback {
                set_wireless_firewall(true);
            }
            // 2A: If BlueZ D-Bus is ready AND Wi-Fi SSID is known, start full WirelessBootstrap (BT iAP2 + AirPlay :7000)
            if probe.bluez_dbus_ready && cfg.wifi.is_some() {
                let st_weak_log = Arc::downgrade(self);
                let bt = self.bt.clone();
                let car_ap_mgr = self.car_ap.clone();
                let mfi_clone = mfi_auth.clone();
                let last_ip = self.last_iphone.clone();
                let sink_kf = self.sink.clone();
                let carplay = WirelessCarPlay::new(&cfg, Arc::new(move |_| sink_kf.request_keyframe()));
                let listener = Arc::new(DaemonAirPlayListener {
                    state: Arc::downgrade(self),
                    transport: "wireless",
                });
                let wb = WirelessBootstrap::new(
                    cfg.clone(),
                    self.sink.clone(),
                    listener,
                    Arc::new(NoPhoneDataTap),
                    carplay,
                    WIRELESS_RETRY_MS,
                    Arc::new(move || {
                        let mdns = if car_ap_mgr.status().active {
                            TeslaSharedMdns::open_raw_on_iface(CAR_AP_IFACE)
                        } else {
                            TeslaSharedMdns::open()?
                        };
                        let pc_net = cars_platform::pc_network();
                        let lg_weak = st_weak_log.clone();
                        let diag: cars_core::Diag = Arc::new(move |m| {
                            if let Some(s) = lg_weak.upgrade() {
                                s.log(format!("[无线] {m}"));
                            }
                        });
                        let inner = DesktopParts::with_platform(
                            Some(mfi_clone.clone()),
                            bt.clone(),
                            mdns,
                            pc_net,
                            OsNetStack::shared(),
                            last_ip.clone(),
                            diag,
                        );
                        Ok(Arc::new(TeslaWirelessParts {
                            inner,
                            car_ap: car_ap_mgr.clone(),
                        }))
                    }),
                );
                let st_cfg_weak = Arc::downgrade(self);
                wb.set_read_config(Arc::new(move || {
                    st_cfg_weak
                        .upgrade()
                        .map(|s| s.build_session_config())
                        .ok_or_else(|| cars_session::SessionError::InvalidArgument("daemon closed".to_owned()))
                }));
                let st_weak = Arc::downgrade(self);
                wb.set_on_status(Arc::new(move |status| {
                    if let Some(st) = st_weak.upgrade() {
                        let (code, zh) = translate_link_status("无线", &status);
                        if *st.connected_transport.read() == "none" {
                            st.set_phase(code, &zh);
                        }
                        st.log(format!("[无线 CarPlay] {zh}"));
                    }
                }));
                let st_weak2 = Arc::downgrade(self);
                wb.set_on_link(Arc::new(move |lnk| {
                    if let Some(st) = st_weak2.upgrade() {
                        let active = lnk.is_some();
                        if let Some(l) = &lnk {
                            let _ = l.night_mode(st.night_mode.load(Ordering::Acquire));
                        }
                        *st.active_link.write() = lnk;
                        if active {
                            *st.connected_transport.write() = "wireless".to_owned();
                            let audio_zh = if st.prefs.read().tesla_bt_audio_bypass {
                                "原车蓝牙音频直通"
                            } else {
                                "车机原生音响直出"
                            };
                            st.set_phase("STREAMING", &format!("无线 CarPlay 60fps 投屏中（{audio_zh}）"));
                            st.log("[无线 CarPlay] 无线会话已上线");
                        } else if *st.connected_transport.read() == "wireless" {
                            *st.connected_transport.write() = "none".to_owned();
                            st.sink.clear_stream();
                            st.set_phase("WAIT_WIRELESS", "无线 CarPlay 会话已断开，等待重新连接...");
                        }
                    }
                }));
                wb.start();
                sup.wireless = Some(wb);
                let wifi_path_desc = if car_ap_st.active {
                    format!(
                        "车机自建 {} 热点 {} (Ch {} · {})",
                        car_ap_st.band, car_ap_st.ssid, car_ap_st.channel, car_ap_st.ipv4
                    )
                } else {
                    format!(
                        "车机 Wi-Fi ({})",
                        probe.wlan_ssid.as_deref().unwrap_or("已连热点")
                    )
                };
                self.log(format!(
                    "Step 2 无线 CarPlay 引擎已启动 ({} BlueZ iAP2 + {} + mDNS + AirPlay :7000 + 防火墙已放行)",
                    if probe.native_bluez_active { "原车零外设" } else { "隔离" },
                    wifi_path_desc
                ));
                if prefs.mode == "wireless" {
                    let alias_hint = probe
                        .adapter_alias
                        .as_deref()
                        .map(|a| format!("「{a}」"))
                        .unwrap_or_default();
                    let msg = if car_ap_st.active {
                        format!(
                            "无线 CarPlay 全自动就绪（车机自建 {} 热点 {} + 原车蓝牙{alias_hint}）：手机无需开热点，在特斯拉蓝牙连接 iPhone 即可自动秒连且保持 5G 上网",
                            car_ap_st.band, car_ap_st.ssid
                        )
                    } else {
                        let ssid_label = probe.wlan_ssid.as_deref().unwrap_or("热点");
                        format!(
                            "无线 CarPlay 就绪（热点 {ssid_label} + 原车蓝牙{alias_hint}）：在特斯拉蓝牙连接 iPhone 即可自动无线投屏"
                        )
                    };
                    self.set_phase("WAIT_WIRELESS", &msg);
                }
            } else if probe.bluez_dbus_ready && cfg.wifi.is_none() {
                if prefs.mode == "wireless" {
                    self.set_phase(
                        "WAIT_HOTSPOT",
                        "原车蓝牙无线引导已就绪：请开启上方「车机自建 5GHz 专属热点」，或让车机与手机连入同一路由器/第三方热点",
                    );
                }
                self.log("[无线 CarPlay] BlueZ 蓝牙已就绪，等待车机自建热点或车机 Wi-Fi 上线...");
            } else if want_lan_fallback {
                let (bind_iface, bind_ip): (Option<&str>, Option<IpAddr>) = if car_ap_st.active {
                    (Some(CAR_AP_IFACE), Some(IpAddr::V4(CAR_AP_IPV4)))
                } else {
                    (
                        probe.wlan_iface.as_deref(),
                        probe.wlan_ip.as_deref().and_then(|s| s.parse::<IpAddr>().ok()),
                    )
                };
                if let Some(wlan_ip) = bind_ip {
                // 2B: Same-LAN / Car SoftAP AirPlay :7000 + Bonjour (_airplay._tcp & _carplay-ctrl._tcp)
                if let Ok(mut air_play) = CarPlayConfig::air_play(&cfg) {
                    air_play.disable_audio_output = prefs.tesla_bt_audio_bypass;
                    air_play.main_buffered_audio = !prefs.tesla_bt_audio_bypass;
                    air_play.microphone = !prefs.tesla_bt_audio_bypass;
                    air_play.microphone_opus = !prefs.tesla_bt_audio_bypass;
                    let os = OsNetStack::shared();
                    let binds = collect_wlan_bind_addrs(bind_iface, wlan_ip);

                    let st_link_weak = Arc::downgrade(self);
                    let sink_kf = self.sink.clone();
                    let links = Arc::new(CarPlayLinks::new(
                        Arc::new(move |_| sink_kf.request_keyframe()),
                        Arc::new(move |lnk| {
                            if let Some(st) = st_link_weak.upgrade() {
                                let active = lnk.is_some();
                                if let Some(l) = &lnk {
                                    let _ = l.night_mode(st.night_mode.load(Ordering::Acquire));
                                }
                                *st.active_link.write() = lnk;
                                if active {
                                    *st.connected_transport.write() = "wireless_lan".to_owned();
                                    let audio_zh = if st.prefs.read().tesla_bt_audio_bypass {
                                        "原车蓝牙音频直通"
                                    } else {
                                        "车机原生音响直出"
                                    };
                                    st.set_phase("STREAMING", &format!("无线同网 CarPlay 60fps 投屏中（{audio_zh}）"));
                                    st.log("[无线同网] CarPlay 会话已上线");
                                } else if *st.connected_transport.read() == "wireless_lan" {
                                    *st.connected_transport.write() = "none".to_owned();
                                    st.set_phase("WAIT_CABLE", "无线 CarPlay 会话已断开，等待重新连接...");
                                }
                            }
                        }),
                    ));

                    let listener_cb = Arc::new(DaemonLanAirPlayListener {
                        state: Arc::downgrade(self),
                        links: links.clone(),
                    });
                    let base_media = CarPlayMediaEngine::new(
                        self.sink.clone() as Arc<dyn MediaSink>,
                        !prefs.tesla_bt_audio_bypass,
                    );
                    let links_fb = links.clone();
                    let media: Arc<dyn AirPlayMediaHandler> = reporting_feedback(
                        base_media as Arc<dyn AirPlayMediaHandler>,
                        Arc::new(move |session| links_fb.heard(session)),
                    );

                    let id = self.identity.clone();
                    let pr = self.pairings.clone();
                    let mf = mfi_auth.clone();
                    let ap_clone = air_play.clone();
                    let os_clone = os.clone();
                    let st_err_weak = Arc::downgrade(self);
                    let l = AirPlayListener::new(
                        os.clone(),
                        binds.clone(),
                        CarPlayConfig::PORT,
                        Arc::new(move |conn| {
                            AirPlaySession::new(
                                conn,
                                os_clone.clone(),
                                ap_clone.clone(),
                                id.clone(),
                                pr.clone(),
                                Some(mf.clone()),
                                listener_cb.clone(),
                                media.clone(),
                                Arc::new(OsRandom),
                            )
                        }),
                        Arc::new(move |e| {
                            if let Some(st) = st_err_weak.upgrade() {
                                st.log(format!("[无线 AirPlay 监听错误] {e}"));
                            }
                        }),
                    );
                    match l.start() {
                        Ok(bound_port) => {
                            air_play.port = bound_port;
                            let bonjour_log_weak = Arc::downgrade(self);
                            let bonjour_diag: cars_core::Diag = Arc::new(move |m| {
                                if let Some(st) = bonjour_log_weak.upgrade() {
                                    st.log(format!("[无线 Bonjour] {m}"));
                                }
                            });
                            let mut bonjour_ok = false;
                            let mdns_res = if car_ap_st.active {
                                Ok(TeslaSharedMdns::open_raw_on_iface(CAR_AP_IFACE))
                            } else {
                                TeslaSharedMdns::open()
                            };
                            if let Ok(mdns) = mdns_res {
                                let bonjour = DesktopBonjour::new(
                                    air_play,
                                    self.identity.clone(),
                                    binds.clone(),
                                    bonjour_diag,
                                    mdns,
                                    os,
                                );
                                match bonjour.start() {
                                    Ok(()) => {
                                        bonjour_ok = true;
                                        sup.lan_bonjour = Some(Box::new(bonjour));
                                    }
                                    Err(e) => {
                                        self.log(format!("[无线 Bonjour] 启动失败: {e}"));
                                    }
                                }
                            }
                            sup.lan_mdns_listener = Some(l);
                            let addr_desc: Vec<String> = binds.iter().map(|a| a.address().to_string()).collect();
                            self.log(format!(
                                "Step 2 无线同网 AirPlay{}已就绪 ([{}] :{bound_port}，防火墙已放行 67/5353/7000/高端口)",
                                if bonjour_ok { "+Bonjour " } else { " " },
                                addr_desc.join(", ")
                            ));
                        }
                        Err(e) => {
                            self.log(format!("[无线 AirPlay] 监听 {wlan_ip}:7000 失败: {e}"));
                        }
                    }
                }
                if prefs.mode == "wireless" {
                    let ssid_label = if car_ap_st.active {
                        car_ap_st.ssid.as_str()
                    } else {
                        probe.wlan_ssid.as_deref().unwrap_or("Wi-Fi")
                    };
                    let hint = if probe.native_bluez_supported {
                        format!(
                            "无线热点 {ssid_label} ({wlan_ip}) 已就绪：点击左侧「一键开启原车蓝牙零外设无线模式」即可自动唤醒 iPhone 无线 CarPlay"
                        )
                    } else {
                        format!(
                            "无线热点 {ssid_label} ({wlan_ip}) 已就绪，等待蓝牙 iAP2 触发：原车 {} 蓝牙由电话钥匙独占，请在手套箱插免驱 USB 蓝牙棒（CSR8510）或切换有线直连",
                            probe.tesla_bt_type
                        )
                    };
                    self.set_phase("WAIT_BT_DONGLE", &hint);
                }
                } else if prefs.mode == "wireless" {
                    let hint = if probe.native_bluez_supported {
                        "无线待机中：开启「车机自建 5GHz 专属热点」并点击「开启原车蓝牙零外设无线」即可免开手机热点零外设投屏".to_owned()
                    } else {
                        format!(
                            "无线待机中：请开启「车机自建 5GHz 专属热点」，并在手套箱插入免驱 USB 蓝牙棒（原车 {} 蓝牙由电话钥匙独占）",
                            probe.tesla_bt_type
                        )
                    };
                    self.set_phase("WAIT_BT_DONGLE", &hint);
                }
            } else if prefs.mode == "wireless" {
                let hint = if probe.native_bluez_supported {
                    "无线待机中：开启「车机自建 5GHz 专属热点」并点击「开启原车蓝牙零外设无线」即可免开手机热点零外设投屏".to_owned()
                } else {
                    format!(
                        "无线待机中：请开启「车机自建 5GHz 专属热点」，并在手套箱插入免驱 USB 蓝牙棒（原车 {} 蓝牙由电话钥匙独占）",
                        probe.tesla_bt_type
                    )
                };
                self.set_phase("WAIT_BT_DONGLE", &hint);
            }
        }
    }
}

struct TeslaHotspotManager {
    inner: Box<dyn WirelessHotspotManager>,
    car_ap: Arc<CarSoftApManager>,
}

impl WirelessHotspotManager for TeslaHotspotManager {
    fn start(&self, timeout_millis: u64) -> Result<WirelessHotspotInfo, SessionError> {
        let mut info = self.inner.start(timeout_millis)?;
        let ap = self.car_ap.status();
        if ap.active {
            if ap.channel > 0 {
                info.channel = ap.channel;
            }
            if ap.frequency_mhz > 0 {
                info.frequency_mhz = Some(ap.frequency_mhz);
            }
            if let Some(bssid) = ap.bssid_bytes() {
                info.access_point_bssid = Some(bssid);
            }
            if !ap.band.is_empty() {
                info.band_label = ap.band;
            }
            info.backend = WirelessHotspotBackend::LocalOnlyHotspot;
            info.interface_name = Some(CAR_AP_IFACE.to_owned());
        }
        Ok(info)
    }

    fn validate_ready(&self) -> Result<(), SessionError> {
        self.inner.validate_ready()
    }

    fn on_car_play_confirmed(&self) {
        self.inner.on_car_play_confirmed();
    }

    fn connection_diagnostic_snapshot(&self) -> String {
        let ap = self.car_ap.status();
        if ap.active {
            format!(
                "car_softap={} ch={} leases={}",
                ap.iface, ap.channel, ap.dhcp_leases
            )
        } else {
            self.inner.connection_diagnostic_snapshot()
        }
    }

    fn close(&self) {
        self.inner.close();
    }
}

struct TeslaWirelessParts {
    inner: DesktopParts,
    car_ap: Arc<CarSoftApManager>,
}

impl WirelessParts for TeslaWirelessParts {
    fn mfi(&self) -> Option<Arc<dyn MfiAuthenticator>> {
        self.inner.mfi()
    }

    fn network(&self, now: &SessionConfig) -> Result<Box<dyn WirelessHotspotManager>, SessionError> {
        let mgr = self.inner.network(now)?;
        if self.car_ap.status().active {
            Ok(Box::new(TeslaHotspotManager {
                inner: mgr,
                car_ap: self.car_ap.clone(),
            }))
        } else {
            Ok(mgr)
        }
    }

    fn radio_address(&self) -> Result<String, SessionError> {
        self.inner.radio_address()
    }

    fn media(&self, sink: Arc<dyn MediaSink>, microphone_enabled: bool) -> Arc<dyn AirPlayMediaHandler> {
        self.inner.media(sink, microphone_enabled)
    }

    fn advertise(
        &self,
        config: &AirPlayConfig,
        identity: &AirPlayIdentity,
        addresses: &[ScopedAddress],
    ) -> Result<Box<dyn Closeable>, SessionError> {
        self.inner.advertise(config, identity, addresses)
    }

    fn connect_iphone(
        &self,
        now: &SessionConfig,
        on_pairing: PairingObserver,
    ) -> Result<Arc<dyn DuplexStream>, SessionError> {
        self.inner.connect_iphone(now, on_pairing)
    }

    fn control(
        &self,
        session: Arc<dyn CsmSession>,
        args: WirelessControlArgs,
    ) -> Result<Iap2WirelessControlResult, SessionError> {
        self.inner.control(session, args)
    }
}

struct DaemonLanAirPlayListener {
    state: std::sync::Weak<AppState>,
    links: Arc<CarPlayLinks>,
}

impl AirPlaySessionListener for DaemonLanAirPlayListener {
    fn on_session_active(&self, session: &Arc<AirPlaySession>) {
        self.links.active(session);
    }

    fn on_session_ended(&self, session: &Arc<AirPlaySession>) {
        if let Some(st) = self.state.upgrade() {
            st.sink.clear_stream();
        }
        self.links.ended(session);
    }

    fn on_debug_log(&self, message: &str) {
        if let Some(st) = self.state.upgrade() {
            st.log(format!("[无线 AirPlay] {message}"));
        }
    }

    fn on_transport_error(&self, message: &str) {
        if let Some(st) = self.state.upgrade() {
            st.log(format!("[无线 AirPlay 错误] {message}"));
        }
    }
}

fn set_wireless_firewall(open: bool) {
    for bin in ["iptables", "ip6tables"] {
        for iface_pat in ["wlan+", "ve-cp+"] {
            for _ in 0..4 {
                let ok = std::process::Command::new(bin)
                    .args(["-D", "INPUT", "-i", iface_pat, "-j", "CARPLAY_WLAN_IN"])
                    .status()
                    .map(|s| s.success())
                    .unwrap_or(false);
                if !ok {
                    break;
                }
            }
        }
        let _ = std::process::Command::new(bin).args(["-F", "CARPLAY_WLAN_IN"]).status();
        let _ = std::process::Command::new(bin).args(["-X", "CARPLAY_WLAN_IN"]).status();
        if open {
            let _ = std::process::Command::new(bin).args(["-N", "CARPLAY_WLAN_IN"]).status();
            if bin == "iptables" {
                let _ = std::process::Command::new(bin)
                    .args(["-A", "CARPLAY_WLAN_IN", "-p", "udp", "--dport", "67", "-j", "ACCEPT"])
                    .status();
            }
            let _ = std::process::Command::new(bin)
                .args(["-A", "CARPLAY_WLAN_IN", "-p", "udp", "--dport", "5353", "-j", "ACCEPT"])
                .status();
            let _ = std::process::Command::new(bin)
                .args(["-A", "CARPLAY_WLAN_IN", "-p", "tcp", "--dport", "7000:7020", "-j", "ACCEPT"])
                .status();
            let _ = std::process::Command::new(bin)
                .args(["-A", "CARPLAY_WLAN_IN", "-p", "tcp", "--dport", "32768:65535", "-j", "ACCEPT"])
                .status();
            let _ = std::process::Command::new(bin)
                .args(["-A", "CARPLAY_WLAN_IN", "-p", "udp", "--dport", "32768:65535", "-j", "ACCEPT"])
                .status();
            for iface_pat in ["wlan+", "ve-cp+"] {
                let _ = std::process::Command::new(bin)
                    .args(["-I", "INPUT", "1", "-i", iface_pat, "-j", "CARPLAY_WLAN_IN"])
                    .status();
            }
        }
    }
}

fn collect_wlan_bind_addrs(wlan_iface: Option<&str>, fallback_ip: IpAddr) -> Vec<ScopedAddress> {
    let mut out = Vec::new();
    let mut seen_v4 = false;
    if let (Some(target_if), Ok(nics)) = (wlan_iface, cars_platform::pc_network().interfaces()) {
        for nic in nics {
            if nic.name != target_if {
                continue;
            }
            for addr in nic.addresses {
                if addr.is_loopback() || addr.is_unspecified() || addr.is_multicast() {
                    continue;
                }
                match addr {
                    IpAddr::V4(v4) if !v4.is_link_local() => {
                        seen_v4 = true;
                        out.push(ScopedAddress::unscoped(IpAddr::V4(v4)));
                    }
                    IpAddr::V6(v6) => {
                        let scope = if (v6.segments()[0] & 0xffc0) == 0xfe80 {
                            nic.index
                        } else {
                            0
                        };
                        out.push(ScopedAddress::new(IpAddr::V6(v6), scope));
                    }
                    _ => {}
                }
            }
        }
    }
    if !seen_v4 {
        out.insert(0, ScopedAddress::unscoped(fallback_ip));
    }
    out
}

fn read_sys_attr(dir: &Path, name: &str) -> String {
    fs::read_to_string(dir.join(name))
        .map(|s| s.trim().to_owned())
        .unwrap_or_default()
}

struct ResilientPairRecords {
    dir: PathBuf,
    udid: Option<String>,
    primary: DirectPairRecords,
}

impl ResilientPairRecords {
    fn new(dir: &Path, udid: Option<&str>) -> Result<Self, UsbError> {
        let clean_udid = udid.map(str::trim).filter(|s| !s.is_empty()).map(str::to_owned);
        let primary = DirectPairRecords::new(dir, clean_udid.as_deref())?;
        Ok(Self {
            dir: dir.to_path_buf(),
            udid: clean_udid,
            primary,
        })
    }
}

impl PairRecordSource for ResilientPairRecords {
    fn load(&self) -> Result<Option<LockdownPairRecord>, UsbError> {
        if let Some(rec) = self.primary.load()? {
            return Ok(Some(rec));
        }
        if self.udid.is_some() {
            if let Ok(fallback) = DirectPairRecords::new(&self.dir, None)
                && let Ok(Some(rec)) = fallback.load()
            {
                let _ = self.primary.save(&rec);
                return Ok(Some(rec));
            }
        } else if let Ok(rd) = fs::read_dir(&self.dir) {
            let mut candidates: Vec<PathBuf> = rd
                .flatten()
                .map(|e| e.path())
                .filter(|p| p.extension().and_then(|s| s.to_str()) == Some("pairrecord"))
                .collect();
            if candidates.len() == 1 {
                if let Some(path) = candidates.pop()
                    && let Ok(bytes) = fs::read(path)
                    && let Ok(rec) = LockdownPairRecord::restore_stored(&bytes)
                {
                    return Ok(Some(rec));
                }
            }
        }
        Ok(None)
    }

    fn save(&self, record: &LockdownPairRecord) -> Result<(), UsbError> {
        self.primary.save(record)?;
        if self.udid.is_some() {
            let _ = fs::remove_file(self.dir.join("iphone.pairrecord"));
        }
        Ok(())
    }

    fn clear(&self) -> Result<(), UsbError> {
        self.primary.clear()?;
        if self.udid.is_some() {
            let _ = fs::remove_file(self.dir.join("iphone.pairrecord"));
        }
        Ok(())
    }

    fn can_pair(&self) -> bool {
        true
    }
}

fn count_lockdown_pair_records(data_dir: &Path) -> usize {
    let dir = data_dir.join("lockdown");
    let Ok(rd) = fs::read_dir(dir) else {
        return 0;
    };
    rd.flatten()
        .filter(|e| {
            let p = e.path();
            p.is_file() && p.extension().and_then(|s| s.to_str()) == Some("pairrecord")
        })
        .count()
}

fn inspect_usb_bus(
    phase: &str,
    phase_zh: &str,
    mfi_ready: bool,
    lockdown_paired: bool,
    wireless_probe: &TeslaWirelessProbe,
    car_ap: &CarSoftApStatus,
) -> (Vec<UsbBusDevice>, bool, String) {
    let mut devs = Vec::new();
    if let Ok(rd) = fs::read_dir("/sys/bus/usb/devices") {
        for entry in rd.flatten() {
            let fname = entry.file_name().to_string_lossy().to_string();
            if !fname.as_bytes().first().is_some_and(|b| b.is_ascii_digit()) || fname.contains(':') {
                continue;
            }
            let p = entry.path();
            let vid = read_sys_attr(&p, "idVendor").to_ascii_lowercase();
            let pid = read_sys_attr(&p, "idProduct").to_ascii_lowercase();
            if vid.is_empty() || pid.is_empty() {
                continue;
            }
            let mut auth_s = read_sys_attr(&p, "authorized");
            let is_apple = vid == "05ac";
            if is_apple && auth_s == "0" {
                if fs::write(p.join("authorized"), "1").is_ok() {
                    auth_s = "1".to_owned();
                }
            }
            let busnum = read_sys_attr(&p, "busnum");
            let devnum = read_sys_attr(&p, "devnum");
            let bus_dev = if !busnum.is_empty() && !devnum.is_empty() {
                format!("{busnum}:{devnum} ({fname})")
            } else {
                fname.clone()
            };
            let prod = read_sys_attr(&p, "product");
            let mfg = read_sys_attr(&p, "manufacturer");
            let product = match (mfg.is_empty(), prod.is_empty()) {
                (false, false) if !prod.to_ascii_lowercase().starts_with(&mfg.to_ascii_lowercase()) => {
                    format!("{mfg} {prod}")
                }
                (_, false) => prod,
                (false, true) => mfg,
                (true, true) => format!("{vid}:{pid}"),
            };
            let speed = read_sys_attr(&p, "speed");
            let mut is_storage = false;
            if let Ok(sub) = fs::read_dir(&p) {
                for se in sub.flatten() {
                    let sname = se.file_name().to_string_lossy().to_string();
                    if sname.starts_with(&fname) && sname.contains(':') {
                        if read_sys_attr(&se.path(), "bInterfaceClass").eq_ignore_ascii_case("08") {
                            is_storage = true;
                        }
                    }
                }
            }
            let is_internal = (vid == "064b" && pid == "0007") || vid == "2c7c" || vid == "1d6b";
            let is_hub = !is_internal && read_sys_attr(&p, "bDeviceClass").eq_ignore_ascii_case("09");
            devs.push(UsbBusDevice {
                bus_dev,
                vid_pid: format!("{vid}:{pid}"),
                product,
                speed: if speed.is_empty() { "?".to_owned() } else { format!("{speed}M") },
                authorized: auth_s != "0",
                is_apple,
                is_internal,
                is_hub,
                is_storage,
            });
        }
    }
    devs.sort_by(|a, b| {
        b.is_apple
            .cmp(&a.is_apple)
            .then(a.is_internal.cmp(&b.is_internal))
            .then(a.is_hub.cmp(&b.is_hub))
            .then(a.bus_dev.cmp(&b.bus_dev))
    });

    let usb_power_disabled = Path::new("/var/etc/usb_power_disabled").exists();
    let apple = devs.iter().find(|d| d.is_apple);
    let ext_non_apple: Vec<&UsbBusDevice> = devs
        .iter()
        .filter(|d| !d.is_internal && !d.is_hub && !d.is_apple)
        .collect();
    let ext_hubs: Vec<&UsbBusDevice> = devs
        .iter()
        .filter(|d| !d.is_internal && d.is_hub)
        .collect();

    let diag = if let Some(ip) = apple {
        if !mfi_ready {
            format!(
                "已检测到 iPhone ({}, {}, {})，但尚未导入离线 MFi 证书：请先在左侧导入 identity.pk8 与 certificate.p7b。",
                ip.vid_pid, ip.product, ip.speed
            )
        } else if phase == "STREAMING" {
            format!(
                "已连接 iPhone ({}, {}, {})：有线 USB CarPlay 全屏投屏运行中。",
                ip.vid_pid, ip.product, ip.speed
            )
        } else if lockdown_paired {
            format!(
                "已检测到 iPhone ({}, {}, {}) · 手机信任证书已配对就绪：当前状态 — {phase_zh}（若手机已点信任仍长期无画面，可点右侧「重置手机信任」重新配对）。",
                ip.vid_pid, ip.product, ip.speed
            )
        } else if phase == "LOCKDOWN_TRUST" {
            format!(
                "已检测到 iPhone ({}, {}, {})：请在手机解锁状态下点击弹窗「信任此电脑」，并输入手机锁屏密码完成首次确认（输入密码期间请勿拔线）。",
                ip.vid_pid, ip.product, ip.speed
            )
        } else if phase == "IPHONE_LOCKED" {
            format!(
                "已检测到 iPhone ({}, {}, {})：手机处于锁屏或「USB 配件受限」状态，请解锁 iPhone 屏幕后自动继续握手。",
                ip.vid_pid, ip.product, ip.speed
            )
        } else {
            format!(
                "已检测到 iPhone ({}, {}, {})：{phase_zh}",
                ip.vid_pid, ip.product, ip.speed
            )
        }
    } else if usb_power_disabled {
        "检测到车机 /var/etc/usb_power_disabled 标志生效（手套箱 USB 供电被关闭）！请点击右侧「重置手套箱 USB 供电」恢复。".to_owned()
    } else if !ext_non_apple.is_empty() {
        let names: Vec<String> = ext_non_apple.iter().map(|d| format!("{} ({})", d.product, d.vid_pid)).collect();
        format!(
            "检测到手套箱总线当前连接着：{}，尚未发现 iPhone。⚠️ 特斯拉中控扶手箱与后排所有 Type-C 口均为【纯充电口、无数据线】；请将 iPhone 用数据线插入【副驾手套箱 USB-A 口】（或带供电 USB 集线器）。",
            names.join("、")
        )
    } else if !ext_hubs.is_empty() {
        let names: Vec<String> = ext_hubs.iter().map(|d| format!("{} ({})", d.product, d.vid_pid)).collect();
        format!(
            "已检测到手套箱 USB 集线器 ({}) 在线，等待插入 iPhone 数据线（若使用无源集线器出现断连，请直插手套箱口或换带供电集线器）。",
            names.join("、")
        )
    } else if wireless_probe.native_bluez_active && wireless_probe.bluez_dbus_ready {
        let alias_hint = wireless_probe
            .adapter_alias
            .as_deref()
            .map(|a| format!("「{a}」"))
            .unwrap_or_default();
        if car_ap.active {
            format!(
                "📶 车机自建 {} 专属热点 + 原车蓝牙零外设无线已就绪：热点「{}」(Ch {} · {}) + 蓝牙{alias_hint} 均在线。iPhone 无需开个人热点，保持自身 5G 流量，在特斯拉蓝牙连接 iPhone 即可自动无线 CarPlay！",
                car_ap.band, car_ap.ssid, car_ap.channel, car_ap.ipv4
            )
        } else if let Some(ip) = wireless_probe.wlan_ip.as_deref() {
            let ssid = wireless_probe.wlan_ssid.as_deref().unwrap_or("Wi-Fi");
            format!(
                "📶 原车蓝牙零外设无线模式已就绪：蓝牙{alias_hint} + 热点「{ssid}」({ip}) 均已上线。请在特斯拉原厂蓝牙菜单连接 iPhone，手机将自动弹出 CarPlay 无线投屏（建议开启左侧「车机自建 5GHz 热点」免开手机热点）。"
            )
        } else {
            "📶 原车蓝牙零外设模式已激活：请点击左侧「开启车机 5GHz 专属热点」，手机无需开个人热点即可自动连车机热点并保持 5G 上网。".to_owned()
        }
    } else if !wireless_probe.bluez_dbus_ready
        && wireless_probe.usb_bt_dongles.is_empty()
        && (car_ap.active || wireless_probe.wlan_ip.is_some())
    {
        let net_desc = if car_ap.active {
            format!("车机自建 {} 热点「{}」({})", car_ap.band, car_ap.ssid, car_ap.ipv4)
        } else {
            format!(
                "车机 Wi-Fi 热点「{}」({})",
                wireless_probe.wlan_ssid.as_deref().unwrap_or("Wi-Fi"),
                wireless_probe.wlan_ip.as_deref().unwrap_or("")
            )
        };
        if wireless_probe.native_bluez_supported {
            format!(
                "📶 {net_desc} 已上线：点击左侧「一键开启原车蓝牙零外设无线模式」即可免硬件直接唤醒 iOS 无线 CarPlay，或插手套箱数据线有线直连。"
            )
        } else {
            format!(
                "当前手套箱 USB 口未检测到 iPhone 或 USB 蓝牙棒。📶 {net_desc} 已上线：原车 {} 蓝牙由电话钥匙独占，如需无线请在手套箱分线器插免驱 USB 蓝牙棒（CSR8510），或插回手套箱 USB 数据线有线投屏。",
                wireless_probe.tesla_bt_type
            )
        }
    } else {
        "当前手套箱 USB 口未检测到 iPhone（仅检测到车机内置模块）。⚠️ 2022+ Model 3/Y 中控扶手箱与后排所有 Type-C 口均为【纯充电口、无数据线】；请将 iPhone 用数据线插入【副驾手套箱 USB-A 口】；若已插入无反应请换一根数据线或点击「重置手套箱 USB 供电」。".to_owned()
    };

    (devs, usb_power_disabled, diag)
}

fn load_or_create_pairing_store(path: PathBuf) -> Arc<PairingStore> {
    let file_lock = Arc::new(Mutex::new(()));
    let mut initial: std::collections::HashMap<String, String> = fs::read_to_string(&path)
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();

    let hook_path = path.clone();
    let hook_lock = file_lock.clone();
    let store = Arc::new(PairingStore::new(Some(Arc::new(move |id: &str, pk: &[u8]| {
        let _g = hook_lock.lock();
        let mut map: std::collections::HashMap<String, String> = fs::read_to_string(&hook_path)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        map.insert(id.to_owned(), hex::encode(pk));
        if let Some(parent) = hook_path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(s) = serde_json::to_string_pretty(&map) {
            let _ = fs::write(&hook_path, s);
        }
    }))));

    for (id, pk_hex) in initial.drain() {
        if let Ok(pk) = hex::decode(&pk_hex) {
            store.save(&id, &pk);
        }
    }
    store
}

struct DaemonAirPlayListener {
    state: std::sync::Weak<AppState>,
    transport: &'static str,
}

impl AirPlaySessionListener for DaemonAirPlayListener {
    fn on_session_active(&self, _session: &Arc<AirPlaySession>) {
        if let Some(st) = self.state.upgrade() {
            *st.connected_transport.write() = self.transport.to_owned();
            let audio_zh = if st.prefs.read().tesla_bt_audio_bypass {
                "音频走原车蓝牙"
            } else {
                "车机原生音响直出"
            };
            st.set_phase("STREAMING", &format!("CarPlay 60fps 加密画面投屏中（{audio_zh}）"));
        }
    }

    fn on_session_ended(&self, _session: &Arc<AirPlaySession>) {
        if let Some(st) = self.state.upgrade() {
            st.sink.clear_stream();
            if self.transport == "wireless" {
                st.car_ap.clear_last_client_ip();
            }
            if *st.connected_transport.read() == self.transport {
                *st.connected_transport.write() = "none".to_owned();
                st.set_phase("WAIT_CABLE", "CarPlay 会话已断开，等待重新连接...");
            }
        }
    }

    fn on_debug_log(&self, message: &str) {
        if let Some(st) = self.state.upgrade() {
            st.log(format!("[{}] {message}", self.transport));
        }
    }

    fn on_transport_error(&self, message: &str) {
        if let Some(st) = self.state.upgrade() {
            st.log(format!("[{} 错误] {message}", self.transport));
        }
    }
}

fn translate_link_status(prefix: &str, status: &LinkStatus) -> (&'static str, String) {
    match status {
        LinkStatus::Starting => ("WAIT_CABLE", format!("{prefix}通道监听中，等待 iPhone 连接...")),
        LinkStatus::CallingPhone => ("BT_CALLING", "正在通过蓝牙 iAP2 呼叫已配对的 iPhone...".to_owned()),
        LinkStatus::BluetoothPairing(p) => ("BT_PAIRING", format!("蓝牙配对请求: {p:?}")),
        LinkStatus::Joining { known_phone } => (
            "WIFI_JOINING",
            if *known_phone {
                "iPhone 正在通过 Wi-Fi 接入 AirPlay 通道...".to_owned()
            } else {
                "请在 iPhone 弹窗点击「使用 CarPlay 车载」...".to_owned()
            },
        ),
        LinkStatus::Pairing => ("LOCKDOWN_TRUST", "请解锁 iPhone，点击弹窗「信任」并输入手机锁屏密码完成确认...".to_owned()),
        LinkStatus::ConnectingControl => ("IAP2_MFI_AUTH", "正在执行 iAP2 与离线 MFi 加密签名握手...".to_owned()),
        LinkStatus::Locked { .. } => ("IPHONE_LOCKED", "iPhone 已锁屏，请解锁手机以启动 CarPlay".to_owned()),
        LinkStatus::Failed { message, .. } => ("WAITING", format!("{prefix}等待中: {message}")),
    }
}

fn list_usb_iphones() -> Vec<String> {
    let Ok(host) = cars_platform::usb_host() else {
        return Vec::new();
    };
    let Ok(devs) = host.devices() else {
        return Vec::new();
    };
    devs.into_iter()
        .filter(|d| d.vendor_id == 0x05ac)
        .map(|d| format!("Apple 05ac:{:04x} ({})", d.product_id, d.key))
        .collect()
}

fn load_or_create_airplay_identity(path: &Path) -> AirPlayIdentity {
    if let Ok(raw) = fs::read_to_string(path) {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
            if let (Some(sk_h), Some(pk_h), Some(pid)) = (
                v.get("private_key").and_then(|x| x.as_str()),
                v.get("public_key").and_then(|x| x.as_str()),
                v.get("pairing_id").and_then(|x| x.as_str()),
            ) {
                if let (Ok(sk), Ok(pk)) = (hex::decode(sk_h), hex::decode(pk_h)) {
                    if sk.len() == 32 && pk.len() == 32 {
                        let mut priv_k = [0u8; 32];
                        let mut pub_k = [0u8; 32];
                        priv_k.copy_from_slice(&sk);
                        pub_k.copy_from_slice(&pk);
                        return AirPlayIdentity {
                            private_key: priv_k,
                            public_key: pub_k,
                            pairing_id: pid.to_owned(),
                        };
                    }
                }
            }
        }
    }
    let id = AirPlayIdentity::generate(&OsRandom);
    let obj = serde_json::json!({
        "private_key": hex::encode(id.private_key),
        "public_key": hex::encode(id.public_key),
        "pairing_id": id.pairing_id,
    });
    if let Some(p) = path.parent() {
        let _ = fs::create_dir_all(p);
    }
    let _ = fs::write(path, serde_json::to_string_pretty(&obj).unwrap_or_default());
    id
}

fn regenerate_host_ids(path: &Path) -> HostIds {
    let ids = HostIds {
        host_id: uuid::Uuid::new_v4().to_string().to_uppercase(),
        system_buid: uuid::Uuid::new_v4().to_string().to_uppercase(),
    };
    let obj = serde_json::json!({
        "host_id": ids.host_id,
        "system_buid": ids.system_buid,
    });
    if let Some(p) = path.parent() {
        let _ = fs::create_dir_all(p);
    }
    let _ = fs::write(path, serde_json::to_string_pretty(&obj).unwrap_or_default());
    ids
}

fn load_or_create_host_ids(path: &Path) -> HostIds {
    if let Ok(raw) = fs::read_to_string(path) {
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&raw) {
            if let (Some(hid), Some(buid)) = (
                v.get("host_id").and_then(|x| x.as_str()),
                v.get("system_buid").and_then(|x| x.as_str()),
            ) {
                return HostIds {
                    host_id: hid.to_owned(),
                    system_buid: buid.to_owned(),
                };
            }
        }
    }
    regenerate_host_ids(path)
}

fn write_heartbeat_and_statusbar(st: &AppState) {
    let _ = fs::create_dir_all(SVC_RUN_DIR);
    let _ = fs::create_dir_all(STATUSBAR_DIR);
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let hb = serde_json::json!({
        "app_id": "carplay.native",
        "version": VERSION,
        "pid": std::process::id(),
        "port": CARPLAY_PORT,
        "ts": now,
    });
    let _ = fs::write(HEARTBEAT_FILE, hb.to_string());

    let prefs = st.prefs.read();
    if !prefs.statusbar_visible {
        let _ = fs::remove_file(STATUSBAR_FILE);
        return;
    }
    let vstats = st.sink.stats();
    let mfi = st.mfi.status();
    let (detail, dot, online) = if vstats.stream_active {
        (format!("{}fps", prefs.fps), "green", true)
    } else if st.selftest.is_running() {
        ("自检中".to_owned(), "blue", true)
    } else if mfi.ready {
        ("就绪".to_owned(), "green", true)
    } else {
        ("待证书".to_owned(), "amber", false)
    };
    let subtitle = if vstats.stream_active {
        format!("{} · {} 帧", prefs.mode, vstats.frames_total)
    } else if mfi.ready {
        format!("{} · {}", prefs.mode, mfi.key_type)
    } else {
        "打开 CarPlay 导入离线 MFi 证书".to_owned()
    };
    let sb = serde_json::json!({
        "app_id": "carplay.native",
        "label": "CarPlay",
        "detail": detail,
        "title": "PlaidBox 原生 CarPlay",
        "subtitle": subtitle,
        "nwid": format!("127.0.0.1:{CARPLAY_PORT}"),
        "dot": dot,
        "online": online,
        "theme": "auto",
        "display_mode": "full",
        "anchor": "auto_left",
        "bg_color": "",
        "text_color": "",
        "border_color": "",
        "radius": 16,
        "show_dot": true,
        "updated_at": now.to_string(),
    });
    let tmp = format!("{STATUSBAR_FILE}.tmp.{}", std::process::id());
    if fs::write(&tmp, sb.to_string()).is_ok() {
        let _ = fs::rename(&tmp, STATUSBAR_FILE);
    }
}

// ---------------- HTTP / WebSocket Handlers ----------------

async fn api_status(State(st): State<Arc<AppState>>) -> Json<StatusResponse> {
    let (phase, phase_zh) = st.phase.read().clone();
    let mfi_st = st.mfi.status();
    let lockdown_records = count_lockdown_pair_records(&st.data_dir);
    let lockdown_paired = lockdown_records > 0;
    let mut wireless_probe = probe_tesla_wireless();
    wireless_probe.switching =
        wireless_probe.switching || st.wireless_toggling.load(Ordering::Acquire);
    let car_ap = st.car_ap.status();
    let (usb_bus_devices, usb_power_disabled, usb_diagnosis_zh) =
        inspect_usb_bus(&phase, &phase_zh, mfi_st.ready, lockdown_paired, &wireless_probe, &car_ap);
    Json(StatusResponse {
        ok: true,
        version: VERSION.to_owned(),
        phase,
        phase_zh,
        connected_transport: st.connected_transport.read().clone(),
        selftest_running: st.selftest.is_running(),
        airplay_paired: !st.pairings.is_empty(),
        mfi: mfi_st,
        qr_portal: st.mfi.qr_portal_status(),
        video: st.sink.stats(),
        prefs: st.prefs.read().clone(),
        wireless_probe,
        car_ap,
        lan_relay: st.lan_relay.status(),
        netns: st.netns_status.read().clone(),
        usb_iphones: list_usb_iphones(),
        usb_bus_devices,
        usb_power_disabled,
        usb_diagnosis_zh,
        lockdown_paired,
        lockdown_records,
        logs: st.logs.lock().iter().cloned().collect(),
    })
}

async fn api_usb_recover(State(st): State<Arc<AppState>>) -> Json<serde_json::Value> {
    let notes = tokio::task::spawn_blocking(|| {
        let mut msgs = Vec::new();
        if Path::new("/var/etc/usb_power_disabled").exists() {
            let _ = fs::remove_file("/var/etc/usb_power_disabled");
            msgs.push("已清除 usb_power_disabled 标志".to_owned());
        }
        if Path::new("/usr/bin/usb-power").exists() {
            let off_ok = run_usb_power_bounded("off", Duration::from_secs(2));
            std::thread::sleep(Duration::from_millis(700));
            let on_ok = run_usb_power_bounded("on", Duration::from_secs(2));
            let boost_ok = run_usb_power_bounded("boost", Duration::from_secs(3));
            msgs.push(format!("VBUS 断电重上电 off={off_ok} on={on_ok} boost={boost_ok}"));
        } else {
            msgs.push("未发现 /usr/bin/usb-power（跳过硬件供电命令）".to_owned());
        }
        for udev in ["/bin/udevadm", "/sbin/udevadm", "/usr/bin/udevadm"] {
            if Path::new(udev).exists() {
                let _ = std::process::Command::new(udev)
                    .args(["trigger", "--subsystem-match=usb", "--action=change"])
                    .status();
                msgs.push("已触发 udev USB 重枚举".to_owned());
                break;
            }
        }
        std::thread::sleep(Duration::from_millis(800));
        msgs.join("；")
    })
    .await
    .unwrap_or_else(|e| format!("执行异常: {e}"));

    st.log(format!("[有线 USB] 已执行手套箱 USB 供电恢复与总线重枚举 ({notes})"));
    st.restart_supervisors();
    let (phase, phase_zh) = st.phase.read().clone();
    let lockdown_paired = count_lockdown_pair_records(&st.data_dir) > 0;
    let mut wireless_probe = probe_tesla_wireless();
    wireless_probe.switching =
        wireless_probe.switching || st.wireless_toggling.load(Ordering::Acquire);
    let car_ap = st.car_ap.status();
    let (usb_bus_devices, usb_power_disabled, usb_diagnosis_zh) =
        inspect_usb_bus(&phase, &phase_zh, st.mfi.status().ready, lockdown_paired, &wireless_probe, &car_ap);
    Json(serde_json::json!({
        "ok": true,
        "message": format!("已执行手套箱 USB 恢复：{notes}"),
        "usb_bus_devices": usb_bus_devices,
        "usb_power_disabled": usb_power_disabled,
        "usb_diagnosis_zh": usb_diagnosis_zh,
    }))
}

async fn api_mfi_status(State(st): State<Arc<AppState>>) -> Json<serde_json::Value> {
    Json(serde_json::json!({
        "ok": true,
        "mfi": st.mfi.status(),
        "qr_portal": st.mfi.qr_portal_status(),
    }))
}

async fn api_mfi_scan_usb(State(st): State<Arc<AppState>>) -> impl IntoResponse {
    match st.mfi.scan_usb_and_import() {
        Ok((src, mfi)) => {
            st.log(format!("已从 U 盘 ({src}) 自动导入并验签 MFi 证书 ({})", mfi.key_type));
            (StatusCode::OK, Json(serde_json::json!({"ok": true, "source": src, "mfi": mfi})))
        }
        Err(e) => (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": e}))),
    }
}

async fn api_mfi_upload(State(st): State<Arc<AppState>>, Json(p): Json<UploadMfiPayload>) -> impl IntoResponse {
    let kb = match base64::engine::general_purpose::STANDARD.decode(p.identity_b64.trim()) {
        Ok(b) => b,
        Err(e) => return (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": format!("私钥解码失败: {e}")}))),
    };
    let cb = match base64::engine::general_purpose::STANDARD.decode(p.certificate_b64.trim()) {
        Ok(b) => b,
        Err(e) => return (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": format!("证书解码失败: {e}")}))),
    };
    match st.mfi.import_bytes(&kb, &cb) {
        Ok(mfi) => {
            st.log(format!("已通过界面上传并验签离线 MFi 证书 ({})", mfi.key_type));
            (StatusCode::OK, Json(serde_json::json!({"ok": true, "mfi": mfi})))
        }
        Err(e) => (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": e}))),
    }
}

#[derive(Deserialize)]
struct FsListQuery {
    path: Option<String>,
}

async fn api_mfi_fs_list(Query(q): Query<FsListQuery>) -> impl IntoResponse {
    match MfiStore::list_local_fs(q.path.as_deref()) {
        Ok(v) => (StatusCode::OK, Json(v)),
        Err(e) => (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": e}))),
    }
}

#[derive(Deserialize)]
struct ImportPathsReq {
    key_path: String,
    cert_path: String,
}

async fn api_mfi_import_paths(State(st): State<Arc<AppState>>, Json(req): Json<ImportPathsReq>) -> impl IntoResponse {
    match st.mfi.import_from_paths(&req.key_path, &req.cert_path) {
        Ok(mfi) => {
            st.log(format!("已从车机本地路径导入并验签 MFi 证书 ({})", mfi.key_type));
            (StatusCode::OK, Json(serde_json::json!({"ok": true, "mfi": mfi})))
        }
        Err(e) => (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": e}))),
    }
}

#[derive(Deserialize)]
struct QrToggleReq {
    enable: bool,
}

async fn api_mfi_qr_portal(State(st): State<Arc<AppState>>, Json(req): Json<QrToggleReq>) -> impl IntoResponse {
    if req.enable {
        match st.mfi.start_qr_portal().await {
            Ok(qr) => (StatusCode::OK, Json(serde_json::json!({"ok": true, "qr_portal": qr}))),
            Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(serde_json::json!({"ok": false, "error": e}))),
        }
    } else {
        let qr = st.mfi.stop_qr_portal();
        (StatusCode::OK, Json(serde_json::json!({"ok": true, "qr_portal": qr})))
    }
}

async fn api_prefs_update(State(st): State<Arc<AppState>>, Json(mut new_prefs): Json<CarPlayPrefs>) -> Json<serde_json::Value> {
    new_prefs.res_migrated_v106 = true;
    new_prefs.sanitize();
    let need_restart = {
        let mut p = st.prefs.write();
        let session_changed = p.mode != new_prefs.mode
            || p.width != new_prefs.width
            || p.height != new_prefs.height
            || p.fps != new_prefs.fps
            || p.width_mm != new_prefs.width_mm
            || p.hevc != new_prefs.hevc
            || p.tesla_bt_audio_bypass != new_prefs.tesla_bt_audio_bypass
            || p.wifi_ssid != new_prefs.wifi_ssid
            || p.wifi_passphrase != new_prefs.wifi_passphrase
            || p.iphone_bt_mac != new_prefs.iphone_bt_mac
            || p.uart_bt_tty != new_prefs.uart_bt_tty
            || p.upstream_ws_url != new_prefs.upstream_ws_url
            || p.car_softap_enabled != new_prefs.car_softap_enabled
            || p.car_softap_ssid != new_prefs.car_softap_ssid
            || p.car_softap_passphrase != new_prefs.car_softap_passphrase;
        *p = new_prefs.clone();
        p.save(&st.prefs_path);
        session_changed
    };
    st.log(format!(
        "已更新配置: mode={} {}x{}@{}fps fit={} dpi={}mm hevc={} bt_bypass={} car_ap={}",
        new_prefs.mode,
        new_prefs.width,
        new_prefs.height,
        new_prefs.fps,
        new_prefs.canvas_fit,
        new_prefs.width_mm,
        new_prefs.hevc,
        new_prefs.tesla_bt_audio_bypass,
        new_prefs.car_softap_enabled
    ));
    if need_restart {
        st.restart_supervisors();
    }
    write_heartbeat_and_statusbar(&st);
    Json(serde_json::json!({"ok": true, "prefs": new_prefs}))
}

#[derive(Deserialize)]
struct ActionReq {
    action: String,
    #[serde(default)]
    dark: Option<bool>,
}

async fn api_control(State(st): State<Arc<AppState>>, Json(req): Json<ActionReq>) -> Json<serde_json::Value> {
    match req.action.as_str() {
        "restart" => {
            st.restart_supervisors();
        }
        "reset_trust" => {
            let ldir = st.data_dir.join("lockdown");
            let mut cleared = 0usize;
            if let Ok(rd) = fs::read_dir(&ldir) {
                for entry in rd.flatten() {
                    let p = entry.path();
                    if p.extension().and_then(|s| s.to_str()) == Some("pairrecord") && fs::remove_file(&p).is_ok() {
                        cleared += 1;
                    }
                }
            }
            let fresh_ids = regenerate_host_ids(&st.host_ids_path);
            *st.host_ids.write() = fresh_ids;
            st.log(format!(
                "[有线 USB] 已清除 {cleared} 条旧 Lockdown 配对记录并生成全新车机 HostID，请解锁 iPhone 重新点击「信任」并输入手机密码"
            ));
            st.restart_supervisors();
        }
        "keyframe" => {
            st.sink.request_keyframe();
        }
        "night_mode" => {
            if let Some(d) = req.dark {
                st.night_mode.store(d, Ordering::Release);
                if let Some(lnk) = st.active_link.read().as_ref() {
                    let _ = lnk.night_mode(d);
                }
            }
        }
        other => dispatch_key_action(&st, other),
    }
    Json(serde_json::json!({"ok": true}))
}

async fn api_selftest_start(State(st): State<Arc<AppState>>) -> impl IntoResponse {
    st.lan_relay.stop();
    {
        let mut sup = st.supervisors.lock();
        sup.stop_all();
    }
    let st_log = Arc::downgrade(&st);
    let res = st.selftest.start(
        st.sink.clone(),
        st.active_link.clone(),
        Arc::new(move |m| {
            if let Some(s) = st_log.upgrade() {
                s.log(m);
            }
        }),
    );
    match res {
        Ok(()) => {
            *st.connected_transport.write() = "selftest".to_owned();
            st.set_phase("SELFTEST", "[自检模式] 正在运行真实 AirPlay ChaCha20 H.264 加密回路自检");
            (StatusCode::OK, Json(serde_json::json!({"ok": true})))
        }
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(serde_json::json!({"ok": false, "error": e}))),
    }
}

async fn api_selftest_stop(State(st): State<Arc<AppState>>) -> Json<serde_json::Value> {
    st.selftest.stop();
    st.restart_supervisors();
    Json(serde_json::json!({"ok": true}))
}

async fn api_bt_status(State(st): State<Arc<AppState>>) -> Json<serde_json::Value> {
    let probe = probe_tesla_wireless();
    let devices = if probe.bluez_dbus_ready {
        st.bt.list_devices().await.unwrap_or_default()
    } else {
        Vec::new()
    };
    Json(serde_json::json!({
        "ok": true,
        "probe": probe,
        "devices": devices,
    }))
}

#[derive(Deserialize)]
struct BtEnableReq {
    #[serde(default)]
    uart_tty: Option<String>,
}

async fn api_bt_enable(State(st): State<Arc<AppState>>, Json(req): Json<BtEnableReq>) -> impl IntoResponse {
    let tty = req.uart_tty.or_else(|| {
        let u = st.prefs.read().uart_bt_tty.clone();
        if u.is_empty() { None } else { Some(u) }
    });
    match tokio::task::spawn_blocking(move || ensure_isolated_bluez(tty.as_deref())).await {
        Ok(Ok(msg)) => {
            st.log(format!("[无线蓝牙] {msg}"));
            st.restart_supervisors();
            (StatusCode::OK, Json(serde_json::json!({"ok": true, "message": msg})))
        }
        Ok(Err(e)) => (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": e}))),
        Err(e) => (StatusCode::INTERNAL_SERVER_ERROR, Json(serde_json::json!({"ok": false, "error": e.to_string()}))),
    }
}

#[derive(Deserialize)]
struct BtNativeModeReq {
    enable: bool,
}

async fn api_bt_native_mode(
    State(st): State<Arc<AppState>>,
    Json(req): Json<BtNativeModeReq>,
) -> impl IntoResponse {
    let enable = req.enable;
    st.log(if enable {
        "[原车蓝牙] 正在切换至特斯拉内置 BlueZ 零外设无线模式（内存无损挂载）..."
    } else {
        "[原车蓝牙] 正在卸载内存挂载并恢复特斯拉原厂蓝牙栈..."
    });
    match tokio::task::spawn_blocking(move || set_native_bluez_mode(enable)).await {
        Ok(Ok(msg)) => {
            {
                let mut p = st.prefs.write();
                p.native_bluez_mode = enable;
                p.save(&st.prefs_path);
            }
            st.log(format!("[原车蓝牙] {msg}"));
            st.restart_supervisors();
            let probe = probe_tesla_wireless();
            (
                StatusCode::OK,
                Json(serde_json::json!({"ok": true, "message": msg, "probe": probe})),
            )
        }
        Ok(Err(e)) => {
            st.log(format!("[原车蓝牙 错误] {e}"));
            let probe = probe_tesla_wireless();
            (
                StatusCode::BAD_REQUEST,
                Json(serde_json::json!({"ok": false, "error": e, "probe": probe})),
            )
        }
        Err(e) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(serde_json::json!({"ok": false, "error": e.to_string()})),
        ),
    }
}

#[derive(Deserialize)]
struct WifiSoftApReq {
    enable: bool,
}

async fn api_wifi_softap(
    State(st): State<Arc<AppState>>,
    Json(req): Json<WifiSoftApReq>,
) -> impl IntoResponse {
    let enable = req.enable;
    let (ssid, passphrase) = {
        let mut p = st.prefs.write();
        p.car_softap_enabled = enable;
        p.sanitize();
        p.save(&st.prefs_path);
        (p.car_softap_ssid.clone(), p.car_softap_passphrase.clone())
    };
    let ap_mgr = st.car_ap.clone();
    if enable {
        st.log(format!("[车载热点] 正在启动车机自建 5GHz 专属热点 ({ssid})..."));
        match tokio::task::spawn_blocking(move || ap_mgr.ensure_started(&ssid, &passphrase)).await {
            Ok(Ok(ap_st)) => {
                let msg = format!(
                    "车机 {} 专属热点「{}」已开启 (Ch {} / {} MHz · {})，手机无需开热点并保持 5G 上网",
                    ap_st.band, ap_st.ssid, ap_st.channel, ap_st.frequency_mhz, ap_st.ipv4
                );
                st.log(format!("[车载热点] {msg}"));
                st.restart_wireless_only();
                (
                    StatusCode::OK,
                    Json(serde_json::json!({"ok": true, "message": msg, "car_ap": st.car_ap.status()})),
                )
            }
            Ok(Err(e)) => {
                st.log(format!("[车载热点 错误] {e}"));
                (
                    StatusCode::BAD_REQUEST,
                    Json(serde_json::json!({"ok": false, "error": e, "car_ap": st.car_ap.status()})),
                )
            }
            Err(e) => (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(serde_json::json!({"ok": false, "error": e.to_string(), "car_ap": st.car_ap.status()})),
            ),
        }
    } else {
        st.log("[车载热点] 正在关闭车机自建虚拟热点 (ve-cp0)...");
        let _ = tokio::task::spawn_blocking(move || ap_mgr.stop()).await;
        st.restart_wireless_only();
        let msg = "已关闭车机自建虚拟热点，无线通道已切回车机 Wi-Fi 路径";
        st.log(format!("[车载热点] {msg}"));
        (
            StatusCode::OK,
            Json(serde_json::json!({"ok": true, "message": msg, "car_ap": st.car_ap.status()})),
        )
    }
}

#[derive(Deserialize)]
struct WirelessToggleReq {
    enable: bool,
}

async fn api_wireless_toggle(
    State(st): State<Arc<AppState>>,
    Json(req): Json<WirelessToggleReq>,
) -> impl IntoResponse {
    if is_native_bt_switching()
        || st
            .wireless_toggling
            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
            .is_err()
    {
        return (
            StatusCode::CONFLICT,
            Json(serde_json::json!({
                "ok": false,
                "error": "无线蓝牙通道正在切换中，请稍候约 6 秒后再试"
            })),
        );
    }
    let _toggle_guard = WirelessToggleGuard(st.clone());
    let prev_prefs = st.prefs.read().clone();
    let enable = req.enable;
    if enable {
        let (ssid, passphrase) = {
            let mut p = st.prefs.write();
            p.mode = "auto".to_owned();
            p.car_softap_enabled = true;
            p.sanitize();
            p.save(&st.prefs_path);
            (p.car_softap_ssid.clone(), p.car_softap_passphrase.clone())
        };
        let mut ap_note = String::new();
        if is_softap_supported() {
            let ap_mgr = st.car_ap.clone();
            let s = ssid.clone();
            let pw = passphrase.clone();
            match tokio::task::spawn_blocking(move || ap_mgr.ensure_started(&s, &pw)).await {
                Ok(Ok(ap_st)) => {
                    ap_note = format!("车载 {} 专网「{}」已开启", ap_st.band, ap_st.ssid);
                    st.log(format!("[无线一体开关] {ap_note}"));
                }
                Ok(Err(e)) => {
                    st.log(format!("[无线一体开关] 车载热点拉起失败（已回退车机 Wi-Fi）: {e}"));
                }
                Err(e) => {
                    st.log(format!("[无线一体开关] 车载热点任务异常: {e}"));
                }
            }
        }
        let probe = probe_tesla_wireless();
        if probe.native_bluez_supported && !probe.native_bluez_active {
            st.log("[无线一体开关] 正在开启原车蓝牙零外设模式（内存无损挂载）...");
            match tokio::task::spawn_blocking(|| set_native_bluez_mode(true)).await {
                Ok(Ok(msg)) => {
                    {
                        let mut p = st.prefs.write();
                        p.native_bluez_mode = true;
                        p.save(&st.prefs_path);
                    }
                    st.log(format!("[无线一体开关] {msg}"));
                }
                Ok(Err(e)) => {
                    st.log(format!("[无线一体开关 错误] 原车蓝牙切换失败，正在回滚热点与配置: {e}"));
                    let ap_mgr = st.car_ap.clone();
                    let _ = tokio::task::spawn_blocking(move || ap_mgr.stop()).await;
                    {
                        let mut p = st.prefs.write();
                        *p = prev_prefs;
                        p.save(&st.prefs_path);
                    }
                    st.refresh_wireless_or_all();
                    write_heartbeat_and_statusbar(&st);
                    return (
                        StatusCode::BAD_REQUEST,
                        Json(serde_json::json!({
                            "ok": false,
                            "error": format!("原车蓝牙零外设切换失败: {e}"),
                            "wireless_enabled": false
                        })),
                    );
                }
                Err(e) => {
                    st.log(format!("[无线一体开关 错误] 原车蓝牙切换任务异常，正在回滚: {e}"));
                    let ap_mgr = st.car_ap.clone();
                    let _ = tokio::task::spawn_blocking(move || ap_mgr.stop()).await;
                    {
                        let mut p = st.prefs.write();
                        *p = prev_prefs;
                        p.save(&st.prefs_path);
                    }
                    st.refresh_wireless_or_all();
                    write_heartbeat_and_statusbar(&st);
                    return (
                        StatusCode::INTERNAL_SERVER_ERROR,
                        Json(serde_json::json!({
                            "ok": false,
                            "error": e.to_string(),
                            "wireless_enabled": false
                        })),
                    );
                }
            }
        } else if probe.native_bluez_active {
            let mut p = st.prefs.write();
            p.native_bluez_mode = true;
            p.save(&st.prefs_path);
        } else if !probe.usb_bt_dongles.is_empty() && !probe.bluez_dbus_ready && probe.vhci_available {
            let _ = tokio::task::spawn_blocking(|| ensure_isolated_bluez(None)).await;
        }
        let post_probe = probe_tesla_wireless();
        st.refresh_wireless_or_all();
        write_heartbeat_and_statusbar(&st);
        let msg = if !post_probe.bluez_dbus_ready && post_probe.usb_bt_dongles.is_empty() {
            if ap_note.is_empty() {
                "已开启无线通道，但未检测到可用蓝牙 iAP2 适配器（请插有线或外接 CSR8510 蓝牙棒）".to_owned()
            } else {
                format!("{ap_note}，但未检测到可用蓝牙 iAP2 适配器（请插有线或外接 CSR8510 蓝牙棒）")
            }
        } else if ap_note.is_empty() {
            "无线 CarPlay 自动连接已开启".to_owned()
        } else {
            format!("无线 CarPlay 已开启（{ap_note}，手机保持 5G 上网）")
        };
        (
            StatusCode::OK,
            Json(serde_json::json!({
                "ok": true,
                "wireless_enabled": true,
                "message": msg
            })),
        )
    } else {
        {
            let mut p = st.prefs.write();
            p.mode = "wired".to_owned();
            p.car_softap_enabled = false;
            p.native_bluez_mode = false;
            p.save(&st.prefs_path);
        }
        let ap_mgr = st.car_ap.clone();
        let _ = tokio::task::spawn_blocking(move || ap_mgr.stop()).await;
        let probe = probe_tesla_wireless();
        let mut bt_restore_err: Option<String> = None;
        if probe.native_bluez_active {
            st.log("[无线一体开关] 正在关闭无线 CarPlay 并恢复特斯拉原厂蓝牙栈...");
            match tokio::task::spawn_blocking(|| set_native_bluez_mode(false)).await {
                Ok(Ok(msg)) => st.log(format!("[无线一体开关] {msg}")),
                Ok(Err(e)) => {
                    st.log(format!("[无线一体开关 错误] 恢复原厂蓝牙失败: {e}"));
                    bt_restore_err = Some(e);
                }
                Err(e) => {
                    st.log(format!("[无线一体开关 错误] 恢复原厂蓝牙任务异常: {e}"));
                    bt_restore_err = Some(e.to_string());
                }
            }
        }
        st.refresh_wireless_or_all();
        write_heartbeat_and_statusbar(&st);
        if let Some(err) = bt_restore_err {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(serde_json::json!({
                    "ok": false,
                    "wireless_enabled": false,
                    "error": format!("无线已关闭，但恢复原厂蓝牙异常: {err}")
                })),
            );
        }
        (
            StatusCode::OK,
            Json(serde_json::json!({
                "ok": true,
                "wireless_enabled": false,
                "message": "已关闭无线 CarPlay 并恢复原厂蓝牙（手套箱有线直连仍可用）"
            })),
        )
    }
}

async fn api_bt_scan(State(st): State<Arc<AppState>>) -> impl IntoResponse {
    match st.bt.trigger_scan(12).await {
        Ok(()) => (StatusCode::OK, Json(serde_json::json!({"ok": true}))),
        Err(e) => (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": e}))),
    }
}

#[derive(Deserialize)]
struct BtMacReq {
    address: String,
}

async fn api_bt_pair(State(st): State<Arc<AppState>>, Json(req): Json<BtMacReq>) -> impl IntoResponse {
    match st.bt.pair_device(&req.address).await {
        Ok(()) => {
            {
                let mut p = st.prefs.write();
                p.iphone_bt_mac = req.address.clone();
                p.save(&st.prefs_path);
            }
            st.log(format!("[无线蓝牙] 已配对并绑定 iPhone {}", req.address));
            st.restart_supervisors();
            (StatusCode::OK, Json(serde_json::json!({"ok": true})))
        }
        Err(e) => (StatusCode::BAD_REQUEST, Json(serde_json::json!({"ok": false, "error": e}))),
    }
}

async fn ws_handler(ws: WebSocketUpgrade, State(st): State<Arc<AppState>>) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_ws(socket, st))
}

#[derive(Deserialize)]
struct WsTouchContact {
    slot: i32,
    state: String,
    x: f64,
    y: f64,
}

#[derive(Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
enum WsClientMsg {
    Touch { contacts: Vec<WsTouchContact> },
    NightMode { dark: bool },
    Key { action: String },
    RequestKeyframe,
    Viewport {
        #[allow(dead_code)]
        width: u32,
        #[allow(dead_code)]
        height: u32,
        fps: Option<u32>,
        width_mm: Option<u32>,
        #[serde(default)]
        #[allow(dead_code)]
        renegotiate: Option<bool>,
    },
}

fn dispatch_key_action(st: &AppState, action: &str) {
    let Some(lnk) = st.active_link.read().clone() else { return };
    let ctrl = lnk.control();
    match action {
        "home" => ctrl.knob(KnobInput { home: true, ..Default::default() }, true),
        "back" => ctrl.knob(KnobInput { back: true, ..Default::default() }, true),
        "select" | "knob_select" => ctrl.knob(KnobInput { select: true, ..Default::default() }, true),
        "knob_left" => ctrl.knob(KnobInput { wheel: -1, ..Default::default() }, true),
        "knob_right" => ctrl.knob(KnobInput { wheel: 1, ..Default::default() }, true),
        "siri" => ctrl.voice_assistant(),
        "play" | "pause" | "play_pause" => ctrl.media(MediaKey::PlayPause),
        "next" | "seek_forward" => ctrl.media(MediaKey::Next),
        "prev" | "seek_backward" => ctrl.media(MediaKey::Previous),
        _ => {}
    }
}

async fn handle_ws(socket: WebSocket, st: Arc<AppState>) {
    let (mut sender, mut receiver) = socket.split();
    let mut v_rx = st.sink.subscribe();
    let mut a_rx = st.sink.subscribe_audio();

    // Immediately send current codec config + current duck state + cached IDR frame and ask iPhone for fresh IDR
    let _ = sender.send(Message::Binary(st.sink.codec_packet())).await;
    let _ = sender.send(Message::Binary(st.sink.current_duck_packet())).await;
    if let Some(idr) = st.sink.cached_idr_packet() {
        let _ = sender.send(Message::Binary(idr)).await;
    }
    st.sink.request_keyframe();

    let sink_tx = st.sink.clone();
    let send_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                biased;
                res = a_rx.recv() => {
                    match res {
                        Ok(pkt) => {
                            if sender.send(Message::Binary(pkt)).await.is_err() {
                                break;
                            }
                        }
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                            if sender
                                .send(Message::Binary(sink_tx.current_duck_packet()))
                                .await
                                .is_err()
                            {
                                break;
                            }
                            continue;
                        }
                        Err(_) => break,
                    }
                }
                res = v_rx.recv() => {
                    match res {
                        Ok(pkt) => {
                            if sender.send(Message::Binary(pkt)).await.is_err() {
                                break;
                            }
                        }
                        Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                            sink_tx.request_keyframe();
                            continue;
                        }
                        Err(_) => break,
                    }
                }
            }
        }
    });

    // Chromium may disconnect before sending pointerup; release held touch points only on the same link.
    let mut held: Option<(std::sync::Weak<dyn PhoneLink>, Vec<TouchPoint>)> = None;
    while let Some(Ok(msg)) = receiver.next().await {
        if let Message::Text(txt) = msg {
            if st.lan_relay.status().active {
                st.lan_relay.send_control_json(txt.to_string());
                continue;
            }
            if let Ok(parsed) = serde_json::from_str::<WsClientMsg>(&txt) {
                match parsed {
                    WsClientMsg::Touch { contacts } => {
                        if let Some(lnk) = st.active_link.read().clone() {
                            let pts: Vec<TouchPoint> = contacts
                                .into_iter()
                                .map(|c| TouchPoint {
                                    id: c.slot,
                                    x: c.x.clamp(0.0, 1.0),
                                    y: c.y.clamp(0.0, 1.0),
                                    down: c.state != "up",
                                })
                                .collect();
                            if !pts.is_empty() {
                                lnk.control().touch(&pts);
                                held = pts.iter().any(|p| p.down).then(|| (Arc::downgrade(&lnk), pts));
                            }
                        }
                    }
                    WsClientMsg::NightMode { dark } => {
                        st.night_mode.store(dark, Ordering::Release);
                        if let Some(lnk) = st.active_link.read().clone() {
                            let _ = lnk.night_mode(dark);
                        }
                    }
                    WsClientMsg::Key { action } => dispatch_key_action(&st, &action),
                    WsClientMsg::RequestKeyframe => st.sink.request_keyframe(),
                    WsClientMsg::Viewport {
                        fps,
                        width_mm,
                        ..
                    } => {
                        if fps.is_some() || width_mm.is_some() {
                            let mut p = st.prefs.write();
                            let mut changed = false;
                            if let Some(f) = fps {
                                if f != p.fps {
                                    p.fps = f;
                                    changed = true;
                                }
                            }
                            if let Some(m) = width_mm {
                                if m != p.width_mm {
                                    p.width_mm = m;
                                    changed = true;
                                }
                            }
                            if changed {
                                p.save(&st.prefs_path);
                            }
                        }
                    }
                }
            }
        }
    }

    if let Some((owner, mut pts)) = held {
        if let Some(link) = owner.upgrade() {
            let same = st
                .active_link
                .read()
                .as_ref()
                .is_some_and(|active| Arc::ptr_eq(&link, active));
            if same {
                pts.retain(|p| p.down);
                for point in &mut pts {
                    point.down = false;
                }
                if !pts.is_empty() {
                    link.control().touch(&pts);
                }
            }
        }
    }
    send_task.abort();
}

// Custom tower/hyper connector adapter feeding multi-netns accepted streams into axum Router
async fn serve_multi_netns(app: Router, mut rx: mpsc::Receiver<(tokio::net::TcpStream, SocketAddr)>) {
    use hyper_util::rt::{TokioExecutor, TokioIo};
    use hyper_util::server::conn::auto::Builder;
    use tower::Service as _;

    while let Some((stream, _peer)) = rx.recv().await {
        let tower_service = app.clone();
        tokio::spawn(async move {
            let io = TokioIo::new(stream);
            let hyper_svc = hyper::service::service_fn(move |req: hyper::Request<hyper::body::Incoming>| {
                let mut svc = tower_service.clone();
                async move { svc.call(req).await }
            });
            let _ = Builder::new(TokioExecutor::new())
                .serve_connection_with_upgrades(io, hyper_svc)
                .await;
        });
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--version" || a == "-V") {
        println!("{VERSION}");
        return;
    }
    if args.iter().any(|a| a == "--self-test") {
        match run_cli_selftest() {
            Ok(msg) => {
                println!("{msg}");
                std::process::exit(0);
            }
            Err(err) => {
                eprintln!("CARPLAY_SELFTEST_FAIL: {err}");
                std::process::exit(1);
            }
        }
    }

    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::try_from_default_env().unwrap_or_else(|_| "info".into()))
        .init();

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("build tokio runtime");

    rt.block_on(async_main());
}

async fn async_main() {
    let data_dir = PathBuf::from(std::env::var("CARPLAY_DATA_DIR").unwrap_or_else(|_| DATA_DIR.to_owned()));
    let _ = fs::create_dir_all(&data_dir);
    let prefs_path = data_dir.join("prefs.json");
    let prefs = CarPlayPrefs::load(&prefs_path);
    let mfi = MfiStore::new(data_dir.join("offline-mfi"));

    // Auto-scan USB drives at startup if no MFi identity is imported yet
    if !mfi.status().ready {
        let _ = mfi.scan_usb_and_import();
    }

    let identity = load_or_create_airplay_identity(&data_dir.join("airplay_identity.json"));
    let host_ids_path = data_dir.join("lockdown_host_ids.json");
    let host_ids = RwLock::new(load_or_create_host_ids(&host_ids_path));
    let pairings = load_or_create_pairing_store(data_dir.join("airplay_pairings.json"));
    let netns_status = Arc::new(RwLock::new(NetnsStatus::default()));
    let bt = TeslaBluezBluetooth::new(tokio::runtime::Handle::current());
    let logs_buf = Arc::new(Mutex::new(VecDeque::with_capacity(80)));
    let car_ap_logs = logs_buf.clone();
    let car_ap = CarSoftApManager::new(
        tokio::runtime::Handle::current(),
        Arc::new(move |msg: String| {
            let ts = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_secs() % 86400)
                .unwrap_or(0);
            let hh = ts / 3600;
            let mm = (ts % 3600) / 60;
            let ss = ts % 60;
            let line = format!("[{hh:02}:{mm:02}:{ss:02}] {msg}");
            tracing::info!("{line}");
            let mut q = car_ap_logs.lock();
            if q.len() >= 80 {
                q.pop_front();
            }
            q.push_back(line);
        }),
    );

    let state = Arc::new(AppState {
        data_dir,
        prefs_path,
        prefs: RwLock::new(prefs),
        mfi: mfi.clone(),
        sink: WebCodecsMediaSink::new(),
        active_link: Arc::new(RwLock::new(None)),
        connected_transport: RwLock::new("none".to_owned()),
        phase: RwLock::new(("BOOTING".to_owned(), "PlaidBox CarPlay 引擎初始化中...".to_owned())),
        logs: logs_buf,
        netns_status: netns_status.clone(),
        bt,
        car_ap,
        lan_relay: UpstreamRelay::new(),
        selftest: LiveSelfTest::new(),
        supervisors: Mutex::new(RunningSupervisors::empty()),
        identity,
        pairings,
        host_ids_path,
        host_ids,
        last_iphone: Arc::new(Mutex::new(None)),
        last_wlan_ip: Mutex::new(None),
        night_mode: AtomicBool::new(true),
        wireless_toggling: AtomicBool::new(false),
    });

    // Hot-reload supervisors whenever MFi certificates are imported/updated
    let st_weak = Arc::downgrade(&state);
    mfi.set_on_reload(Arc::new(move || {
        if let Some(st) = st_weak.upgrade() {
            st.restart_supervisors();
        }
    }));

    state.log(format!(
        "PlaidBox carplay-d v{VERSION} 启动 (pid={} port=:{CARPLAY_PORT})",
        std::process::id()
    ));
    // Ensure glovebox USB port is powered on at startup (non-blocking)
    std::thread::spawn(|| {
        if Path::new("/var/etc/usb_power_disabled").exists() {
            let _ = fs::remove_file("/var/etc/usb_power_disabled");
        }
        if Path::new("/usr/bin/usb-power").exists() {
            let _ = run_usb_power_bounded("on", Duration::from_secs(2));
            let _ = run_usb_power_bounded("boost", Duration::from_secs(2));
        }
    });
    // Restore user's native BlueZ zero-dongle mode after reboot if persisted in prefs.json
    if state.prefs.read().native_bluez_mode {
        let probe_boot = probe_tesla_wireless();
        if probe_boot.native_bluez_supported && !probe_boot.native_bluez_active {
            state.log("[原车蓝牙] 检测到已开启「原车蓝牙零外设无线模式」，启动时自动恢复内置 BlueZ...");
            match tokio::task::spawn_blocking(|| set_native_bluez_mode(true)).await {
                Ok(Ok(msg)) => state.log(format!("[原车蓝牙] {msg}")),
                Ok(Err(e)) => state.log(format!("[原车蓝牙] 自动恢复失败: {e}")),
                Err(e) => state.log(format!("[原车蓝牙] 自动恢复异常: {e}")),
            }
        }
    }
    state.restart_supervisors();
    write_heartbeat_and_statusbar(&state);

    // Heartbeat, statusbar capsule & dynamic Wi-Fi hotspot / native BlueZ watcher loop
    let st_hb = state.clone();
    tokio::spawn(async move {
        let mut last_native_bt_retry: Option<Instant> = None;
        let mut last_car_ap_retry: Option<Instant> = None;
        loop {
            tokio::time::sleep(Duration::from_secs(3)).await;
            write_heartbeat_and_statusbar(&st_hb);
            let (mode, want_native_bt, want_car_ap, ap_ssid, ap_pass) = {
                let p = st_hb.prefs.read();
                (
                    p.mode.clone(),
                    p.native_bluez_mode,
                    p.car_softap_enabled,
                    p.car_softap_ssid.clone(),
                    p.car_softap_passphrase.clone(),
                )
            };
            let cur_transport = st_hb.connected_transport.read().clone();
            if is_native_bt_switching() || st_hb.wireless_toggling.load(Ordering::Acquire) {
                continue;
            }
            if (mode == "auto" || mode == "wireless")
                && st_hb.mfi.status().ready
                && !st_hb.selftest.is_running()
                && cur_transport == "none"
            {
                let probe_now = probe_tesla_wireless();
                if want_car_ap && is_softap_supported() && !st_hb.car_ap.status().active {
                    let due = last_car_ap_retry
                        .map(|t| t.elapsed() >= Duration::from_secs(8))
                        .unwrap_or(true);
                    if due {
                        last_car_ap_retry = Some(Instant::now());
                        let mgr = st_hb.car_ap.clone();
                        match tokio::task::spawn_blocking(move || mgr.ensure_started(&ap_ssid, &ap_pass)).await {
                            Ok(Ok(ap_st)) => {
                                st_hb.log(format!(
                                    "[车载热点] 已自动恢复车机 {} 专属热点 {} (Ch {} · {})",
                                    ap_st.band, ap_st.ssid, ap_st.channel, ap_st.ipv4
                                ));
                                st_hb.restart_wireless_only();
                                continue;
                            }
                            Ok(Err(e)) => {
                                st_hb.log(format!("[车载热点] 自动拉起失败（8 秒后重试）: {e}"));
                            }
                            Err(_) => {}
                        }
                    }
                }
                if want_native_bt && probe_now.native_bluez_supported && !probe_now.native_bluez_active {
                    let due = last_native_bt_retry
                        .map(|t| t.elapsed() >= Duration::from_secs(60))
                        .unwrap_or(true);
                    if due {
                        last_native_bt_retry = Some(Instant::now());
                        st_hb.log("[原车蓝牙] 检测到原车蓝牙退出 BlueZ 模式，正在自动恢复零外设无线通道...");
                        if let Ok(Ok(msg)) = tokio::task::spawn_blocking(|| set_native_bluez_mode(true)).await {
                            st_hb.log(format!("[原车蓝牙] {msg}"));
                            st_hb.restart_wireless_only();
                            continue;
                        }
                    }
                }
                if !probe_now.usb_bt_dongles.is_empty() && probe_now.hci_adapters.is_empty() && probe_now.vhci_available {
                    st_hb.log(format!(
                        "[无线蓝牙] 自动检测到免驱 USB 蓝牙接收器 ({})，正在通过 /dev/vhci 启动隔离 BlueZ...",
                        probe_now.usb_bt_dongles.join(",")
                    ));
                    if let Ok(Ok(msg)) = tokio::task::spawn_blocking(|| ensure_isolated_bluez(None)).await {
                        st_hb.log(format!("[无线蓝牙] {msg}"));
                        st_hb.restart_wireless_only();
                        continue;
                    }
                }
                let car_ap_active = st_hb.car_ap.status().active;
                let need_start_bt_wireless = probe_now.bluez_dbus_ready
                    && (car_ap_active || probe_now.wlan_ssid.is_some() || !st_hb.prefs.read().wifi_ssid.trim().is_empty())
                    && !st_hb.supervisors.lock().has_wireless_bt();
                if need_start_bt_wireless {
                    st_hb.log("[无线] 检测到 BlueZ 蓝牙与热点均已就绪，自动启动无线 CarPlay 引导...");
                    st_hb.restart_wireless_only();
                    continue;
                }
                if !car_ap_active {
                    let (_, cur_ip) = bt_tesla::detect_wlan_interface();
                    let changed = {
                        let prev = st_hb.last_wlan_ip.lock();
                        *prev != cur_ip
                    };
                    if changed {
                        st_hb.log(format!(
                            "[无线] 检测到车机 Wi-Fi 地址变更为 {}，自动重绑无线 AirPlay 与 Bonjour（不影响有线 USB）...",
                            cur_ip.as_deref().unwrap_or("未连接")
                        ));
                        st_hb.restart_wireless_only();
                    }
                }
            }
        }
    });

    let app = Router::new()
        .route("/ws", get(ws_handler))
        .route("/api/status", get(api_status))
        .route("/api/usb/recover", post(api_usb_recover))
        .route("/api/mfi/status", get(api_mfi_status))
        .route("/api/mfi/scan-usb", post(api_mfi_scan_usb))
        .route("/api/mfi/upload", post(api_mfi_upload))
        .route("/api/mfi/fs-list", get(api_mfi_fs_list))
        .route("/api/mfi/import-paths", post(api_mfi_import_paths))
        .route("/api/mfi/qr-portal", post(api_mfi_qr_portal))
        .route("/api/prefs", post(api_prefs_update))
        .route("/api/control", post(api_control))
        .route("/api/selftest/start", post(api_selftest_start))
        .route("/api/selftest/stop", post(api_selftest_stop))
        .route("/api/bt/status", get(api_bt_status))
        .route("/api/bt/enable", post(api_bt_enable))
        .route("/api/bt/native-mode", post(api_bt_native_mode))
        .route("/api/wifi/softap", post(api_wifi_softap))
        .route("/api/wireless/toggle", post(api_wireless_toggle))
        .route("/api/bt/scan", post(api_bt_scan))
        .route("/api/bt/pair", post(api_bt_pair))
        .layer(axum::middleware::from_fn(cors_middleware))
        .with_state(state.clone());

    let (tx, rx) = mpsc::channel(256);
    if let Err(e) = spawn_multi_netns_acceptor(CARPLAY_PORT, tx, netns_status) {
        eprintln!("[carplay-d] FATAL bind 127.0.0.1:{CARPLAY_PORT}: {e}");
        std::process::exit(1);
    }

    tokio::select! {
        _ = serve_multi_netns(app, rx) => {}
        _ = tokio::signal::ctrl_c() => {}
    }
    state.mfi.stop_qr_portal();
    set_wireless_firewall(false);
    state.selftest.stop();
    state.lan_relay.stop();
    state.supervisors.lock().stop_all();
    state.car_ap.stop();
    let _ = fs::remove_file(STATUSBAR_FILE);
}

fn attach_cors_headers(resp: &mut axum::response::Response) {
    use axum::http::header::{
        ACCESS_CONTROL_ALLOW_HEADERS, ACCESS_CONTROL_ALLOW_METHODS, ACCESS_CONTROL_ALLOW_ORIGIN,
        ACCESS_CONTROL_MAX_AGE, HeaderName, HeaderValue,
    };
    let h = resp.headers_mut();
    h.insert(ACCESS_CONTROL_ALLOW_ORIGIN, HeaderValue::from_static("*"));
    h.insert(ACCESS_CONTROL_ALLOW_METHODS, HeaderValue::from_static("GET, POST, OPTIONS"));
    h.insert(
        ACCESS_CONTROL_ALLOW_HEADERS,
        HeaderValue::from_static("Content-Type, Authorization, X-Requested-With"),
    );
    h.insert(
        HeaderName::from_static("access-control-allow-private-network"),
        HeaderValue::from_static("true"),
    );
    h.insert(ACCESS_CONTROL_MAX_AGE, HeaderValue::from_static("86400"));
}

async fn cors_middleware(req: Request, next: Next) -> axum::response::Response {
    if req.method() == Method::OPTIONS {
        let mut resp = StatusCode::NO_CONTENT.into_response();
        attach_cors_headers(&mut resp);
        return resp;
    }
    let mut resp = next.run(req).await;
    attach_cors_headers(&mut resp);
    resp
}
