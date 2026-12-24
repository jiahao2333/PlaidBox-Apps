//! Tesla INFOZ Shared mDNS & Kernel-Bypass Raw Multicast mDNS Engine (`mdns_tesla.rs`)
//!
//! Why this exists:
//! On real Chinese Tesla vehicles (`is-china-car`), host-netns `/opt/tesla-wmpf/bin/node`
//! binds UDP `0.0.0.0:5353` and `[::]:5353` with `SO_REUSEADDR=1` and **`SO_REUSEPORT=0`**.
//! On Linux 5.4+, once any UDP socket occupies `:5353` without `SO_REUSEPORT`, every normal
//! `AF_INET`/`AF_INET6` `bind(:5353)` fails with `EADDRINUSE (os error 98)` regardless of UID.
//!
//! `TeslaSharedMdns` tries `cars_platform::mdns()` (`MdnsSd`) with `ThreadEuidGuard` first.
//! Whenever port 5353 returns `Address in use` / `os error 98`, it transparently switches to
//! `RawPacketMdns`, which needs ZERO `bind(:5353)`:
//!   - Ephemeral-port (`:0`) UDP sockets join `224.0.0.251` and `ff02::fb` so the kernel sends
//!     IGMP/MLD joins and programs the Wi-Fi NIC multicast MAC filter without touching port 5353.
//!   - `AF_PACKET, SOCK_DGRAM` bound to the interface with a 15-instruction kernel cBPF filter
//!     receives only IPv4/IPv6 UDP dst port 5353 packets.
//!   - `AF_INET`/`AF_INET6` `SOCK_RAW, IPPROTO_UDP` transmits RFC 6762-compliant mDNS packets
//!     with genuine UDP source port `5353` -> `224.0.0.251:5353` / `[ff02::fb]:5353`.

use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::fs;
use std::io;
use std::mem;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr};
use std::os::fd::RawFd;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use cars_core::Closeable;
use cars_platform::{Mdns, MdnsEvent, MdnsService};
use parking_lot::Mutex;

const MDNS_PORT: u16 = 5353;
const MDNS_V4: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);
const MDNS_V6: Ipv6Addr = Ipv6Addr::new(0xff02, 0, 0, 0, 0, 0, 0, 0x00fb);
const DNS_TYPE_A: u16 = 1;
const DNS_TYPE_PTR: u16 = 12;
const DNS_TYPE_TXT: u16 = 16;
const DNS_TYPE_AAAA: u16 = 28;
const DNS_TYPE_SRV: u16 = 33;
const DNS_TYPE_ANY: u16 = 255;
const DNS_CLASS_IN: u16 = 1;
const DNS_CLASS_IN_FLUSH: u16 = 0x8001;
const DEFAULT_TTL: u32 = 120;

static MDNS_BIND_LOCK: Mutex<()> = Mutex::new(());

fn find_udp_port_owner_uid(port: u16) -> Option<u32> {
    let hex_suffix = format!(":{port:04X}");
    for path in ["/proc/net/udp", "/proc/net/udp6"] {
        let Ok(content) = fs::read_to_string(path) else {
            continue;
        };
        for line in content.lines().skip(1) {
            let cols: Vec<&str> = line.split_whitespace().collect();
            if cols.len() <= 7 {
                continue;
            }
            if cols[1].to_ascii_uppercase().ends_with(&hex_suffix)
                && let Ok(uid) = cols[7].parse::<u32>()
                && uid > 0
            {
                return Some(uid);
            }
        }
    }
    None
}

struct ThreadEuidGuard {
    switched: bool,
}

impl ThreadEuidGuard {
    fn enter_for_udp_port(port: u16) -> Self {
        let is_root = unsafe { libc::geteuid() == 0 };
        if !is_root {
            return Self { switched: false };
        }
        if let Some(uid) = find_udp_port_owner_uid(port) {
            let r = unsafe { libc::syscall(libc::SYS_setresuid, -1i32, uid as libc::uid_t, -1i32) };
            if r == 0 {
                return Self { switched: true };
            }
        }
        Self { switched: false }
    }
}

impl Drop for ThreadEuidGuard {
    fn drop(&mut self) {
        if self.switched {
            unsafe {
                let _ = libc::syscall(libc::SYS_setresuid, -1i32, 0 as libc::uid_t, -1i32);
            }
        }
    }
}

fn is_port_5353_conflict(err: &io::Error) -> bool {
    if err.kind() == io::ErrorKind::AddrInUse {
        return true;
    }
    let msg = err.to_string();
    msg.contains("Address in use")
        || msg.contains("os error 98")
        || msg.contains("no mDNS socket")
        || msg.contains("5353")
}

pub struct TeslaSharedMdns {
    inner: Option<Arc<dyn Mdns>>,
    force_raw_iface: Option<String>,
}

impl TeslaSharedMdns {
    pub fn open() -> io::Result<Arc<dyn Mdns>> {
        let inner = cars_platform::mdns().ok();
        Ok(Arc::new(Self {
            inner,
            force_raw_iface: None,
        }))
    }

    pub fn open_raw_on_iface(iface: impl Into<String>) -> Arc<dyn Mdns> {
        Arc::new(Self {
            inner: None,
            force_raw_iface: Some(iface.into()),
        })
    }
}

impl Mdns for TeslaSharedMdns {
    fn advertise(&self, service: &MdnsService) -> io::Result<Box<dyn Closeable>> {
        if let Some(iface) = &self.force_raw_iface {
            return RawPacketMdns::advertise(service, Some(iface.as_str()));
        }
        if let Some(inner) = &self.inner {
            let attempt = {
                let _lock = MDNS_BIND_LOCK.lock();
                let _euid = ThreadEuidGuard::enter_for_udp_port(MDNS_PORT);
                inner.advertise(service)
            };
            match attempt {
                Ok(c) => return Ok(c),
                Err(e) if is_port_5353_conflict(&e) => {
                    tracing::info!("[mdns] port 5353 occupied ({e}); activating kernel-bypass RawPacketMdns advertiser");
                }
                Err(e) => return Err(e),
            }
        }
        RawPacketMdns::advertise(service, None)
    }

