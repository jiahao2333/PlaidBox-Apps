#!/usr/bin/env bash
# Build PlaidBox Pure-Software Native CarPlay Daemon (`carplay-d`)
# Target: 100% static x86_64-unknown-linux-musl ELF (zero glibc, zero C audio/video/dbus libs)
# Usage: bash scripts/build_carplay_bin.sh [output_path]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
CARS_COMMIT="${CARS_COMMIT:-beb904f90407efe534ef7c57cdb913b3c257728a}"

if [ "${1:-}" != "--internal" ]; then
    OUT_BIN="${1:-$REPO_ROOT/apps/carplay.native/bin/carplay-d}"
    OUT_ABS="$(mkdir -p "$(dirname "$OUT_BIN")" && cd "$(dirname "$OUT_BIN")" && pwd)/$(basename "$OUT_BIN")"
    if [ -x "$OUT_ABS" ] && [ "${FORCE_REBUILD:-0}" != "1" ]; then
        echo "carplay-d binary already present: $OUT_ABS ($(ls -lh "$OUT_ABS" | awk '{print $5}'))"
        exit 0
    fi
fi

# Determine whether to compile natively (Linux x86_64) or inside Docker container `tesla-builder` (macOS)
BUILD_IN_DOCKER=0
if [ "${1:-}" != "--internal" ] && ( [ "$(uname -s)" != "Linux" ] || [ "$(uname -m)" != "x86_64" ] ); then
    if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' | grep -qx "tesla-builder"; then
        BUILD_IN_DOCKER=1
    else
        echo "ERROR: Linux x86_64 host or running 'tesla-builder' Docker container required." >&2
        exit 1
    fi
fi