    fn browse(
        &self,
        service_type: &str,
        on_event: Arc<dyn Fn(MdnsEvent) + Send + Sync>,
    ) -> io::Result<Box<dyn Closeable>> {
        if let Some(iface) = &self.force_raw_iface {
            return RawPacketMdns::browse(service_type, on_event, Some(iface.as_str()));
        }
        if let Some(inner) = &self.inner {
            let attempt = {
                let _lock = MDNS_BIND_LOCK.lock();
                let _euid = ThreadEuidGuard::enter_for_udp_port(MDNS_PORT);
                inner.browse(service_type, on_event.clone())
            };
            match attempt {
                Ok(c) => return Ok(c),
                Err(e) if is_port_5353_conflict(&e) => {
                    tracing::info!("[mdns] port 5353 occupied ({e}); activating kernel-bypass RawPacketMdns browser");
                }
                Err(e) => return Err(e),
            }
        }
        RawPacketMdns::browse(service_type, on_event, None)
    }
}

// ---------------- RawPacketMdns (Zero UDP-5353 Bind) ----------------

#[derive(Clone, Debug)]
struct IfaceTarget {
    name: String,
    index: u32,
    ipv4: Option<Ipv4Addr>,
    ipv6: Option<Ipv6Addr>,
}

fn if_nametoindex_checked(name: &str) -> io::Result<u32> {
    let cname = CString::new(name).map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "bad iface name"))?;
    let idx = unsafe { libc::if_nametoindex(cname.as_ptr()) };
    if idx == 0 {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            format!("interface {name} not found"),
        ));
    }
    Ok(idx)
}

fn resolve_target_iface(preferred_iface: Option<&str>, addrs: &[IpAddr]) -> io::Result<IfaceTarget> {
    let all = if_addrs::get_if_addrs().unwrap_or_default();

    let pick_name = if let Some(p) = preferred_iface {
        Some(p.to_owned())
    } else if !addrs.is_empty() {
        all.iter()
            .find(|ifa| addrs.contains(&ifa.addr.ip()))
            .map(|ifa| ifa.name.clone())
    } else {
        let (wlan_if, _) = crate::bt_tesla::detect_wlan_interface();
        wlan_if.or_else(|| {
            all.iter()
                .find(|ifa| ifa.name.starts_with("wlan") && !ifa.is_loopback())
                .map(|ifa| ifa.name.clone())
        })
    };

    let name = pick_name.unwrap_or_else(|| "lo".to_owned());
    let index = if_nametoindex_checked(&name)?;
    let mut ipv4 = addrs.iter().find_map(|a| match a {
        IpAddr::V4(v4) => Some(*v4),
        IpAddr::V6(_) => None,
    });
    let mut ipv6 = addrs.iter().find_map(|a| match a {
        IpAddr::V6(v6) => Some(*v6),
        IpAddr::V4(_) => None,
    });

    for ifa in &all {
        if ifa.name != name {
            continue;
        }
        match ifa.addr.ip() {
            IpAddr::V4(v4) if ipv4.is_none() => ipv4 = Some(v4),
            IpAddr::V6(v6) if ipv6.is_none() => ipv6 = Some(v6),
            _ => {}
        }
    }

    Ok(IfaceTarget {
        name,
        index,
        ipv4,
        ipv6,
    })
}

struct OwnedFd(RawFd);

impl Drop for OwnedFd {
    fn drop(&mut self) {
        if self.0 >= 0 {
            unsafe {
                libc::close(self.0);
            }
            self.0 = -1;
        }
    }
}

struct RawMdnsTransport {
    target: IfaceTarget,
    rx_fd: OwnedFd,
    tx_v4: Option<OwnedFd>,
    tx_v6: Option<OwnedFd>,
    _mcast_v4: Option<OwnedFd>,
    _mcast_v6: Option<OwnedFd>,
}

fn bind_socket_to_iface(fd: RawFd, name: &str) {
    if name == "lo" || name.is_empty() {
        return;
    }
    if let Ok(cname) = CString::new(name) {
        unsafe {
            let _ = libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_BINDTODEVICE,
                cname.as_ptr().cast::<libc::c_void>(),
                cname.as_bytes_with_nul().len() as libc::socklen_t,
            );
        }
    }
}