do_build() {
    local WORK_DIR="$1"
    local SRC_DAEMON="$2"
    local DEST_BIN="$3"

    export PATH="/root/.cargo/bin:$HOME/.cargo/bin:$PATH"
    mkdir -p "$WORK_DIR"
    if [ ! -d "$WORK_DIR/cars/.git" ]; then
        echo "[carplay-build] Cloning AdamEXu/cars @ ${CARS_COMMIT}..."
        git clone --depth 1 https://github.com/AdamEXu/cars.git "$WORK_DIR/cars"
        (cd "$WORK_DIR/cars" && git fetch --depth 1 origin "$CARS_COMMIT" || true; git checkout "$CARS_COMMIT" || true)
    fi

    cd "$WORK_DIR/cars"
    git checkout -- Cargo.toml crates/cars-platform crates/cars-session crates/cars-usb 2>/dev/null || true

    # 1. Replace `cars-media` with a pure-Rust zero-C stub (all H.264/HEVC decoding runs in Tesla Chromium WebCodecs)
    cat > crates/cars-media/Cargo.toml <<'EOF'
[package]
name = "cars-media"
version.workspace = true
edition.workspace = true
license.workspace = true

[dependencies]
cars-plist.workspace = true
thiserror.workspace = true

[lints]
workspace = true
EOF

    cat > crates/cars-media/src/lib.rs <<'EOF'
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ScreenKind {
    Main,
    Cluster,
}

#[derive(Debug, thiserror::Error)]
#[error("{0}")]
pub struct MediaError(pub String);

pub mod ducking {
    use cars_plist::Dict;
    pub trait AudioDuckSink: Send + Sync {
        fn on_audio_duck(&self, ducked: bool, params: &Dict);
    }
}

pub mod video {
    pub mod screens {
        pub fn supports_hevc() -> bool {
            true
        }
    }
}
EOF

    # 2. Replace `cars-platform` Linux `bluer` (libdbus-sys) with a pure-Rust stub;
    #    carplay-d injects its own 100% pure-Rust `zbus` + `AF_BLUETOOTH` implementation via DesktopParts::with_platform().
    python3 - <<'PY'
from pathlib import Path
p = Path("crates/cars-platform/Cargo.toml")
txt = p.read_text()
txt = txt.replace("bluer.workspace = true\n", "")
txt = txt.replace("futures-core.workspace = true\n", "")
txt = txt.replace("tokio.workspace = true\n", "")
p.write_text(txt)

# Make CarPlayConfig honour config.microphone & disable_audio_output when audio bypass is active
cfg_p = Path("crates/cars-session/src/carplay/config.rs")
ctxt = cfg_p.read_text()
old = """            microphone: true,
            // Without Opus the wireless iPhone opens no audio stream at all and plays on its own speaker.
            microphone_opus: true,"""
new = """            disable_audio_output: !config.microphone && !config.buffered_music,
            microphone: config.microphone,
            microphone_opus: config.microphone,"""
if old in ctxt:
    cfg_p.write_text(ctxt.replace(old, new, 1))

# 2b. Patch cars-usb Lockdown X.509 certificate validity (backdate notBefore by 24h for MCU/iPhone clock skew + positive serial 1)
pr_p = Path("crates/cars-usb/src/lockdown/pair_record.rs")
pr_txt = pr_p.read_text()
old_cert_block = """    let tbs = sequence(&[
        &explicit(0, &integer(&[2])),
        &integer(&[]),
        &sha256_with_rsa,
        issuer,
        &sequence(&[&certificate_time(now_millis)?, &certificate_time(not_after_millis)?]),"""
new_cert_block = """    let not_before_millis = now_millis.saturating_sub(86_400_000);
    let tbs = sequence(&[
        &explicit(0, &integer(&[2])),
        &integer(&[1]),
        &sha256_with_rsa,
        issuer,
        &sequence(&[&certificate_time(not_before_millis)?, &certificate_time(not_after_millis)?]),"""
assert old_cert_block in pr_txt, "pair_record.rs certificate() pattern not found"
pr_p.write_text(pr_txt.replace(old_cert_block, new_cert_block, 1))

# 2c. Patch cars-usb LockdownPairingClient: iOS 16+ passcode-after-trust timeout (15s), 2.5s poll,
#     in-memory pending PairRecord reuse, StartSession already-paired probe, and transient PasswordProtected/TimedOut resilience
pair_p = Path("crates/cars-usb/src/lockdown/pairing.rs")
pair_txt = pair_p.read_text()
old_consts = """const RETRY_INTERVAL_MILLIS: u64 = 1_000;
const RETRY_CHECK_MILLIS: u64 = 100;
const MAXIMUM_STEP_TIMEOUT_MILLIS: u64 = 5_000;"""
new_consts = """const RETRY_INTERVAL_MILLIS: u64 = 2_500;
const RETRY_CHECK_MILLIS: u64 = 100;
const MAXIMUM_STEP_TIMEOUT_MILLIS: u64 = 15_000;

struct PendingPairCache {
    device_public_key: Vec<u8>,
    host_id: String,
    system_buid: String,
    record: LockdownPairRecord,
}

fn pending_pair_cache() -> &'static parking_lot::Mutex<Option<PendingPairCache>> {
    static CACHE: std::sync::OnceLock<parking_lot::Mutex<Option<PendingPairCache>>> = std::sync::OnceLock::new();
    CACHE.get_or_init(|| parking_lot::Mutex::new(None))
}

fn clear_pending_pair_cache() {
    *pending_pair_cache().lock() = None;
}

fn probe_already_paired(
    connector: &Arc<dyn DeviceConnector>,
    label: &str,
    record: &LockdownPairRecord,
    deadline: &Deadline,
    is_cancelled: &dyn Fn() -> bool,
) -> bool {
    if is_cancelled() {
        return false;
    }
    let Ok(rem) = deadline.remaining_millis() else { return false };
    let step_ms = 4_000u64.min(rem);
    let Ok(conn) = connector.connect(LOCKDOWN_PORT, step_ms) else { return false };
    let ch = LockdownPlistChannel::new(conn);
    let req = LockdownPlistDict::new()
        .with("Label", LockdownPlistValue::text(label))
        .with("Request", LockdownPlistValue::text("StartSession"))
        .with("HostID", LockdownPlistValue::text(record.host_id()))
        .with("SystemBUID", LockdownPlistValue::text(record.system_buid()));
    let Ok(resp) = ch.request(&req, step_ms) else { return false };
    let no_err = matches!(error_code_or_none(&resp), Ok(None));
    let ssl_on = resp
        .get("EnableSessionSSL")
        .and_then(LockdownPlistValue::as_boolean)
        .unwrap_or(false);
    if no_err && ssl_on {
        if let Some(sid) = resp.get("SessionID").and_then(LockdownPlistValue::as_text) {
            let stop = LockdownPlistDict::new()
                .with("Label", LockdownPlistValue::text(label))
                .with("Request", LockdownPlistValue::text("StopSession"))
                .with("SessionID", LockdownPlistValue::text(sid));
            let _ = ch.request(&stop, 1_000);
        }
        return true;
    }
    false
}"""
assert old_consts in pair_txt, "pairing.rs consts pattern not found"
pair_txt = pair_txt.replace(old_consts, new_consts, 1)

old_loop = """        let deadline = Deadline::new(total_timeout_millis);
        let mut pair_record: Option<LockdownPairRecord> = None;
        let mut attempt = 0u32;
        loop {
            check_cancelled(is_cancelled)?;
            attempt += 1;
            let connection = self.connector.connect(LOCKDOWN_PORT, step_timeout_millis(&deadline)?)?;
            let channel = LockdownPlistChannel::new(connection);
            set_untrusted_host_buid(&channel, label, system_buid, &deadline, is_cancelled)?;
            let record = match &pair_record {
                Some(record) => record.clone(),
                None => {
                    let record = generate_pair_record(&channel, label, host_id, system_buid, &deadline, is_cancelled)?;
                    tracing::info!(
                        "lockdown pair prepared hostId=uuid systemBuid=uuid deviceKey={} deviceCert={} hostCert={} rootCert={}",
                        record.device_public_key_pem().len(),
                        record.device_certificate_pem().len(),
                        record.host_certificate_pem().len(),
                        record.root_certificate_pem().len()
                    );
                    pair_record = Some(record.clone());
                    record
                }
            };
            tracing::info!("lockdown pair attempt={attempt}");
            let response = channel.request(&pair_request(label, &record)?, step_timeout_millis(&deadline)?)?;
            check_cancelled(is_cancelled)?;
            match error_code_or_none(&response)? {
                None => {
                    return Ok(PairedRecord {
                        pair_record: record,
                        escrow_bag: optional_data(response.get("EscrowBag"))?,
                    });
                }
                Some(code) => match code.as_str() {
                    "PairingDialogResponsePending" => {}
                    "UserDeniedPairing" => return Err(LockdownPairingError::UserDeniedPairing.into()),
                    "PasswordProtected" => return Err(LockdownPairingError::PasswordProtected.into()),
                    _ => return Err(LockdownPairingError::RemoteError { code }.into()),
                },
            }
            drop(channel);
            tracing::info!("lockdown trust pending; reconnecting before retry");
            wait_for_retry(&deadline, is_cancelled)?;
        }"""
new_loop = """        let deadline = Deadline::new(total_timeout_millis);
        let mut pair_record: Option<LockdownPairRecord> = None;
        let mut reused_cached = false;
        let mut attempt = 0u32;
        loop {
            check_cancelled(is_cancelled)?;
            attempt += 1;
            if let Some(rec) = &pair_record
                && (attempt >= 2 || reused_cached)
                && probe_already_paired(&self.connector, label, rec, &deadline, is_cancelled)
            {
                tracing::info!("lockdown pair confirmed via StartSession probe on attempt={attempt}");
                clear_pending_pair_cache();
                return Ok(PairedRecord {
                    pair_record: rec.clone(),
                    escrow_bag: None,
                });
            }
            let connection = self.connector.connect(LOCKDOWN_PORT, step_timeout_millis(&deadline)?)?;
            let channel = LockdownPlistChannel::new(connection);
            let _ = set_untrusted_host_buid(&channel, label, system_buid, &deadline, is_cancelled);
            let record = match &pair_record {
                Some(record) => record.clone(),
                None => {
                    let (record, from_cache) = generate_or_reuse_pair_record(
                        &channel, label, host_id, system_buid, &deadline, is_cancelled
                    )?;
                    reused_cached = from_cache;
                    tracing::info!(
                        "lockdown pair prepared reused={} deviceKey={} deviceCert={} hostCert={} rootCert={}",
                        from_cache,
                        record.device_public_key_pem().len(),
                        record.device_certificate_pem().len(),
                        record.host_certificate_pem().len(),
                        record.root_certificate_pem().len()
                    );
                    pair_record = Some(record.clone());
                    if from_cache {
                        drop(channel);
                        if probe_already_paired(&self.connector, label, &record, &deadline, is_cancelled) {
                            tracing::info!("lockdown cached pending pair record already accepted by iPhone");
                            clear_pending_pair_cache();
                            return Ok(PairedRecord {
                                pair_record: record,
                                escrow_bag: None,
                            });
                        }
                        let conn2 = self.connector.connect(LOCKDOWN_PORT, step_timeout_millis(&deadline)?)?;
                        let ch2 = LockdownPlistChannel::new(conn2);
                        let _ = set_untrusted_host_buid(&ch2, label, system_buid, &deadline, is_cancelled);
                        let pair_res = ch2.request(&pair_request(label, &record)?, step_timeout_millis(&deadline)?);
                        check_cancelled(is_cancelled)?;
                        match pair_res {
                            Ok(response) => match error_code_or_none(&response)? {
                                None => {
                                    clear_pending_pair_cache();
                                    return Ok(PairedRecord {
                                        pair_record: record,
                                        escrow_bag: optional_data(response.get("EscrowBag"))?,
                                    });
                                }
                                Some(code) => match code.as_str() {
                                    "PairingDialogResponsePending" | "PasswordProtected" => {}
                                    "UserDeniedPairing" => {
                                        clear_pending_pair_cache();
                                        return Err(LockdownPairingError::UserDeniedPairing.into());
                                    }
                                    "InvalidPairRecord" | "InvalidHostID" => {
                                        clear_pending_pair_cache();
                                        pair_record = None;
                                    }
                                    _ => return Err(LockdownPairingError::RemoteError { code }.into()),
                                },
                            },
                            Err(UsbError::TimedOut(_)) => {
                                tracing::info!("lockdown pair step timed out during passcode entry; keeping pending record");
                            }
                            Err(e) => return Err(e),
                        }
                        drop(ch2);
                        wait_for_retry(&deadline, is_cancelled)?;
                        continue;
                    }
                    record
                }
            };
            tracing::info!("lockdown pair attempt={attempt}");
            let pair_res = channel.request(&pair_request(label, &record)?, step_timeout_millis(&deadline)?);
            check_cancelled(is_cancelled)?;
            match pair_res {
                Ok(response) => match error_code_or_none(&response)? {
                    None => {
                        clear_pending_pair_cache();
                        return Ok(PairedRecord {
                            pair_record: record,
                            escrow_bag: optional_data(response.get("EscrowBag"))?,
                        });
                    }
                    Some(code) => match code.as_str() {
                        "PairingDialogResponsePending" => {}
                        "PasswordProtected" if attempt >= 2 => {
                            tracing::info!("lockdown pair saw PasswordProtected while waiting for passcode; retrying");
                        }
                        "PasswordProtected" => return Err(LockdownPairingError::PasswordProtected.into()),
                        "UserDeniedPairing" => {
                            clear_pending_pair_cache();
                            return Err(LockdownPairingError::UserDeniedPairing.into());
                        }
                        "InvalidPairRecord" | "InvalidHostID" => {
                            clear_pending_pair_cache();
                            pair_record = None;
                        }
                        _ => return Err(LockdownPairingError::RemoteError { code }.into()),
                    },
                },
                Err(UsbError::TimedOut(_)) => {
                    tracing::info!("lockdown pair attempt={attempt} timed out waiting for user passcode; keeping pending record");
                }
                Err(e) => return Err(e),
            }
            drop(channel);
            tracing::info!("lockdown trust pending; reconnecting before retry");
            wait_for_retry(&deadline, is_cancelled)?;
        }"""
assert old_loop in pair_txt, "pairing.rs pair() loop pattern not found"
pair_txt = pair_txt.replace(old_loop, new_loop, 1)

old_gen = """fn generate_pair_record(
    channel: &LockdownPlistChannel,
    label: &str,
    host_id: &str,
    system_buid: &str,
    deadline: &Deadline,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<LockdownPairRecord, UsbError> {
    let device_public_key = match get_value(channel, label, "DevicePublicKey", deadline, is_cancelled)? {
        LockdownPlistValue::Data(bytes) => bytes,
        _ => return Err(invalid_response("DevicePublicKey was not data")),
    };
    let wifi_address = match get_value(channel, label, "WiFiAddress", deadline, is_cancelled)? {
        LockdownPlistValue::Text(text) => text,
        _ => return Err(invalid_response("WiFiAddress was not text")),
    };
    LockdownPairRecordGenerator::generate(&device_public_key, &wifi_address, host_id, system_buid)
}"""
new_gen = """fn generate_or_reuse_pair_record(
    channel: &LockdownPlistChannel,
    label: &str,
    host_id: &str,
    system_buid: &str,
    deadline: &Deadline,
    is_cancelled: &dyn Fn() -> bool,
) -> Result<(LockdownPairRecord, bool), UsbError> {
    let device_public_key = match get_value(channel, label, "DevicePublicKey", deadline, is_cancelled)? {
        LockdownPlistValue::Data(bytes) => bytes,
        _ => return Err(invalid_response("DevicePublicKey was not data")),
    };
    {
        let cache = pending_pair_cache().lock();
        if let Some(cached) = cache.as_ref()
            && cached.device_public_key == device_public_key
            && cached.host_id == host_id
            && cached.system_buid == system_buid
        {
            return Ok((cached.record.clone(), true));
        }
    }
    let wifi_address = match get_value(channel, label, "WiFiAddress", deadline, is_cancelled)? {
        LockdownPlistValue::Text(text) => text,
        _ => return Err(invalid_response("WiFiAddress was not text")),
    };
    let generated = LockdownPairRecordGenerator::generate(&device_public_key, &wifi_address, host_id, system_buid)?;
    *pending_pair_cache().lock() = Some(PendingPairCache {
        device_public_key,
        host_id: host_id.to_owned(),
        system_buid: system_buid.to_owned(),
        record: generated.clone(),
    });
    Ok((generated, false))
}"""
assert old_gen in pair_txt, "pairing.rs generate_pair_record pattern not found"
pair_p.write_text(pair_txt.replace(old_gen, new_gen, 1))

# 2d. Patch cars-session WiredBootstrap::open_carkit for post-pair settle & transient StartSession/StartService retry
boot_p = Path("crates/cars-session/src/wired/bootstrap.rs")
boot_txt = boot_p.read_text()
old_open = """        let carkit = LockdownCarKitClient::with_tls(connector.clone(), self.parts.tls());
        match carkit.open(&record, LOCKDOWN_LABEL) {
            Ok(stream) => Ok(stream),
            Err(error) => {
                let rejection = rejected_pair_record_error(&error);
                let Some(rejection) = rejection.filter(|_| saved.is_some()) else {
                    return Err(error.into());
                };
                if !records.can_pair() {
                    return Err(SessionError::IllegalState(format!(
                        "Lockdown rejected the system usbmuxd's pair record ({rejection}), and cars cannot pair \\
                         through it: trust this computer on the iPhone again, then reconnect it"
                    )));
                }
                self.log(&format!(
                    "saved Lockdown pair record rejected by Lockdown error={rejection}; clearing and pairing again"
                ));
                records.clear()?;
                record = self.pair_new_record(stack, connector, records)?;
                Ok(carkit.open(&record, LOCKDOWN_LABEL)?)
            }
        }"""
new_open = """        let carkit = LockdownCarKitClient::with_tls(connector.clone(), self.parts.tls());
        let open_with_settle = |rec: &LockdownPairRecord, freshly_paired: bool| -> Result<Arc<dyn DuplexStream>, UsbError> {
            if freshly_paired {
                std::thread::sleep(Duration::from_millis(250));
            }
            let max_tries = if freshly_paired { 3 } else { 1 };
            let mut last_err = None;
            for try_idx in 0..max_tries {
                match carkit.open(rec, LOCKDOWN_LABEL) {
                    Ok(stream) => return Ok(stream),
                    Err(e) => {
                        let msg = e.to_string().to_ascii_lowercase();
                        let transient = msg.contains("passwordprotected")
                            || msg.contains("invalidservice")
                            || msg.contains("timed out")
                            || msg.contains("eof");
                        last_err = Some(e);
                        if try_idx + 1 < max_tries && transient && !stack.is_closed() {
                            self.log(&format!("wired carkit post-pair transient open retry={}", try_idx + 1));
                            std::thread::sleep(Duration::from_millis(500));
                            continue;
                        }
                        break;
                    }
                }
            }
            Err(last_err.unwrap_or_else(|| UsbError::Protocol("carkit open failed".into())))
        };
        match open_with_settle(&record, saved.is_none()) {
            Ok(stream) => Ok(stream),
            Err(error) => {
                let rejection = rejected_pair_record_error(&error);
                let Some(rejection) = rejection.filter(|_| saved.is_some()) else {
                    return Err(error.into());
                };
                if !records.can_pair() {
                    return Err(SessionError::IllegalState(format!(
                        "Lockdown rejected the system usbmuxd's pair record ({rejection}), and cars cannot pair \\
                         through it: trust this computer on the iPhone again, then reconnect it"
                    )));
                }
                self.log(&format!(
                    "saved Lockdown pair record rejected by Lockdown error={rejection}; clearing and pairing again"
                ));
                records.clear()?;
                record = self.pair_new_record(stack, connector, records)?;
                Ok(open_with_settle(&record, true)?)
            }
        }"""
assert old_open in boot_txt, "bootstrap.rs open_carkit pattern not found"
boot_p.write_text(boot_txt.replace(old_open, new_open, 1))
PY

    cat > crates/cars-platform/src/bluetooth/linux.rs <<'EOF'
use std::io;
use std::sync::Arc;
use super::Bluetooth;

pub(crate) fn open() -> io::Result<Arc<dyn Bluetooth>> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "use TeslaBluezBluetooth via DesktopParts::with_platform",
    ))
}
EOF

    # 3. Copy carplay-d crate into workspace and wire into root Cargo.toml
    rm -rf carplay-d
    cp -R "$SRC_DAEMON" carplay-d

    python3 - <<'PY'