impl RawMdnsTransport {
    fn open(target: IfaceTarget) -> io::Result<Self> {
        // 1. Ephemeral UDP sockets to hold IGMP/MLD multicast group memberships on the target NIC
        let mcast_v4 = target.ipv4.and_then(|v4| {
            let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0) };
            if fd < 0 {
                return None;
            }
            let owned = OwnedFd(fd);
            bind_socket_to_iface(fd, &target.name);
            let mut sin: libc::sockaddr_in = unsafe { mem::zeroed() };
            sin.sin_family = libc::AF_INET as libc::sa_family_t;
            sin.sin_port = 0;
            sin.sin_addr.s_addr = 0;
            let _ = unsafe {
                libc::bind(
                    fd,
                    (&raw const sin).cast::<libc::sockaddr>(),
                    mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
                )
            };
            let mreqn = libc::ip_mreqn {
                imr_multiaddr: libc::in_addr {
                    s_addr: u32::from_ne_bytes(MDNS_V4.octets()),
                },
                imr_address: libc::in_addr {
                    s_addr: u32::from_ne_bytes(v4.octets()),
                },
                imr_ifindex: target.index as libc::c_int,
            };
            let _ = unsafe {
                libc::setsockopt(
                    fd,
                    libc::IPPROTO_IP,
                    libc::IP_ADD_MEMBERSHIP,
                    (&raw const mreqn).cast::<libc::c_void>(),
                    mem::size_of::<libc::ip_mreqn>() as libc::socklen_t,
                )
            };
            Some(owned)
        });

        let mcast_v6 = target.ipv6.and_then(|_| {
            let fd = unsafe { libc::socket(libc::AF_INET6, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0) };
            if fd < 0 {
                return None;
            }
            let owned = OwnedFd(fd);
            bind_socket_to_iface(fd, &target.name);
            let mut sin6: libc::sockaddr_in6 = unsafe { mem::zeroed() };
            sin6.sin6_family = libc::AF_INET6 as libc::sa_family_t;
            let _ = unsafe {
                libc::bind(
                    fd,
                    (&raw const sin6).cast::<libc::sockaddr>(),
                    mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
                )
            };
            let mreq6 = libc::ipv6_mreq {
                ipv6mr_multiaddr: libc::in6_addr {
                    s6_addr: MDNS_V6.octets(),
                },
                ipv6mr_interface: target.index,
            };
            let _ = unsafe {
                libc::setsockopt(
                    fd,
                    libc::IPPROTO_IPV6,
                    libc::IPV6_ADD_MEMBERSHIP,
                    (&raw const mreq6).cast::<libc::c_void>(),
                    mem::size_of::<libc::ipv6_mreq>() as libc::socklen_t,
                )
            };
            Some(owned)
        });

        // 2. AF_PACKET SOCK_DGRAM bound to target.index with kernel cBPF filter for UDP dst port 5353
        let eth_p_all = (libc::ETH_P_ALL as u16).to_be() as libc::c_int;
        let rx_raw = unsafe { libc::socket(libc::AF_PACKET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, eth_p_all) };
        if rx_raw < 0 {
            return Err(io::Error::last_os_error());
        }
        let rx_fd = OwnedFd(rx_raw);

        // 15-instruction classic BPF filter matching L3 IPv4 UDP dst=5353 or IPv6 UDP dst=5353
        let filter: [libc::sock_filter; 15] = [
            libc::sock_filter { code: 0x30, jt: 0, jf: 0, k: 0 },      // 0: ldb [0]
            libc::sock_filter { code: 0x54, jt: 0, jf: 0, k: 0xf0 },   // 1: and #0xf0
            libc::sock_filter { code: 0x15, jt: 0, jf: 5, k: 0x40 },   // 2: jeq #0x40 -> 3, else 8
            libc::sock_filter { code: 0x30, jt: 0, jf: 0, k: 9 },      // 3: ldb [9] (IPv4 proto)
            libc::sock_filter { code: 0x15, jt: 0, jf: 9, k: 17 },     // 4: jeq #17 -> 5, else 14
            libc::sock_filter { code: 0xb1, jt: 0, jf: 0, k: 0 },      // 5: ldxb 4*([0]&0xf)
            libc::sock_filter { code: 0x48, jt: 0, jf: 0, k: 2 },      // 6: ldh [x+2] (UDP dport)
            libc::sock_filter { code: 0x15, jt: 5, jf: 6, k: 5353 },   // 7: jeq #5353 -> 13, else 14
            libc::sock_filter { code: 0x15, jt: 0, jf: 5, k: 0x60 },   // 8: jeq #0x60 -> 9, else 14
            libc::sock_filter { code: 0x30, jt: 0, jf: 0, k: 6 },      // 9: ldb [6] (IPv6 nexthdr)
            libc::sock_filter { code: 0x15, jt: 0, jf: 3, k: 17 },     // 10: jeq #17 -> 11, else 14
            libc::sock_filter { code: 0x28, jt: 0, jf: 0, k: 42 },     // 11: ldh [42] (UDP dport)
            libc::sock_filter { code: 0x15, jt: 0, jf: 1, k: 5353 },   // 12: jeq #5353 -> 13, else 14
            libc::sock_filter { code: 0x06, jt: 0, jf: 0, k: 65535 },  // 13: ret #65535
            libc::sock_filter { code: 0x06, jt: 0, jf: 0, k: 0 },      // 14: ret #0
        ];
        let fprog = libc::sock_fprog {
            len: filter.len() as u16,
            filter: filter.as_ptr().cast_mut(),
        };
        let _ = unsafe {
            libc::setsockopt(
                rx_fd.0,
                libc::SOL_SOCKET,
                libc::SO_ATTACH_FILTER,
                (&raw const fprog).cast::<libc::c_void>(),
                mem::size_of::<libc::sock_fprog>() as libc::socklen_t,
            )
        };

        let tv = libc::timeval {
            tv_sec: 0,
            tv_usec: 150_000,
        };
        let _ = unsafe {
            libc::setsockopt(
                rx_fd.0,
                libc::SOL_SOCKET,
                libc::SO_RCVTIMEO,
                (&raw const tv).cast::<libc::c_void>(),
                mem::size_of::<libc::timeval>() as libc::socklen_t,
            )
        };

        let mut sll: libc::sockaddr_ll = unsafe { mem::zeroed() };
        sll.sll_family = libc::AF_PACKET as u16;
        sll.sll_protocol = (libc::ETH_P_ALL as u16).to_be();
        sll.sll_ifindex = target.index as libc::c_int;
        let bind_rc = unsafe {
            libc::bind(
                rx_fd.0,
                (&raw const sll).cast::<libc::sockaddr>(),
                mem::size_of::<libc::sockaddr_ll>() as libc::socklen_t,
            )
        };
        if bind_rc < 0 {
            return Err(io::Error::last_os_error());
        }

        // 3. Raw IPPROTO_UDP TX sockets (genuine UDP source port 5353 without bind(:5353))
        let tx_v4 = target.ipv4.and_then(|v4| {
            let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_RAW | libc::SOCK_CLOEXEC, libc::IPPROTO_UDP) };
            if fd < 0 {
                return None;
            }
            let owned = OwnedFd(fd);
            bind_socket_to_iface(fd, &target.name);
            let iface_mreqn = libc::ip_mreqn {
                imr_multiaddr: libc::in_addr {
                    s_addr: u32::from_ne_bytes(Ipv4Addr::UNSPECIFIED.octets()),
                },
                imr_address: libc::in_addr {
                    s_addr: u32::from_ne_bytes(v4.octets()),
                },
                imr_ifindex: target.index as libc::c_int,
            };
            let ttl: libc::c_int = 255;
            let loop_en: libc::c_int = 1;
            unsafe {
                let _ = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IP,
                    libc::IP_MULTICAST_IF,
                    (&raw const iface_mreqn).cast::<libc::c_void>(),
                    mem::size_of::<libc::ip_mreqn>() as libc::socklen_t,
                );
                let _ = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IP,
                    libc::IP_MULTICAST_TTL,
                    (&raw const ttl).cast::<libc::c_void>(),
                    mem::size_of::<libc::c_int>() as libc::socklen_t,
                );
                let _ = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IP,
                    libc::IP_MULTICAST_LOOP,
                    (&raw const loop_en).cast::<libc::c_void>(),
                    mem::size_of::<libc::c_int>() as libc::socklen_t,
                );
            }
            Some(owned)
        });

        let tx_v6 = target.ipv6.and_then(|_| {
            let fd = unsafe { libc::socket(libc::AF_INET6, libc::SOCK_RAW | libc::SOCK_CLOEXEC, libc::IPPROTO_UDP) };
            if fd < 0 {
                return None;
            }
            let owned = OwnedFd(fd);
            bind_socket_to_iface(fd, &target.name);
            let ifidx: libc::c_uint = target.index;
            let hops: libc::c_int = 255;
            let loop_en: libc::c_int = 1;
            let csum_off: libc::c_int = 6;
            unsafe {
                let _ = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IPV6,
                    libc::IPV6_MULTICAST_IF,
                    (&raw const ifidx).cast::<libc::c_void>(),
                    mem::size_of::<libc::c_uint>() as libc::socklen_t,
                );
                let _ = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IPV6,
                    libc::IPV6_MULTICAST_HOPS,
                    (&raw const hops).cast::<libc::c_void>(),
                    mem::size_of::<libc::c_int>() as libc::socklen_t,
                );
                let _ = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IPV6,
                    libc::IPV6_MULTICAST_LOOP,
                    (&raw const loop_en).cast::<libc::c_void>(),
                    mem::size_of::<libc::c_int>() as libc::socklen_t,
                );
                let _ = libc::setsockopt(
                    fd,
                    libc::IPPROTO_IPV6,
                    libc::IPV6_CHECKSUM,
                    (&raw const csum_off).cast::<libc::c_void>(),
                    mem::size_of::<libc::c_int>() as libc::socklen_t,
                );
            }
            Some(owned)
        });

        if tx_v4.is_none() && tx_v6.is_none() {
            return Err(io::Error::new(
                io::ErrorKind::AddrNotAvailable,
                format!("RawPacketMdns: no IPv4/IPv6 raw TX socket on {}", target.name),
            ));
        }

        Ok(Self {
            target,
            rx_fd,
            tx_v4,
            tx_v6,
            _mcast_v4: mcast_v4,
            _mcast_v6: mcast_v6,
        })
    }

    fn send_multicast(&self, dns_payload: &[u8]) {
        if let (Some(fd), Some(src_v4)) = (&self.tx_v4, self.target.ipv4) {
            let pkt = build_udp_v4_datagram(src_v4, MDNS_V4, MDNS_PORT, MDNS_PORT, dns_payload);
            let mut dst: libc::sockaddr_in = unsafe { mem::zeroed() };
            dst.sin_family = libc::AF_INET as libc::sa_family_t;
            dst.sin_port = MDNS_PORT.to_be();
            dst.sin_addr.s_addr = u32::from_ne_bytes(MDNS_V4.octets());
            unsafe {
                let _ = libc::sendto(
                    fd.0,
                    pkt.as_ptr().cast::<libc::c_void>(),
                    pkt.len(),
                    0,
                    (&raw const dst).cast::<libc::sockaddr>(),
                    mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
                );
            }
        }
        if let Some(fd) = &self.tx_v6 {
            let udp_len = (8 + dns_payload.len()) as u16;
            let mut pkt = Vec::with_capacity(8 + dns_payload.len());
            pkt.extend_from_slice(&MDNS_PORT.to_be_bytes());
            pkt.extend_from_slice(&MDNS_PORT.to_be_bytes());
            pkt.extend_from_slice(&udp_len.to_be_bytes());
            pkt.extend_from_slice(&0u16.to_be_bytes()); // filled by IPV6_CHECKSUM=6
            pkt.extend_from_slice(dns_payload);

            let mut dst: libc::sockaddr_in6 = unsafe { mem::zeroed() };
            dst.sin6_family = libc::AF_INET6 as libc::sa_family_t;
            dst.sin6_port = 0; // kernel raw IPv6 requires sin6_port=0 for IPPROTO_UDP
            dst.sin6_addr.s6_addr = MDNS_V6.octets();
            dst.sin6_scope_id = self.target.index;
            unsafe {
                let _ = libc::sendto(
                    fd.0,
                    pkt.as_ptr().cast::<libc::c_void>(),
                    pkt.len(),
                    0,
                    (&raw const dst).cast::<libc::sockaddr>(),
                    mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
                );
            }
        }
    }

    fn recv_dns_payload(&self, buf: &mut [u8]) -> Option<Vec<u8>> {
        let n = unsafe { libc::recv(self.rx_fd.0, buf.as_mut_ptr().cast::<libc::c_void>(), buf.len(), 0) };
        if n <= 0 {
            return None;
        }
        let pkt = &buf[..n as usize];
        if pkt.is_empty() {
            return None;
        }
        let version = pkt[0] >> 4;
        if version == 4 {
            if pkt.len() < 28 || pkt[9] != 17 {
                return None;
            }
            let ihl = ((pkt[0] & 0x0f) as usize) * 4;
            if ihl < 20 || pkt.len() < ihl + 8 {
                return None;
            }
            let dport = u16::from_be_bytes([pkt[ihl + 2], pkt[ihl + 3]]);
            let ulen = u16::from_be_bytes([pkt[ihl + 4], pkt[ihl + 5]]) as usize;
            if dport != MDNS_PORT || ulen < 8 || ihl + ulen > pkt.len() {
                return None;
            }
            Some(pkt[ihl + 8..ihl + ulen].to_vec())
        } else if version == 6 {
            if pkt.len() < 48 || pkt[6] != 17 {
                return None;
            }
            let dport = u16::from_be_bytes([pkt[42], pkt[43]]);
            let ulen = u16::from_be_bytes([pkt[44], pkt[45]]) as usize;
            if dport != MDNS_PORT || ulen < 8 || 40 + ulen > pkt.len() {
                return None;
            }
            Some(pkt[48..40 + ulen].to_vec())
        } else {
            None
        }
    }
}

fn build_udp_v4_datagram(src: Ipv4Addr, dst: Ipv4Addr, sport: u16, dport: u16, payload: &[u8]) -> Vec<u8> {
    let udp_len = (8 + payload.len()) as u16;
    let mut pkt = Vec::with_capacity(8 + payload.len());
    pkt.extend_from_slice(&sport.to_be_bytes());
    pkt.extend_from_slice(&dport.to_be_bytes());
    pkt.extend_from_slice(&udp_len.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(payload);

    let mut sum: u32 = 0;
    let so = src.octets();
    let do_ = dst.octets();
    sum += u32::from(u16::from_be_bytes([so[0], so[1]]));
    sum += u32::from(u16::from_be_bytes([so[2], so[3]]));
    sum += u32::from(u16::from_be_bytes([do_[0], do_[1]]));
    sum += u32::from(u16::from_be_bytes([do_[2], do_[3]]));
    sum += 17u32;
    sum += u32::from(udp_len);

    let mut i = 0;
    while i + 1 < pkt.len() {
        sum += u32::from(u16::from_be_bytes([pkt[i], pkt[i + 1]]));
        i += 2;
    }
    if i < pkt.len() {
        sum += u32::from(u16::from_be_bytes([pkt[i], 0]));
    }
    while (sum >> 16) != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    let mut csum = !(sum as u16);
    if csum == 0 {
        csum = 0xffff;
    }
    pkt[6] = (csum >> 8) as u8;
    pkt[7] = (csum & 0xff) as u8;
    pkt
}

// ---------------- RFC 1035 / 6762 / 6763 DNS Wire Codec ----------------

fn qualified_service_type(ty: &str) -> String {
    let trimmed = ty.trim_end_matches('.');
    if trimmed.ends_with(".local") {
        format!("{trimmed}.")
    } else {
        format!("{trimmed}.local.")
    }
}

fn derive_host_name(instance_name: &str) -> String {
    let label: String = instance_name
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '-' })
        .take(48)
        .collect();
    let label = label.trim_matches('-');
    if label.is_empty() {
        "cars.local.".to_owned()
    } else {
        format!("cars-{label}.local.")
    }
}