from pathlib import Path
p = Path("Cargo.toml")
txt = p.read_text()
txt = txt.replace(
    'members = ["crates/*"]',
    'members = [\n    "crates/cars-core",\n    "crates/cars-crypto",\n    "crates/cars-plist",\n    "crates/cars-mfi",\n    "crates/cars-iap2",\n    "crates/cars-usb",\n    "crates/cars-airplay",\n    "crates/cars-platform",\n    "crates/cars-media",\n    "crates/cars-session",\n    "crates/cars-testkit",\n    "carplay-d",\n]'
)
if "[profile.release]" not in txt:
    txt += """
[profile.release]
opt-level = "z"
lto = true
codegen-units = 1
strip = true
panic = "abort"

[profile.release.package.chacha20poly1305]
opt-level = 3

[profile.release.package.p256]
opt-level = 3

[profile.release.package.ed25519-dalek]
opt-level = 3

[profile.release.package.x25519-dalek]
opt-level = 3
"""
p.write_text(txt)
PY

    # 4. Ensure hyper / hyper-util / tower are added to carplay-d Cargo.toml if not already listed
    python3 - <<'PY'
from pathlib import Path
p = Path("carplay-d/Cargo.toml")
txt = p.read_text()
for dep in [
    'hyper = { version = "1", features = ["http1", "server"] }',
    'hyper-util = { version = "0.1", features = ["tokio", "http1", "server-auto"] }',
    'tower = "0.5"',
]:
    key = dep.split()[0]
    if f"\n{key} " not in txt:
        txt += dep + "\n"