fn encode_dns_name(out: &mut Vec<u8>, name: &str) {
    for label in name.trim_end_matches('.').split('.') {
        let bytes = label.as_bytes();
        if bytes.is_empty() {
            continue;
        }
        let n = bytes.len().min(63);
        out.push(n as u8);
        out.extend_from_slice(&bytes[..n]);
    }
    out.push(0);
}

fn push_rr(out: &mut Vec<u8>, name: &str, rtype: u16, class: u16, ttl: u32, rdata: &[u8]) {
    encode_dns_name(out, name);
    out.extend_from_slice(&rtype.to_be_bytes());
    out.extend_from_slice(&class.to_be_bytes());
    out.extend_from_slice(&ttl.to_be_bytes());
    out.extend_from_slice(&(rdata.len() as u16).to_be_bytes());
    out.extend_from_slice(rdata);
}

fn build_service_response_packet(service: &MdnsService, svc_type: &str, fullname: &str, host: &str, ttl: u32) -> Vec<u8> {
    let mut body = Vec::with_capacity(512);
    let mut ancount: u16 = 0;

    // 1. _services._dns-sd._udp.local. PTR -> svc_type
    if ttl > 0 {
        let mut rdata = Vec::new();
        encode_dns_name(&mut rdata, svc_type);
        push_rr(&mut body, "_services._dns-sd._udp.local.", DNS_TYPE_PTR, DNS_CLASS_IN, ttl, &rdata);
        ancount += 1;
    }

    // 2. svc_type PTR -> fullname
    {
        let mut rdata = Vec::new();
        encode_dns_name(&mut rdata, fullname);
        push_rr(&mut body, svc_type, DNS_TYPE_PTR, DNS_CLASS_IN, ttl, &rdata);
        ancount += 1;
    }

    // 3. fullname SRV -> (0, 0, port, host)
    {
        let mut rdata = Vec::new();
        rdata.extend_from_slice(&0u16.to_be_bytes());
        rdata.extend_from_slice(&0u16.to_be_bytes());
        rdata.extend_from_slice(&service.port.to_be_bytes());
        encode_dns_name(&mut rdata, host);
        push_rr(&mut body, fullname, DNS_TYPE_SRV, DNS_CLASS_IN_FLUSH, ttl, &rdata);
        ancount += 1;
    }

    // 4. fullname TXT -> key=value entries
    {
        let mut rdata = Vec::new();
        if service.txt.is_empty() {
            rdata.push(0);
        } else {
            for (k, v) in &service.txt {
                let entry = format!("{k}={v}");
                let bytes = entry.as_bytes();
                let n = bytes.len().min(255);
                rdata.push(n as u8);
                rdata.extend_from_slice(&bytes[..n]);
            }
        }
        push_rr(&mut body, fullname, DNS_TYPE_TXT, DNS_CLASS_IN_FLUSH, ttl, &rdata);
        ancount += 1;
    }

    // 5. host A / AAAA
    for addr in &service.addresses {
        match addr {
            IpAddr::V4(v4) => {
                push_rr(&mut body, host, DNS_TYPE_A, DNS_CLASS_IN_FLUSH, ttl, &v4.octets());
                ancount += 1;
            }
            IpAddr::V6(v6) => {
                push_rr(&mut body, host, DNS_TYPE_AAAA, DNS_CLASS_IN_FLUSH, ttl, &v6.octets());
                ancount += 1;
            }
        }
    }

    let mut pkt = Vec::with_capacity(12 + body.len());
    pkt.extend_from_slice(&0u16.to_be_bytes());      // ID
    pkt.extend_from_slice(&0x8400u16.to_be_bytes()); // Flags: QR=1, AA=1
    pkt.extend_from_slice(&0u16.to_be_bytes());      // QDCOUNT
    pkt.extend_from_slice(&ancount.to_be_bytes());   // ANCOUNT
    pkt.extend_from_slice(&0u16.to_be_bytes());      // NSCOUNT
    pkt.extend_from_slice(&0u16.to_be_bytes());      // ARCOUNT
    pkt.extend_from_slice(&body);
    pkt
}

fn build_query_packet(questions: &[(&str, u16)]) -> Vec<u8> {
    let mut pkt = Vec::with_capacity(128);
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes()); // Standard query
    pkt.extend_from_slice(&(questions.len() as u16).to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    pkt.extend_from_slice(&0u16.to_be_bytes());
    for &(name, qtype) in questions {
        encode_dns_name(&mut pkt, name);
        pkt.extend_from_slice(&qtype.to_be_bytes());
        pkt.extend_from_slice(&DNS_CLASS_IN.to_be_bytes());
    }
    pkt
}

fn decode_dns_name(pkt: &[u8], start: usize) -> Option<(String, usize)> {
    let mut labels = Vec::new();
    let mut pos = start;
    let mut end_pos = None;
    let mut jumps = 0usize;

    loop {
        if pos >= pkt.len() || jumps > 32 {
            return None;
        }
        let len = pkt[pos];
        if len == 0 {
            if end_pos.is_none() {
                end_pos = Some(pos + 1);
            }
            break;
        }
        if (len & 0xc0) == 0xc0 {
            if pos + 1 >= pkt.len() {
                return None;
            }
            let ptr = (usize::from(len & 0x3f) << 8) | usize::from(pkt[pos + 1]);
            if end_pos.is_none() {
                end_pos = Some(pos + 2);
            }
            pos = ptr;
            jumps += 1;
            continue;
        }
        let n = usize::from(len);
        if pos + 1 + n > pkt.len() {
            return None;
        }
        let lbl = String::from_utf8_lossy(&pkt[pos + 1..pos + 1 + n]).into_owned();
        labels.push(lbl);
        pos += 1 + n;
    }

    let mut out = labels.join(".");
    if !out.is_empty() {
        out.push('.');
    }
    Some((out, end_pos.unwrap_or(pos)))
}

#[derive(Debug)]
enum ParsedRdata {
    Ptr(String),
    Srv { port: u16, target: String },
    A(Ipv4Addr),
    Aaaa(Ipv6Addr),
    Other,
}

#[derive(Debug)]
struct ParsedRecord {
    name: String,
    ttl: u32,
    rdata: ParsedRdata,
}

#[derive(Debug)]
struct ParsedDns {
    is_response: bool,
    questions: Vec<(String, u16)>,
    records: Vec<ParsedRecord>,
}

fn parse_dns_packet(pkt: &[u8]) -> Option<ParsedDns> {
    if pkt.len() < 12 {
        return None;
    }
    let flags = u16::from_be_bytes([pkt[2], pkt[3]]);
    let is_response = (flags & 0x8000) != 0;
    let qdcount = u16::from_be_bytes([pkt[4], pkt[5]]) as usize;
    let ancount = u16::from_be_bytes([pkt[6], pkt[7]]) as usize;
    let nscount = u16::from_be_bytes([pkt[8], pkt[9]]) as usize;
    let arcount = u16::from_be_bytes([pkt[10], pkt[11]]) as usize;

    let mut pos = 12usize;
    let mut questions = Vec::with_capacity(qdcount.min(32));
    for _ in 0..qdcount {
        let (name, next) = decode_dns_name(pkt, pos)?;
        if next + 4 > pkt.len() {
            return None;
        }
        let qtype = u16::from_be_bytes([pkt[next], pkt[next + 1]]);
        pos = next + 4;
        questions.push((name, qtype));
    }

    let total_rr = ancount.saturating_add(nscount).saturating_add(arcount).min(128);
    let mut records = Vec::with_capacity(total_rr);
    for _ in 0..total_rr {
        let Some((name, next)) = decode_dns_name(pkt, pos) else {
            break;
        };
        if next + 10 > pkt.len() {
            break;
        }
        let rtype = u16::from_be_bytes([pkt[next], pkt[next + 1]]);
        let ttl = u32::from_be_bytes([pkt[next + 4], pkt[next + 5], pkt[next + 6], pkt[next + 7]]);
        let rdlen = u16::from_be_bytes([pkt[next + 8], pkt[next + 9]]) as usize;
        let rd_start = next + 10;
        let rd_end = rd_start + rdlen;
        if rd_end > pkt.len() {
            break;
        }
        let rdata = match rtype {
            DNS_TYPE_PTR => decode_dns_name(pkt, rd_start)
                .map(|(t, _)| ParsedRdata::Ptr(t))
                .unwrap_or(ParsedRdata::Other),
            DNS_TYPE_SRV if rdlen >= 6 => {
                let port = u16::from_be_bytes([pkt[rd_start + 4], pkt[rd_start + 5]]);
                decode_dns_name(pkt, rd_start + 6)
                    .map(|(target, _)| ParsedRdata::Srv { port, target })
                    .unwrap_or(ParsedRdata::Other)
            }
            DNS_TYPE_A if rdlen == 4 => ParsedRdata::A(Ipv4Addr::new(
                pkt[rd_start],
                pkt[rd_start + 1],
                pkt[rd_start + 2],
                pkt[rd_start + 3],
            )),
            DNS_TYPE_AAAA if rdlen == 16 => {
                let mut oct = [0u8; 16];
                oct.copy_from_slice(&pkt[rd_start..rd_end]);
                ParsedRdata::Aaaa(Ipv6Addr::from(oct))
            }
            _ => ParsedRdata::Other,
        };
        records.push(ParsedRecord { name, ttl, rdata });
        pos = rd_end;
    }

    Some(ParsedDns {
        is_response,
        questions,
        records,
    })
}

struct RawPacketMdns;

struct RawWorkerGuard {
    stop: Arc<AtomicBool>,
    handle: Mutex<Option<std::thread::JoinHandle<()>>>,
}

impl Closeable for RawWorkerGuard {
    fn close(&self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(h) = self.handle.lock().take() {
            let _ = h.join();
        }
    }
}

impl Drop for RawWorkerGuard {
    fn drop(&mut self) {
        self.close();
    }
}