p.write_text(txt)
PY

    echo "[carplay-build] Compiling static x86_64-unknown-linux-musl release binary..."
    CARGO_PROFILE_RELEASE_LTO="${CARGO_PROFILE_RELEASE_LTO:-thin}" \
    CARGO_BUILD_JOBS="${CARGO_BUILD_JOBS:-2}" \
    RUSTFLAGS="-C target-cpu=x86-64 -C target-feature=+crt-static" \
    CC_x86_64_unknown_linux_musl=musl-gcc \
    cargo build --release --target x86_64-unknown-linux-musl -p carplay-d

    cp -f target/x86_64-unknown-linux-musl/release/carplay-d "$DEST_BIN"
    chmod 755 "$DEST_BIN"
    ls -lh "$DEST_BIN"
    "$DEST_BIN" --version
    "$DEST_BIN" --self-test
}

if [ "$BUILD_IN_DOCKER" = "1" ]; then
    echo "[carplay-build] Building inside Docker container 'tesla-builder'..."
    docker exec tesla-builder rm -rf /tmp/pb-carplay-src /tmp/pb-carplay-out
    docker cp "$REPO_ROOT/src/carplay-d" tesla-builder:/tmp/pb-carplay-src
    docker cp "$0" tesla-builder:/tmp/build_carplay_in_docker.sh
    docker exec tesla-builder bash -lc '
        set -euo pipefail
        export CARS_COMMIT="'"$CARS_COMMIT"'"
        export FORCE_REBUILD=1
        mkdir -p /tmp/pb-carplay-out
        bash /tmp/build_carplay_in_docker.sh --internal /tmp/pb-carplay-work /tmp/pb-carplay-src /tmp/pb-carplay-out/carplay-d
    '
    docker cp tesla-builder:/tmp/pb-carplay-out/carplay-d "$OUT_ABS"
    chmod 755 "$OUT_ABS"
    ls -lh "$OUT_ABS"
    echo "BUILT_CARPLAY_OK: $OUT_ABS"
    exit 0
fi

if [ "${1:-}" = "--internal" ]; then
    do_build "$2" "$3" "$4"
    exit 0
fi

TMP_WORK="${CARPLAY_BUILD_WORK:-/tmp/carplay-build-work}"
do_build "$TMP_WORK" "$REPO_ROOT/src/carplay-d" "$OUT_ABS"
echo "BUILT_CARPLAY_OK: $OUT_ABS"