impl RawPacketMdns {
    fn advertise(service: &MdnsService, preferred_iface: Option<&str>) -> io::Result<Box<dyn Closeable>> {
        let target = resolve_target_iface(preferred_iface, &service.addresses)?;
        let transport = RawMdnsTransport::open(target)?;
        let svc_type = qualified_service_type(&service.service_type);
        let fullname = format!("{}.{}", service.instance_name.trim_end_matches('.'), svc_type);
        let host = derive_host_name(&service.instance_name);
        let mut svc_owned = service.clone();
        if transport.target.name != "lo" {
            if let Some(v4) = transport.target.ipv4
                && !svc_owned.addresses.contains(&IpAddr::V4(v4))
            {
                svc_owned.addresses.push(IpAddr::V4(v4));
            }
            if let Some(v6) = transport.target.ipv6
                && !svc_owned.addresses.contains(&IpAddr::V6(v6))
            {
                svc_owned.addresses.push(IpAddr::V6(v6));
            }
        } else if svc_owned.addresses.is_empty() {
            if let Some(v4) = transport.target.ipv4 {
                svc_owned.addresses.push(IpAddr::V4(v4));
            }
            if let Some(v6) = transport.target.ipv6 {
                svc_owned.addresses.push(IpAddr::V6(v6));
            }
        }
        let announce_pkt = build_service_response_packet(&svc_owned, &svc_type, &fullname, &host, DEFAULT_TTL);
        let goodbye_pkt = build_service_response_packet(&svc_owned, &svc_type, &fullname, &host, 0);

        let svc_type_lc = svc_type.to_ascii_lowercase();
        let fullname_lc = fullname.to_ascii_lowercase();
        let host_lc = host.to_ascii_lowercase();
        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = stop.clone();

        let handle = std::thread::Builder::new()
            .name("pb-raw-mdns-adv".to_owned())
            .spawn(move || {
                // Rapid startup announcement burst
                transport.send_multicast(&announce_pkt);
                let start = Instant::now();
                let mut sent_burst_2 = false;
                let mut sent_burst_3 = false;
                let mut last_periodic = Instant::now();
                let mut last_reply = Instant::now() - Duration::from_secs(1);
                let mut buf = [0u8; 4096];

                while !stop_bg.load(Ordering::Acquire) {
                    let elapsed = start.elapsed();
                    if !sent_burst_2 && elapsed >= Duration::from_millis(350) {
                        transport.send_multicast(&announce_pkt);
                        sent_burst_2 = true;
                    } else if !sent_burst_3 && elapsed >= Duration::from_millis(1_100) {
                        transport.send_multicast(&announce_pkt);
                        sent_burst_3 = true;
                        last_periodic = Instant::now();
                    } else if sent_burst_3 && last_periodic.elapsed() >= Duration::from_secs(4) {
                        transport.send_multicast(&announce_pkt);
                        last_periodic = Instant::now();
                    }

                    if let Some(payload) = transport.recv_dns_payload(&mut buf)
                        && let Some(dns) = parse_dns_packet(&payload)
                        && !dns.is_response
                    {
                        let matches = dns.questions.iter().any(|(qname, qtype)| {
                            let qlc = qname.to_ascii_lowercase();
                            let interested_type = matches!(
                                *qtype,
                                DNS_TYPE_PTR | DNS_TYPE_SRV | DNS_TYPE_TXT | DNS_TYPE_A | DNS_TYPE_AAAA | DNS_TYPE_ANY
                            );
                            interested_type
                                && (qlc == svc_type_lc
                                    || qlc == fullname_lc
                                    || qlc == host_lc
                                    || qlc == "_services._dns-sd._udp.local.")
                        });
                        if matches && last_reply.elapsed() >= Duration::from_millis(80) {
                            transport.send_multicast(&announce_pkt);
                            last_reply = Instant::now();
                        }
                    }
                }

                // Send goodbye (TTL=0) on close
                transport.send_multicast(&goodbye_pkt);
            })?;

        Ok(Box::new(RawWorkerGuard {
            stop,
            handle: Mutex::new(Some(handle)),
        }))
    }

    fn browse(
        service_type: &str,
        on_event: Arc<dyn Fn(MdnsEvent) + Send + Sync>,
        preferred_iface: Option<&str>,
    ) -> io::Result<Box<dyn Closeable>> {
        let target = resolve_target_iface(preferred_iface, &[])?;
        let transport = RawMdnsTransport::open(target)?;
        let svc_type = qualified_service_type(service_type);
        let svc_type_lc = svc_type.to_ascii_lowercase();
        let suffix_lc = format!(".{svc_type_lc}");
        let query_pkt = build_query_packet(&[(&svc_type, DNS_TYPE_PTR)]);

        let stop = Arc::new(AtomicBool::new(false));
        let stop_bg = stop.clone();

        let handle = std::thread::Builder::new()
            .name("pb-raw-mdns-browse".to_owned())
            .spawn(move || {
                let mut known_instances: HashMap<String, String> = HashMap::new(); // fullname_lc -> instance display name
                let mut srv_map: HashMap<String, (u16, String)> = HashMap::new(); // fullname_lc -> (port, target_lc)
                let mut host_ips: HashMap<String, HashSet<IpAddr>> = HashMap::new(); // host_lc -> ips
                let mut emitted: HashMap<String, (u16, Vec<IpAddr>)> = HashMap::new();

                transport.send_multicast(&query_pkt);
                let start = Instant::now();
                let mut sent_q2 = false;
                let mut sent_q3 = false;
                let mut last_periodic = Instant::now();
                let mut buf = [0u8; 4096];

                while !stop_bg.load(Ordering::Acquire) {
                    let elapsed = start.elapsed();
                    if !sent_q2 && elapsed >= Duration::from_millis(450) {
                        transport.send_multicast(&query_pkt);
                        sent_q2 = true;
                    } else if !sent_q3 && elapsed >= Duration::from_millis(1_400) {
                        transport.send_multicast(&query_pkt);
                        sent_q3 = true;
                        last_periodic = Instant::now();
                    } else if sent_q3 && last_periodic.elapsed() >= Duration::from_secs(4) {
                        transport.send_multicast(&query_pkt);
                        last_periodic = Instant::now();
                    }

                    let Some(payload) = transport.recv_dns_payload(&mut buf) else {
                        continue;
                    };
                    let Some(dns) = parse_dns_packet(&payload) else {
                        continue;
                    };
                    if !dns.is_response {
                        continue;
                    }

                    let mut followup: Vec<(String, u16)> = Vec::new();
                    let mut touched = false;

                    for rr in dns.records {
                        let name_lc = rr.name.to_ascii_lowercase();
                        match rr.rdata {
                            ParsedRdata::Ptr(target_full) if name_lc == svc_type_lc => {
                                let full_lc = target_full.to_ascii_lowercase();
                                let inst = extract_instance_name(&target_full, &svc_type);
                                if rr.ttl == 0 {
                                    known_instances.remove(&full_lc);
                                    srv_map.remove(&full_lc);
                                    if emitted.remove(&full_lc).is_some() {
                                        on_event(MdnsEvent::Removed { name: inst });
                                    }
                                } else {
                                    known_instances.insert(full_lc.clone(), inst);
                                    if !srv_map.contains_key(&full_lc) {
                                        followup.push((target_full, DNS_TYPE_SRV));
                                    }
                                    touched = true;
                                }
                            }
                            ParsedRdata::Srv { port, target } if name_lc.ends_with(&suffix_lc) => {
                                let inst = extract_instance_name(&rr.name, &svc_type);
                                if rr.ttl == 0 || port == 0 {
                                    srv_map.remove(&name_lc);
                                    if emitted.remove(&name_lc).is_some() {
                                        on_event(MdnsEvent::Removed { name: inst });
                                    }
                                } else {
                                    known_instances.entry(name_lc.clone()).or_insert(inst);
                                    let target_lc = target.to_ascii_lowercase();
                                    srv_map.insert(name_lc, (port, target_lc.clone()));
                                    if !host_ips.contains_key(&target_lc) {
                                        followup.push((target.clone(), DNS_TYPE_A));
                                        followup.push((target, DNS_TYPE_AAAA));
                                    }
                                    touched = true;
                                }
                            }
                            ParsedRdata::A(v4) => {
                                if rr.ttl == 0 {
                                    if let Some(set) = host_ips.get_mut(&name_lc) {
                                        set.remove(&IpAddr::V4(v4));
                                    }
                                } else {
                                    host_ips.entry(name_lc).or_default().insert(IpAddr::V4(v4));
                                    touched = true;
                                }
                            }
                            ParsedRdata::Aaaa(v6) => {
                                if rr.ttl == 0 {
                                    if let Some(set) = host_ips.get_mut(&name_lc) {
                                        set.remove(&IpAddr::V6(v6));
                                    }
                                } else {
                                    host_ips.entry(name_lc).or_default().insert(IpAddr::V6(v6));
                                    touched = true;
                                }
                            }
                            _ => {}
                        }
                    }

                    if !followup.is_empty() {
                        let qs: Vec<(&str, u16)> = followup.iter().map(|(n, t)| (n.as_str(), *t)).collect();
                        transport.send_multicast(&build_query_packet(&qs));
                    }

                    if touched {
                        for (full_lc, (port, host_lc)) in &srv_map {
                            let Some(inst) = known_instances.get(full_lc) else {
                                continue;
                            };
                            let Some(ips) = host_ips.get(host_lc) else {
                                continue;
                            };
                            if ips.is_empty() {
                                continue;
                            }
                            let mut addr_vec: Vec<IpAddr> = ips.iter().copied().collect();
                            addr_vec.sort_by_key(|a| (a.is_ipv6(), a.to_string()));
                            let changed = match emitted.get(full_lc) {
                                Some((prev_p, prev_addrs)) => *prev_p != *port || *prev_addrs != addr_vec,
                                None => true,
                            };
                            if changed {
                                emitted.insert(full_lc.clone(), (*port, addr_vec.clone()));
                                on_event(MdnsEvent::Resolved {
                                    name: inst.clone(),
                                    addresses: addr_vec,
                                    port: *port,
                                });
                            }
                        }
                    }
                }
            })?;

        Ok(Box::new(RawWorkerGuard {
            stop,
            handle: Mutex::new(Some(handle)),
        }))
    }
}

fn extract_instance_name(fullname: &str, svc_type: &str) -> String {
    let full_trim = fullname.trim_end_matches('.');
    let svc_trim = svc_type.trim_end_matches('.');
    let suffix = format!(".{svc_trim}");
    if full_trim.len() > suffix.len()
        && full_trim[full_trim.len() - suffix.len()..].eq_ignore_ascii_case(&suffix)
    {
        full_trim[..full_trim.len() - suffix.len()].to_owned()
    } else {
        full_trim.split('.').next().unwrap_or(full_trim).to_owned()
    }
}

/// Verifies `RawPacketMdns` end-to-end on loopback while UDP `0.0.0.0:5353` is occupied WITHOUT
/// `SO_REUSEPORT` (reproducing real-car Tesla `tesla-wmpf` port 5353 conflict).
pub fn run_mdns_conflict_selftest() -> Result<(), String> {
    if unsafe { libc::geteuid() != 0 } {
        return Ok(());
    }

    // Bind 0.0.0.0:5353 with SO_REUSEADDR=1 and SO_REUSEPORT=0 to simulate tesla-wmpf
    let blocker_fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0) };
    let _blocker = if blocker_fd >= 0 {
        let yes: libc::c_int = 1;
        unsafe {
            let _ = libc::setsockopt(
                blocker_fd,
                libc::SOL_SOCKET,
                libc::SO_REUSEADDR,
                (&raw const yes).cast::<libc::c_void>(),
                mem::size_of::<libc::c_int>() as libc::socklen_t,
            );
            let mut sin: libc::sockaddr_in = mem::zeroed();
            sin.sin_family = libc::AF_INET as libc::sa_family_t;
            sin.sin_port = MDNS_PORT.to_be();
            sin.sin_addr.s_addr = 0;
            let _ = libc::bind(
                blocker_fd,
                (&raw const sin).cast::<libc::sockaddr>(),
                mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
            );
        }
        Some(OwnedFd(blocker_fd))
    } else {
        None
    };

    let mdns = TeslaSharedMdns::open_raw_on_iface("lo");
    let (tx, rx) = crossbeam_channel::unbounded();
    let browse = mdns
        .browse(
            "_pb-selftest._tcp",
            Arc::new(move |ev| {
                let _ = tx.send(ev);
            }),
        )
        .map_err(|e| format!("raw mdns browse failed: {e}"))?;

    let adv = mdns
        .advertise(&MdnsService {
            service_type: "_pb-selftest._tcp".to_owned(),
            instance_name: "PlaidBox Test".to_owned(),
            port: 7000,
            txt: vec![("flags".to_owned(), "0x4".to_owned())],
            addresses: vec![IpAddr::V4(Ipv4Addr::LOCALHOST)],
        })
        .map_err(|e| format!("raw mdns advertise failed: {e}"))?;

    let deadline = Instant::now() + Duration::from_secs(3);
    let mut resolved = false;
    while Instant::now() < deadline {
        if let Ok(MdnsEvent::Resolved { name, addresses, port }) = rx.recv_timeout(Duration::from_millis(200))
            && name == "PlaidBox Test"
            && port == 7000
            && addresses.contains(&IpAddr::V4(Ipv4Addr::LOCALHOST))
        {
            resolved = true;
            break;
        }
    }

    adv.close();
    browse.close();
    if !resolved {
        return Err("RawPacketMdns did not resolve loopback service under port 5353 conflict".to_owned());
    }
    Ok(())
}
