#!/bin/bash
# PlaidBox Tesla Engineering Toolbox (tesla.toolbox) v1.2.1 — Real-Firmware L4 Backend Helper
# Zero rootfs patch: all persistent state in /opt/games/var/WebApp.tesla.toolbox, all runtime in /run/appstore/toolbox-sshd
set -euo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

relax_xpin() {
    [ -w /sys/kernel/security/xpin/enforce ] && echo 0 > /sys/kernel/security/xpin/enforce 2>/dev/null || true
}

# Pure-pipe jq wrapper for Tesla OS AppArmor (`usr.bin.jq` pure-pipe confinement)
jq() {
    local args=() files=() filter_seen=0 has_null_in=0 has_raw_in=0
    while [ $# -gt 0 ]; do
        if [ "$filter_seen" -eq 0 ]; then
            case "$1" in
                --arg|--argjson) args+=("$1" "${2:-}" "${3:-}"); shift 3 || break ;;
                --indent)        args+=("$1" "${2:-}"); shift 2 || break ;;
                --null-input)    has_null_in=1; args+=("$1"); shift ;;
                --raw-input)     has_raw_in=1; args+=("$1"); shift ;;
                --) shift; if [ $# -gt 0 ]; then args+=("$1"); filter_seen=1; shift; fi; while [ $# -gt 0 ]; do files+=("$1"); shift; done; break ;;
                -?*)
                    case "$1" in *n*) has_null_in=1 ;; esac
                    case "$1" in *R*) has_raw_in=1 ;; esac
                    args+=("$1"); shift
                    ;;
                *)   args+=("$1"); filter_seen=1; shift ;;
            esac
        else
            files+=("$1"); shift
        fi
    done
    local rc=0
    if [ "${#files[@]}" -gt 0 ]; then
        local f
        for f in "${files[@]}"; do
            if [ ! -r "$f" ]; then echo "jq: error: Could not open file $f" >&2; return 2; fi
        done
        if [ "${#files[@]}" -eq 1 ]; then
            if /bin/cat -- "${files[0]}" | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f"; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
        fi
    elif [ "$has_null_in" -eq 1 ] && [ "$has_raw_in" -eq 0 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    fi
    return "$rc"
}

APP_ROOT="${TOOLBOX_APP_ROOT:-/opt/games/usr/appstore/webapps/tesla.toolbox}"
DATA_DIR="${TOOLBOX_DATA_DIR:-/opt/games/var/WebApp.tesla.toolbox}"
CFG_FILE="$DATA_DIR/config.json"
KEYS_FILE="$DATA_DIR/authorized_keys"
HOST_KEY_DIR="$DATA_DIR/host_keys"
HOST_KEY="$HOST_KEY_DIR/ssh_host_ed25519_key"
STAR_FILE="$DATA_DIR/starred_dvs.json"
SHOT_DIR="$DATA_DIR/screenshots"
CUSTOM_FILE="$DATA_DIR/custom_cards.json"
CUSTOM_DATA_DIR="$DATA_DIR/custom_data"

RT_DIR="${TOOLBOX_RT_DIR:-/run/appstore/toolbox-sshd}"
CUSTOM_RT="${TOOLBOX_CUSTOM_RT:-/run/appstore/toolbox-custom}"
CUSTOM_BG_DIR="$CUSTOM_RT/bg"
CUSTOM_PAIR_DIR="$CUSTOM_RT/pair"
APP_PAIR_BIN="$APP_ROOT/bin/toolbox-paird"
RUN_PAIR_BIN="$CUSTOM_PAIR_DIR/toolbox-paird"
CUSTOM_LIB="$CUSTOM_RT/tb_lib.sh"
LAST_OUT_FILE="$CUSTOM_RT/last_output.json"
PAIR_PORT="${TOOLBOX_PAIR_PORT:-49522}"
PAIR_PID_FILE="$CUSTOM_PAIR_DIR/pair.pid"
PAIR_TOKEN_FILE="$CUSTOM_PAIR_DIR/pair.token"
PAIR_EXP_FILE="$CUSTOM_PAIR_DIR/pair.expires"
PAIR_SEQ_FILE="$CUSTOM_PAIR_DIR/import_seq"

SSHD_CFG="$RT_DIR/sshd_config"
SSHD_CFG_RUN="$RT_DIR/sshd_config.running"
SSHD_PID="$RT_DIR/sshd.pid"
STOCK_SHADOW="$RT_DIR/stock_shadow"
OVL_SHADOW="$RT_DIR/shadow"
AWAKE_LAST_FILE="$RT_DIR/awake_last_ping"
OVERRIDE_SSH="/var/etc/override-ssh"

SB_DIR="${TOOLBOX_SB_DIR:-/run/appstore/statusbar}"
SWITCHES_DIR="${TOOLBOX_SWITCHES_DIR:-/run/appstore/switches}"
SB_FILE="$SB_DIR/tesla.toolbox.json"
SW_FILE="$SWITCHES_DIR/tesla.toolbox.json"

mkdir -p "$DATA_DIR" "$HOST_KEY_DIR" "$SHOT_DIR" "$CUSTOM_DATA_DIR" "$RT_DIR" "$CUSTOM_RT" "$CUSTOM_BG_DIR" "$CUSTOM_PAIR_DIR" "$SB_DIR" "$SWITCHES_DIR"
chmod 700 "$HOST_KEY_DIR" 2>/dev/null || true

init_files() {
    if [ ! -s "$CFG_FILE" ] || ! jq -e 'type == "object"' "$CFG_FILE" >/dev/null 2>&1; then
        local itmp="${CFG_FILE}.init.$$"
        cat > "$itmp" <<'EOF'
{
  "ssh_enabled": true,
  "ssh_port": 2222,
  "fw_enabled": true,
  "fw_scope": "lan",
  "motion_ssh": true,
  "awake_mode": 0,
  "awake_expires": 0,
  "temp_pwd_enabled": false,
  "temp_pwd": "",
  "temp_pwd_expires": 0,
  "show_topbar": true,
  "show_switch": true,
  "ota_block_enabled": false,
  "ota_block_maps": false,
  "ota_auto_clean": false,
  "persist_modes": true,
  "persisted_modes": {
    "service_level": "off",
    "GUI_developerMode": false,
    "GUI_debugToolsMenu": false,
    "GUI_dasDebugOn": false,
    "GUI_chromiumDebugLogsEnabled": false,
    "GUI_showroomMode": false,
    "GUI_arcadePassengerPlayAllowed": false,
    "GUI_007Mode": false
  }
}
EOF
        mv -f "$itmp" "$CFG_FILE"
    else
        # Migrate v1.0.x configs smoothly without losing any existing user toggle states
        if ! jq -e 'has("ota_block_enabled") and has("persist_modes") and (.persisted_modes | type == "object")' "$CFG_FILE" >/dev/null 2>&1; then
            local mtmp="${CFG_FILE}.mig.$$"
            jq '
                {
                    ota_block_enabled: false,
                    ota_block_maps: false,
                    ota_auto_clean: false,
                    persist_modes: true
                } + .
                | .persisted_modes = ({
                    service_level: "off",
                    GUI_developerMode: false,
                    GUI_debugToolsMenu: false,
                    GUI_dasDebugOn: false,
                    GUI_chromiumDebugLogsEnabled: false,
                    GUI_showroomMode: false,
                    GUI_arcadePassengerPlayAllowed: false,
                    GUI_007Mode: false
                  } + (.persisted_modes // {}))
            ' "$CFG_FILE" > "$mtmp" 2>/dev/null && mv -f "$mtmp" "$CFG_FILE" || rm -f "$mtmp"
        fi
    fi
    if [ ! -f "$KEYS_FILE" ]; then
        : > "$KEYS_FILE"
        chmod 600 "$KEYS_FILE"
    fi
    if [ ! -s "$STAR_FILE" ] || ! jq -e 'type == "array"' "$STAR_FILE" >/dev/null 2>&1; then
        printf '%s\n' '["BMS_nominalFullPackEnergy","BMS_nominalEnergyRemaining","VAPI_shiftState","GUI_softwareUpdateState","GUI_softwareUpdateVersion","GUI_developerMode","GUI_serviceMode","GUI_serviceModePlus","GUI_factoryMode","GUI_factoryModeLimitOverride"]' > "$STAR_FILE"
    fi
}

cfg_get() {
    local expr="$1" def="$2"
    local val
    val="$(jq -r "$expr" "$CFG_FILE" 2>/dev/null || true)"
    if [ -z "$val" ] || [ "$val" = "null" ]; then
        echo "$def"
    else
        echo "$val"
    fi
}

cfg_update() {
    local jq_expr="$1"
    shift
    local tmp="${CFG_FILE}.tmp.$$"
    jq "$@" "$jq_expr" "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
}

tesla_popup() {
    local msg="$1" color="${2:-#34d399}"
    [ -n "$msg" ] || return 0
    command -v dbus-send >/dev/null 2>&1 || return 0
    local cache="/run/appstore/dbus_popup_arity"
    local arity=""
    [ -r "$cache" ] && arity="$(cat "$cache" 2>/dev/null | tr -d ' \r\n' || true)"
    if [ "$arity" = "2" ]; then
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" >/dev/null 2>&1; then
            return 0
        fi
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" "string:popup" >/dev/null 2>&1; then
            mkdir -p /run/appstore 2>/dev/null && printf '3\n' > "$cache" 2>/dev/null || true
            return 0
        fi
    else
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" "string:popup" >/dev/null 2>&1; then
            mkdir -p /run/appstore 2>/dev/null && printf '3\n' > "$cache" 2>/dev/null || true
            return 0
        fi
        if dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
            --print-reply --reply-timeout=1200 /CenterDisplayDbus \
            com.tesla.CenterDisplayDbus.displayMessage \
            "string:${msg}" "string:${color}" >/dev/null 2>&1; then
            mkdir -p /run/appstore 2>/dev/null && printf '2\n' > "$cache" 2>/dev/null || true
            return 0
        fi
    fi
    return 0
}

read_dv() {
    local svc="$1" key="$2"
    if [ -n "${TOOLBOX_MOCK_DV_FILE:-}" ] && [ -f "$TOOLBOX_MOCK_DV_FILE" ]; then
        jq -r --arg k "$key" '.[$k] // ""' "$TOOLBOX_MOCK_DV_FILE" 2>/dev/null || true
        return 0
    fi
    if [ -x /usr/local/bin/get-local-dv ]; then
        timeout 2 /usr/local/bin/get-local-dv "$svc" "$key" 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n1 || true
    fi
}

read_dv_any() {
    local key="$1" svc="${2:-ALL}" v="" s=""
    if [ -n "${TOOLBOX_MOCK_DV_FILE:-}" ] && [ -f "$TOOLBOX_MOCK_DV_FILE" ]; then
        jq -r --arg k "$key" '.[$k] // ""' "$TOOLBOX_MOCK_DV_FILE" 2>/dev/null || true
        return 0
    fi
    if [ -n "$svc" ] && [ "$svc" != "ALL" ] && [ "$svc" != "auto" ]; then
        v="$(read_dv "$svc" "$key")"
        if [ -n "$v" ] && [ "$v" != "<invalid>" ]; then echo "$v"; return 0; fi
    fi
    for s in CenterDisplay VehicleService CarServer Media Navigation Connectivity; do
        v="$(read_dv "$s" "$key")"
        if [ -n "$v" ] && [ "$v" != "<invalid>" ]; then
            echo "$v"
            return 0
        fi
    done
    if [ -x /usr/local/bin/lv ]; then
        v="$(timeout 1 /usr/local/bin/lv "$key" 1 2>/dev/null | tr -d '\r\n' || true)"
        if [ -n "$v" ] && [ "$v" != "<invalid>" ] && [ "$v" != "@invalid" ]; then
            echo "$v"
            return 0
        fi
    fi
    echo ""
}

read_dv_bool() {
    local key="$1"
    local v
    v="$(read_dv CenterDisplay "$key")"
    if [ "$v" = "true" ]; then echo "true"; else echo "false"; fi
}

write_dv() {
    local key="$1" val="$2"
    if [ -n "${TOOLBOX_MOCK_DV_FILE:-}" ]; then
        local mf="$TOOLBOX_MOCK_DV_FILE"
        [ -s "$mf" ] || printf '{}\n' > "$mf"
        local mt="${mf}.tmp.$$"
        jq --arg k "$key" --arg v "$val" '.[$k] = $v' "$mf" > "$mt" && mv -f "$mt" "$mf"
        return 0
    fi
    if [ -x /usr/local/bin/sdv ]; then
        timeout 4 /usr/local/bin/sdv "$key" "$val" >/dev/null 2>&1 || return 1
        return 0
    fi
    return 1
}

write_dv_any() {
    local key="$1" val="$2" svc="${3:-auto}" ok=0 s=""
    if [ -n "${TOOLBOX_MOCK_DV_FILE:-}" ]; then
        write_dv "$key" "$val"
        return $?
    fi
    if [ -x /usr/local/bin/sdv ]; then
        if timeout 4 /usr/local/bin/sdv "$key" "$val" >/dev/null 2>&1; then
            ok=1
        fi
    fi
    if [ -x /usr/local/bin/set-local-dv ]; then
        if [ -n "$svc" ] && [ "$svc" != "auto" ] && [ "$svc" != "ALL" ]; then
            if timeout 3 /usr/local/bin/set-local-dv "$svc" "$key" "$val" >/dev/null 2>&1; then ok=1; fi
            if [ "$svc" != "CenterDisplay" ]; then
                case "$key" in
                    GUI_*|FEATURE_*) timeout 2 /usr/local/bin/set-local-dv CenterDisplay "$key" "$val" >/dev/null 2>&1 || true ;;
                esac
            fi
        else
            case "$key" in
                GUI_*|FEATURE_*)
                    if timeout 3 /usr/local/bin/set-local-dv CenterDisplay "$key" "$val" >/dev/null 2>&1; then ok=1; fi
                    ;;
                VAPI_*)
                    if timeout 3 /usr/local/bin/set-local-dv VehicleService "$key" "$val" >/dev/null 2>&1; then ok=1; fi
                    timeout 2 /usr/local/bin/set-local-dv CenterDisplay "$key" "$val" >/dev/null 2>&1 || true
                    ;;
                MEDIA_*)
                    if timeout 3 /usr/local/bin/set-local-dv CenterDisplay "$key" "$val" >/dev/null 2>&1; then ok=1; fi
                    timeout 2 /usr/local/bin/set-local-dv Media "$key" "$val" >/dev/null 2>&1 || true
                    ;;
                NAV_*)
                    if timeout 3 /usr/local/bin/set-local-dv CenterDisplay "$key" "$val" >/dev/null 2>&1; then ok=1; fi
                    timeout 2 /usr/local/bin/set-local-dv Navigation "$key" "$val" >/dev/null 2>&1 || true
                    ;;
                *)
                    for s in CenterDisplay VehicleService CarServer; do
                        if timeout 2 /usr/local/bin/set-local-dv "$s" "$key" "$val" >/dev/null 2>&1; then ok=1; fi
                    done
                    ;;
            esac
        fi
    fi
    [ "$ok" -eq 1 ]
}

get_gear() {
    local g=""
    g="$(read_dv VehicleService VAPI_gear)"
    if [ -z "$g" ] || [ "$g" = "<invalid>" ] || [ "$g" = "SNA" ]; then
        g="$(read_dv CenterDisplay GUI_shiftState)"
    fi
    g="$(printf '%s' "$g" | tr -d '"' | tr '[:lower:]' '[:upper:]')"
    case "$g" in
        P|PARK) echo "P" ;;
        D|DRIVE) echo "D" ;;
        R|REVERSE) echo "R" ;;
        N|NEUTRAL) echo "N" ;;
        *) echo "P" ;;
    esac
}

is_shadow_mounted() {
    awk '$2 == "/etc/shadow" {f=1} END {exit !f}' /proc/mounts 2>/dev/null
}

unmount_shadow_overlay() {
    if is_shadow_mounted; then
        umount -l /etc/shadow 2>/dev/null || true
    fi
    rm -f "$OVL_SHADOW" "${OVL_SHADOW}.new" 2>/dev/null || true
}

apply_shadow_overlay() {
    local plain_pwd="$1"
    if ! is_shadow_mounted; then
        cp -p /etc/shadow "$STOCK_SHADOW"
        chmod 600 "$STOCK_SHADOW"
    elif [ ! -f "$STOCK_SHADOW" ]; then
        cp -p /etc/shadow "$STOCK_SHADOW"
        chmod 600 "$STOCK_SHADOW"
    fi

    local hash=""
    hash="$(openssl passwd -6 "$plain_pwd" 2>/dev/null || true)"
    if [ -z "$hash" ]; then
        return 1
    fi
    awk -F: -v OFS=: -v h="$hash" '$1 == "root" { $2 = h } { print }' "$STOCK_SHADOW" > "${OVL_SHADOW}.new"
    chmod 640 "${OVL_SHADOW}.new"
    if is_shadow_mounted; then
        cat "${OVL_SHADOW}.new" > "$OVL_SHADOW"
        rm -f "${OVL_SHADOW}.new"
    else
        mv -f "${OVL_SHADOW}.new" "$OVL_SHADOW"
        mount --bind "$OVL_SHADOW" /etc/shadow
    fi
}

clear_fw_rules() {
    local port="${1:-2222}"
    command -v iptables >/dev/null 2>&1 || return 0
    local i
    for i in 1 2 3 4 5; do iptables -w 2 -D INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break; done
    for i in 1 2 3 4 5; do iptables -w 2 -D INPUT -i wlan+ -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break; done
    for i in 1 2 3 4 5; do iptables -w 2 -D INPUT -i zt+ -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break; done
    for i in 1 2 3 4 5; do iptables -w 2 -D INPUT -i tailscale+ -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break; done
    for i in 1 2 3 4 5; do iptables -w 2 -D INPUT -i eth0 -s 192.168.0.0/16 -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break; done
    for i in 1 2 3 4 5; do iptables -w 2 -D INPUT -i lo -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break; done
}

apply_fw_rules() {
    local ssh_en="$1" fw_en="$2" fw_scope="$3" port="$4"
    command -v iptables >/dev/null 2>&1 || return 0
    clear_fw_rules "$port"
    if [ "$ssh_en" != "true" ]; then
        return 0
    fi
    iptables -w 2 -I INPUT 1 -i lo -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
    if [ "$fw_en" = "true" ]; then
        if [ "$fw_scope" = "all" ]; then
            iptables -w 2 -I INPUT 1 -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
        else
            iptables -w 2 -I INPUT 1 -i eth0 -s 192.168.0.0/16 -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
            iptables -w 2 -I INPUT 1 -i tailscale+ -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
            iptables -w 2 -I INPUT 1 -i zt+ -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
            iptables -w 2 -I INPUT 1 -i wlan+ -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
    fi
}

# --- OTA Pull Blocker & Safe OTA Package Cleaner (100% Zero-Patch + Tesla Official Interlocks) ---
check_ota_flashing_busy() {
    local reason=""
    if command -v curl >/dev/null 2>&1; then
        if curl -sS --noproxy '*' --connect-timeout 1 --max-time 1 "http://127.0.0.1:20564/gostaged%20status" 2>/dev/null | grep -q "gostaged status=in_progress"; then
            reason="gostaged=in_progress"
        elif curl -sS --noproxy '*' --connect-timeout 1 --max-time 1 "http://127.0.0.1:20564/in-syncterm" 2>/dev/null | grep -q "in-syncterm status=true"; then
            reason="in-syncterm=true"
        elif curl -sS --noproxy '*' --connect-timeout 1 --max-time 1 "http://127.0.0.1:28496/gostaged%20status" 2>/dev/null | grep -q "gostaged status=in_progress"; then
            reason="trove-gostaged=in_progress"
        fi
    fi
    if [ -z "$reason" ]; then
        if [ "$(read_dv_bool GUI_softwareUpdateGatewayInProgress)" = "true" ]; then
            reason="GUI_softwareUpdateGatewayInProgress=true"
        else
            local st
            st="$(read_dv CenterDisplay GUI_softwareUpdateState | tr -d '"')"
            case "$st" in
                Installing*|InstallStaged*|InstallInProgress*|InstallWaitingForReboot*)
                    reason="GUI_softwareUpdateState=${st}"
                    ;;
            esac
        fi
    fi
    if [ -n "$reason" ]; then
        echo "$reason"
        return 0
    fi
    return 1
}

clear_ota_fw_rules() {
    command -v iptables >/dev/null 2>&1 || return 0
    local i u
    for u in updater gadget-updater; do
        if id -u "$u" >/dev/null 2>&1; then
            for i in 1 2 3 4 5; do
                iptables -w 2 -D OUTPUT -m owner --uid-owner "$u" ! -o lo ! -d 192.168.90.0/22 -j REJECT 2>/dev/null || break
            done
        fi
    done
    if id -u envoy >/dev/null 2>&1; then
        for i in 1 2 3 4 5; do
            iptables -w 2 -D OUTPUT -m owner --uid-owner envoy -j REJECT 2>/dev/null || break
        done
    fi
}

is_ota_fw_rule_active() {
    command -v iptables >/dev/null 2>&1 || return 1
    if id -u updater >/dev/null 2>&1 && iptables -w 2 -C OUTPUT -m owner --uid-owner updater ! -o lo ! -d 192.168.90.0/22 -j REJECT 2>/dev/null; then
        return 0
    fi
    if id -u envoy >/dev/null 2>&1 && iptables -w 2 -C OUTPUT -m owner --uid-owner envoy -j REJECT 2>/dev/null; then
        return 0
    fi
    return 1
}

sv_state_label() {
    local svc="$1"
    if [ ! -d "/etc/sv/$svc" ] && [ ! -e "/service/$svc" ]; then
        echo "absent"
        return 0
    fi
    if command -v sv >/dev/null 2>&1; then
        local out
        out="$(sv status "$svc" 2>/dev/null || true)"
        case "$out" in
            run:*)  echo "run" ;;
            down:*) echo "down" ;;
            *)      echo "unknown" ;;
        esac
    else
        echo "unknown"
    fi
}

calc_ota_kb() {
    local fw_kb=0 maps_kb=0 k=0 p
    for p in /var/spool/zen-updater /var/spool/updater /var/spool/*-updater-backup-*; do
        if [ -e "$p" ]; then
            k="$(du -sk "$p" 2>/dev/null | awk '{print $1}' || echo 0)"
            case "$k" in ''|*[!0-9]*) k=0 ;; esac
            fw_kb=$((fw_kb + k))
        fi
    done
    for p in \
        /opt/games/usr/iris-cache.ssq.* \
        /opt/games/usr/*.download* \
        /opt/games/usr/*.reconstituted \
        /opt/games/usr/staging/*.download* \
        /home/cid-updater/iris-cache.ssq.* \
        /home/cid-updater/*.download* \
        /home/cid-updater/*.reconstituted \
        /home/cid-updater/staging/*.download*; do
        if [ -e "$p" ]; then
            k="$(du -sk "$p" 2>/dev/null | awk '{print $1}' || echo 0)"
            case "$k" in ''|*[!0-9]*) k=0 ;; esac
            fw_kb=$((fw_kb + k))
        fi
    done
    for p in /opt/games/usr/patch /home/cid-updater/patch; do
        if [ -f "$p" ]; then
            k="$(du -sk "$p" 2>/dev/null | awk '{print $1}' || echo 0)"
            case "$k" in ''|*[!0-9]*) k=0 ;; esac
            fw_kb=$((fw_kb + k))
        fi
    done
    if [ -e /var/spool/gadget-updater ]; then
        k="$(du -sk /var/spool/gadget-updater 2>/dev/null | awk '{print $1}' || echo 0)"
        case "$k" in ''|*[!0-9]*) k=0 ;; esac
        maps_kb="$k"
    fi
    printf '%s %s\n' "$fw_kb" "$maps_kb"
}

perform_safe_ota_clean_internal() {
    local scope="${1:-firmware}"
    local ota_block ota_maps
    ota_block="$(cfg_get 'if .ota_block_enabled == true then "true" else "false" end' 'false')"
    ota_maps="$(cfg_get 'if .ota_block_maps == true then "true" else "false" end' 'false')"

    if command -v sv >/dev/null 2>&1; then
        sv force-stop zen-updater >/dev/null 2>&1 || true
        sv force-stop updater >/dev/null 2>&1 || true
        if [ "$scope" = "all" ]; then
            sv force-stop gadget-updater >/dev/null 2>&1 || true
        fi
    fi

    # Detach any staged offline OTA mount cleanly (same order as Tesla /usr/local/bin/restart-updater)
    if awk '$2 == "/tmp/newusr" {f=1} END {exit !f}' /proc/mounts 2>/dev/null; then
        umount -f /tmp/newusr >/dev/null 2>&1 || true
    fi
    if awk '$2 == "/newusr" {f=1} END {exit !f}' /proc/mounts 2>/dev/null; then
        umount -f /newusr >/dev/null 2>&1 || true
    fi
    if [ -e /dev/mapper/offline-package ] && command -v dmsetup >/dev/null 2>&1; then
        dmsetup remove /dev/mapper/offline-package >/dev/null 2>&1 || true
    fi

    # Clean firmware OTA spool contents (preserving directory structure and NEVER touching /opt/games/usr/appstore!)
    if [ -d /var/spool/zen-updater ]; then
        find /var/spool/zen-updater -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
    fi
    if [ -d /var/spool/updater ]; then
        find /var/spool/updater -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
    fi
    local bdir
    for bdir in /var/spool/*-updater-backup-*; do
        [ -e "$bdir" ] && rm -rf -- "$bdir" 2>/dev/null || true
    done

    # Clean partial secondary OTA downloads (matching Tesla /usr/local/bin/update-cleanup-tasks)
    if [ -x /usr/local/bin/update-cleanup-tasks ]; then
        /usr/local/bin/update-cleanup-tasks clean_up_partial_secondary_files >/dev/null 2>&1 || true
    fi
    rm -f /opt/games/usr/iris-cache.ssq.* \
          /opt/games/usr/*.download* \
          /opt/games/usr/*.reconstituted \
          /opt/games/usr/staging/*.download* \
          /home/cid-updater/iris-cache.ssq.* \
          /home/cid-updater/*.download* \
          /home/cid-updater/*.reconstituted \
          /home/cid-updater/staging/*.download* 2>/dev/null || true
    if [ -f /opt/games/usr/patch ]; then rm -f /opt/games/usr/patch 2>/dev/null || true; fi
    if [ -f /home/cid-updater/patch ]; then rm -f /home/cid-updater/patch 2>/dev/null || true; fi

    if [ "$scope" = "all" ] && [ -d /var/spool/gadget-updater ]; then
        find /var/spool/gadget-updater -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
    fi

    # Reset Tesla touchscreen update notification & progress DataValues
    if [ -x /usr/local/bin/update-progress ]; then
        /usr/local/bin/update-progress reset >/dev/null 2>&1 || true
    else
        write_dv GUI_softwareUpdateStatus "None" || true
        write_dv GUI_softwareUpdateScheduled false || true
        write_dv GUI_softwareUpdateWifiWait false || true
        write_dv GUI_softwareUpdateProgress 0 || true
        write_dv GUI_softwareUpdatePackageDownloadProgress 0 || true
        write_dv GUI_softwareUpdateState "InstallInit" || true
        write_dv GUI_softwareUpdateVersion " " || true
    fi

    # Restore runit service states strictly according to user's persistent OTA block switches
    if command -v sv >/dev/null 2>&1; then
        if [ "$ota_block" = "true" ]; then
            sv down updater-envoy zen-updater updater >/dev/null 2>&1 || true
            touch "$RT_DIR/ota_downed_by_tb" 2>/dev/null || true
            if [ "$ota_maps" = "true" ]; then
                sv down gadget-updater >/dev/null 2>&1 || true
                touch "$RT_DIR/maps_downed_by_tb" 2>/dev/null || true
            elif [ "$scope" = "all" ]; then
                sv up gadget-updater >/dev/null 2>&1 || true
            fi
        else
            sv up updater-envoy zen-updater updater >/dev/null 2>&1 || true
            if [ "$scope" = "all" ]; then
                sv up gadget-updater >/dev/null 2>&1 || true
            fi
        fi
    fi
}

apply_ota_block_runtime() {
    local ota_block="$1" ota_maps="$2" ota_auto_clean="$3"
    if [ "$ota_block" = "true" ]; then
        clear_ota_fw_rules
        if command -v iptables >/dev/null 2>&1; then
            if id -u updater >/dev/null 2>&1; then
                iptables -w 2 -I OUTPUT 1 -m owner --uid-owner updater ! -o lo ! -d 192.168.90.0/22 -j REJECT 2>/dev/null || true
            fi
            if id -u envoy >/dev/null 2>&1; then
                iptables -w 2 -I OUTPUT 1 -m owner --uid-owner envoy -j REJECT 2>/dev/null || true
            fi
            if [ "$ota_maps" = "true" ] && id -u gadget-updater >/dev/null 2>&1; then
                iptables -w 2 -I OUTPUT 1 -m owner --uid-owner gadget-updater ! -o lo ! -d 192.168.90.0/22 -j REJECT 2>/dev/null || true
            fi
        fi

        if ! check_ota_flashing_busy >/dev/null 2>&1; then
            if command -v sv >/dev/null 2>&1; then
                sv down updater-envoy zen-updater updater >/dev/null 2>&1 || true
                touch "$RT_DIR/ota_downed_by_tb" 2>/dev/null || true
                if [ "$ota_maps" = "true" ]; then
                    sv down gadget-updater >/dev/null 2>&1 || true
                    touch "$RT_DIR/maps_downed_by_tb" 2>/dev/null || true
                elif [ -f "$RT_DIR/maps_downed_by_tb" ]; then
                    rm -f "$RT_DIR/maps_downed_by_tb"
                    sv up gadget-updater >/dev/null 2>&1 || true
                fi
            fi
            if [ "$(read_dv_bool GUI_softwareUpdateScheduled)" = "true" ]; then
                write_dv GUI_softwareUpdateScheduled false || true
            fi
            if [ "$(read_dv_bool GUI_softwareUpdateWifiWait)" = "true" ]; then
                write_dv GUI_softwareUpdateWifiWait false || true
            fi
            if [ "$ota_auto_clean" = "true" ] && [ ! -f "$RT_DIR/auto_cleaned_boot" ] && [ "$(get_gear)" = "P" ]; then
                local fkb mkb
                read -r fkb mkb <<< "$(calc_ota_kb)"
                touch "$RT_DIR/auto_cleaned_boot" 2>/dev/null || true
                if [ "${fkb:-0}" -gt 64 ]; then
                    perform_safe_ota_clean_internal "firmware"
                fi
            fi
        fi
    else
        clear_ota_fw_rules
        if [ -f "$RT_DIR/ota_downed_by_tb" ] || [ -f "$RT_DIR/maps_downed_by_tb" ]; then
            rm -f "$RT_DIR/ota_downed_by_tb" "$RT_DIR/maps_downed_by_tb" "$RT_DIR/auto_cleaned_boot"
            if command -v sv >/dev/null 2>&1; then
                sv up updater-envoy zen-updater updater gadget-updater >/dev/null 2>&1 || true
            fi
        fi
    fi
}

apply_passenger_play_mode() {
    local enable="$1"
    if [ "$enable" = "true" ]; then
        write_dv FEATURE_disablePassengerPlay false || true
        write_dv FEATURE_ignorePassengerPlaySeatSensor true || true
        write_dv GUI_arcadePassengerPlayAllowed true || true
        write_dv GUI_theaterIsLimitedToAudioOnly false || true
        write_dv GUI_rearTheaterIsLimitedToAudioOnly false || true
        write_dv GUI_browserIsLimitedToAudioOnly false || true
    else
        write_dv GUI_arcadePassengerPlayAllowed false || true
        write_dv FEATURE_ignorePassengerPlaySeatSensor false || true
        if [ "$(get_gear)" != "P" ]; then
            write_dv GUI_theaterIsLimitedToAudioOnly true || true
            write_dv GUI_rearTheaterIsLimitedToAudioOnly true || true
            write_dv GUI_browserIsLimitedToAudioOnly true || true
        fi
    fi
}

# Reconcile persisted engineering/scene modes on boot, S3 wake, gear shift, or QtCar UI restart
reconcile_persisted_modes() {
    local force_reconcile="${1:-false}"
    local persist_en
    persist_en="$(cfg_get 'if .persist_modes == false then "false" else "true" end' 'true')"
    if [ "$persist_en" != "true" ]; then
        return 0
    fi

    # Fast 0ms path: if NO persisted mode is enabled, skip all ldvs/sdv work!
    local has_any="false"
    has_any="$(jq -r '
        (.persisted_modes // {}) as $pm |
        if (($pm.service_level // "off") != "off")
           or ($pm.GUI_developerMode == true)
           or ($pm.GUI_debugToolsMenu == true)
           or ($pm.GUI_dasDebugOn == true)
           or ($pm.GUI_chromiumDebugLogsEnabled == true)
           or ($pm.GUI_showroomMode == true)
           or ($pm.GUI_arcadePassengerPlayAllowed == true)
           or ($pm.GUI_007Mode == true)
        then "true" else "false" end
    ' "$CFG_FILE" 2>/dev/null || echo "false")"
    if [ "$has_any" != "true" ]; then
        return 0
    fi

    [ -x /usr/local/bin/sdv ] || return 0
    local qt_pid="" prev_qt_pid="" now last_rec=0 cur_g="" prev_g="" pass_want="false"
    qt_pid="$(pgrep -f '/usr/tesla/UI/bin/QtCar' 2>/dev/null | head -n1 || true)"
    [ -n "$qt_pid" ] || return 0

    now="$(date +%s)"
    [ -f "$RT_DIR/last_qtcar.pid" ] && prev_qt_pid="$(cat "$RT_DIR/last_qtcar.pid" 2>/dev/null || true)"
    [ -f "$RT_DIR/modes_reconciled_at" ] && last_rec="$(cat "$RT_DIR/modes_reconciled_at" 2>/dev/null || echo 0)"
    [ -f "$RT_DIR/last_gear" ] && prev_g="$(cat "$RT_DIR/last_gear" 2>/dev/null || true)"
    case "$last_rec" in ''|*[!0-9]*) last_rec=0 ;; esac

    pass_want="$(cfg_get 'if .persisted_modes.GUI_arcadePassengerPlayAllowed == true then "true" else "false" end' 'false')"
    cur_g="$(get_gear)"
    local gear_changed=0
    if [ -n "$prev_g" ] && [ "$cur_g" != "$prev_g" ]; then gear_changed=1; fi
    printf '%s\n' "$cur_g" > "$RT_DIR/last_gear" 2>/dev/null || true

    local min_interval=60
    if [ "$pass_want" = "true" ] && [ "$cur_g" != "P" ]; then
        min_interval=8
    fi
    if [ "$force_reconcile" != "true" ] && [ "$gear_changed" -eq 0 ] && [ "$qt_pid" = "$prev_qt_pid" ] && [ $((now - last_rec)) -lt "$min_interval" ]; then
        return 0
    fi

    local dv_snap=""
    if [ -x /usr/local/bin/ldvs ]; then
        dv_snap="$(timeout 3 /usr/local/bin/ldvs CenterDisplay 2>/dev/null | sed '1s/^[[:space:]]*true[[:space:]]\+//' | grep -E '^(GUI_serviceMode|GUI_serviceModePlus|GUI_developerMode|GUI_debugToolsMenu|GUI_dasDebugOn|GUI_chromiumDebugLogsEnabled|GUI_showroomMode|GUI_arcadePassengerPlayAllowed|GUI_007Mode|FEATURE_disablePassengerPlay|FEATURE_ignorePassengerPlaySeatSensor|GUI_theaterIsLimitedToAudioOnly|GUI_rearTheaterIsLimitedToAudioOnly|GUI_browserIsLimitedToAudioOnly),' || true)"
    fi
    cur_dv_is_true() {
        local val
        val="$(printf '%s\n' "$dv_snap" | awk -F, -v k="$1" '$1 == k {print $2; exit}')"
        [ "$val" = "true" ]
    }
    cur_dv_is_false() {
        local val
        val="$(printf '%s\n' "$dv_snap" | awk -F, -v k="$1" '$1 == k {print $2; exit}')"
        [ "$val" = "false" ]
    }

    local svc_lv
    svc_lv="$(cfg_get '.persisted_modes.service_level // "off"' 'off')"
    if [ "$svc_lv" = "std" ]; then
        if ! cur_dv_is_true GUI_serviceMode; then write_dv GUI_serviceMode true || true; fi
    elif [ "$svc_lv" = "plus" ]; then
        if ! cur_dv_is_true GUI_serviceMode; then write_dv GUI_serviceMode true || true; fi
        if ! cur_dv_is_true GUI_serviceModePlus; then write_dv GUI_serviceModePlus true || true; fi
        if command -v sv >/dev/null 2>&1; then sv up service-ui >/dev/null 2>&1 || true; fi
    fi

    local fk want
    for fk in GUI_developerMode GUI_debugToolsMenu GUI_dasDebugOn GUI_chromiumDebugLogsEnabled GUI_showroomMode GUI_007Mode; do
        want="$(cfg_get "if .persisted_modes.${fk} == true then \"true\" else \"false\" end" 'false')"
        if [ "$want" = "true" ] && ! cur_dv_is_true "$fk"; then
            write_dv "$fk" true || true
        fi
    done

    if [ "$pass_want" = "true" ]; then
        if ! cur_dv_is_false FEATURE_disablePassengerPlay; then write_dv FEATURE_disablePassengerPlay false || true; fi
        if ! cur_dv_is_true FEATURE_ignorePassengerPlaySeatSensor; then write_dv FEATURE_ignorePassengerPlaySeatSensor true || true; fi
        if ! cur_dv_is_true GUI_arcadePassengerPlayAllowed; then write_dv GUI_arcadePassengerPlayAllowed true || true; fi
        if ! cur_dv_is_false GUI_theaterIsLimitedToAudioOnly; then write_dv GUI_theaterIsLimitedToAudioOnly false || true; fi
        if ! cur_dv_is_false GUI_rearTheaterIsLimitedToAudioOnly; then write_dv GUI_rearTheaterIsLimitedToAudioOnly false || true; fi
        if ! cur_dv_is_false GUI_browserIsLimitedToAudioOnly; then write_dv GUI_browserIsLimitedToAudioOnly false || true; fi
    fi

    printf '%s\n' "$qt_pid" > "$RT_DIR/last_qtcar.pid" 2>/dev/null || true
    printf '%s\n' "$now" > "$RT_DIR/modes_reconciled_at" 2>/dev/null || true
}

stop_toolbox_sshd() {
    if [ -f "$SSHD_PID" ]; then
        local p
        p="$(cat "$SSHD_PID" 2>/dev/null || true)"
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            kill "$p" 2>/dev/null || true
            sleep 0.2
            kill -9 "$p" 2>/dev/null || true
        fi
        rm -f "$SSHD_PID"
    fi
    pkill -f "sshd -f $SSHD_CFG" 2>/dev/null || true
    rm -f "$SSHD_CFG_RUN"
}

is_toolbox_sshd_running() {
    if [ -f "$SSHD_PID" ]; then
        local p
        p="$(cat "$SSHD_PID" 2>/dev/null || true)"
        if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

ensure_host_key() {
    if [ ! -f "$HOST_KEY" ]; then
        ssh-keygen -t ed25519 -f "$HOST_KEY" -N '' >/dev/null 2>&1 || true
        chmod 600 "$HOST_KEY" 2>/dev/null || true
        chmod 644 "${HOST_KEY}.pub" 2>/dev/null || true
    fi
}

sync_runtime() {
    local force_modes="${1:-false}"
    init_files
    local now ssh_en port fw_en fw_scope motion_ssh awake_mode awake_exp tp_en tp_pwd tp_exp show_tb show_sw ota_block ota_maps ota_auto_clean
    now="$(date +%s)"
    ssh_en="$(cfg_get 'if .ssh_enabled == true then "true" else "false" end' 'true')"
    port="$(cfg_get '.ssh_port // 2222' '2222')"
    if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1024 ] || [ "$port" -gt 65000 ]; then port=2222; fi
    fw_en="$(cfg_get 'if .fw_enabled == true then "true" else "false" end' 'true')"
    fw_scope="$(cfg_get '.fw_scope // "lan"' 'lan')"
    motion_ssh="$(cfg_get 'if .motion_ssh == true then "true" else "false" end' 'true')"
    awake_mode="$(cfg_get '.awake_mode // 0' '0')"
    awake_exp="$(cfg_get '.awake_expires // 0' '0')"
    tp_en="$(cfg_get 'if .temp_pwd_enabled == true then "true" else "false" end' 'false')"
    tp_pwd="$(cfg_get '.temp_pwd // ""' '')"
    tp_exp="$(cfg_get '.temp_pwd_expires // 0' '0')"
    show_tb="$(cfg_get 'if .show_topbar == false then "false" else "true" end' 'true')"
    show_sw="$(cfg_get 'if .show_switch == false then "false" else "true" end' 'true')"
    ota_block="$(cfg_get 'if .ota_block_enabled == true then "true" else "false" end' 'false')"
    ota_maps="$(cfg_get 'if .ota_block_maps == true then "true" else "false" end' 'false')"
    ota_auto_clean="$(cfg_get 'if .ota_auto_clean == true then "true" else "false" end' 'false')"

    # 1. Auto-expire temporary emergency password
    if [ "$tp_en" = "true" ]; then
        if [ "$ssh_en" != "true" ] || [ -z "$tp_pwd" ] || [ "$now" -ge "${tp_exp:-0}" ]; then
            tp_en="false"
            tp_pwd=""
            tp_exp=0
            cfg_update '.temp_pwd_enabled = false | .temp_pwd = "" | .temp_pwd_expires = 0'
        fi
    fi

    if [ "$tp_en" = "true" ] && [ "$ssh_en" = "true" ]; then
        apply_shadow_overlay "$tp_pwd" || true
    else
        unmount_shadow_overlay
    fi

    # 2. In-motion SSH override (/var/etc/override-ssh honored by /sbin/ssh-config)
    if [ "$motion_ssh" = "true" ] && [ "$ssh_en" = "true" ]; then
        mkdir -p /var/etc
        touch "$OVERRIDE_SSH" 2>/dev/null || true
    else
        rm -f "$OVERRIDE_SSH" 2>/dev/null || true
    fi

    # 3. Owner standalone sshd daemon (zero rootfs patch)
    if [ "$ssh_en" = "true" ] && [ -x /usr/sbin/sshd ]; then
        ensure_host_key
        mkdir -m 700 -p /var/empty /var/run/sshd "$RT_DIR" 2>/dev/null || true
        chmod 600 "$KEYS_FILE" 2>/dev/null || true
        local pwd_opt="no"
        if [ "$tp_en" = "true" ]; then pwd_opt="yes"; fi
        cat > "$SSHD_CFG" <<EOF
Port ${port}
ListenAddress 0.0.0.0
Protocol 2
HostKey ${HOST_KEY}
PidFile ${SSHD_PID}
PermitRootLogin yes
StrictModes no
PubkeyAuthentication yes
AuthorizedKeysFile ${KEYS_FILE}
PasswordAuthentication ${pwd_opt}
PermitEmptyPasswords no
UseDNS no
X11Forwarding no
PrintMotd no
TCPKeepAlive yes
ClientAliveInterval 15
ClientAliveCountMax 4
Subsystem sftp internal-sftp
EOF
        local need_restart=0
        if ! is_toolbox_sshd_running; then
            need_restart=1
        elif [ ! -f "$SSHD_CFG_RUN" ] || ! cmp -s "$SSHD_CFG" "$SSHD_CFG_RUN"; then
            need_restart=1
        fi
        if [ "$need_restart" -eq 1 ]; then
            stop_toolbox_sshd
            if /usr/sbin/sshd -f "$SSHD_CFG" >/dev/null 2>&1; then
                cp -f "$SSHD_CFG" "$SSHD_CFG_RUN"
            fi
        fi
    else
        stop_toolbox_sshd
    fi

    # 4. Dynamic iptables firewall rules
    apply_fw_rules "$ssh_en" "$fw_en" "$fw_scope" "$port"

    # 5. Keep Car Awake lease auto-renewal
    local awake_rem_min=0
    if [ "$awake_mode" = "999" ]; then
        awake_rem_min=999
    elif [ "${awake_exp:-0}" -gt "$now" ]; then
        awake_rem_min=$(( (awake_exp - now + 59) / 60 ))
    else
        if [ "$awake_mode" != "0" ]; then
            awake_mode=0
            awake_exp=0
            cfg_update '.awake_mode = 0 | .awake_expires = 0'
        fi
    fi

    if [ "$awake_rem_min" -gt 0 ] && [ -x /usr/local/bin/keep-ice-alive-permissive ]; then
        local last_p=0
        if [ -f "$AWAKE_LAST_FILE" ]; then
            last_p="$(cat "$AWAKE_LAST_FILE" 2>/dev/null || echo 0)"
        fi
        if [ $((now - last_p)) -ge 600 ]; then
            local req_m=30
            if [ "$awake_rem_min" -lt 30 ] && [ "$awake_rem_min" -ne 999 ]; then req_m="$awake_rem_min"; fi
            /usr/local/bin/keep-ice-alive-permissive "$req_m" "plaidbox-toolbox" >/dev/null 2>&1 || true
            echo "$now" > "$AWAKE_LAST_FILE"
        fi
    fi

    # 5b. Persistent OTA Pull Blocker, Persisted Modes & Custom Studio reconciliation
    apply_ota_block_runtime "$ota_block" "$ota_maps" "$ota_auto_clean"
    reconcile_persisted_modes "$force_modes"
    reconcile_custom_cards "$force_modes"
    cleanup_pair_fw_if_dead

    # 6. Sync Topbar Capsule (/run/appstore/statusbar/tesla.toolbox.json)
    local running_now="false"
    if is_toolbox_sshd_running; then running_now="true"; fi

    local aw_txt="未保活"
    if [ "$awake_rem_min" -eq 999 ]; then aw_txt="持续保活"
    elif [ "$awake_rem_min" -gt 0 ]; then aw_txt="保活${awake_rem_min}m"
    fi

    if [ "$show_tb" = "true" ]; then
        local dot="gray" det="已停止" onl="false" lbl="SSH"
        if [ "$running_now" = "true" ]; then
            dot="green"
            onl="true"
            det=":${port}"
            if [ "$ota_block" = "true" ]; then det="${det} · 禁OTA"; fi
            if [ "$awake_rem_min" -gt 0 ]; then det="${det} · ${aw_txt}"; fi
        elif [ "$ota_block" = "true" ]; then
            lbl="TB"
            dot="amber"
            onl="true"
            det="禁OTA"
            if [ "$awake_rem_min" -gt 0 ]; then det="${det} · ${aw_txt}"; fi
        elif [ "$awake_rem_min" -gt 0 ]; then
            dot="blue"
            onl="true"
            det="${aw_txt}"
        fi
        local stmp="${SB_FILE}.tmp.$$"
        jq -n --arg id "tesla.toolbox" --arg lbl "$lbl" --arg det "$det" \
              --arg tit "特斯拉工程工具箱 · SSH / OTA" \
              --arg sub "端口 :${port} · OTA $([ "$ota_block" = "true" ] && echo 已拦截 || echo 原厂默认) · ${aw_txt}" \
              --arg dot "$dot" --argjson onl "$onl" --arg ts "$(date -Iseconds)" \
              '{app_id:$id, label:$lbl, detail:$det, title:$tit, subtitle:$sub, dot:$dot, online:$onl, theme:"auto", display_mode:"full", anchor:"auto_left", radius:16, show_dot:true, updated_at:$ts}' > "$stmp"
        mv -f "$stmp" "$SB_FILE"
    else
        rm -f "$SB_FILE"
    fi

    # 7. Sync Quick Switch Control Center (/run/appstore/switches/tesla.toolbox.json)
    if [ "$show_sw" = "true" ]; then
        local sw_sub="车主 SSH 服务已停止"
        if [ "$running_now" = "true" ]; then
            sw_sub="运行中 (:${port}) · ${aw_txt}"
        fi
        if [ "$ota_block" = "true" ]; then
            sw_sub="${sw_sub} · 禁OTA"
        fi
        local wtmp="${SW_FILE}.tmp.$$"
        jq -n --arg id "tesla.toolbox" --arg tit "工程工具箱 · 车主 SSH 服务" --arg sub "$sw_sub" \
              --argjson en "$running_now" --arg ts "$(date -Iseconds)" \
              '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$wtmp"
        mv -f "$wtmp" "$SW_FILE"
    else
        rm -f "$SW_FILE"
    fi
    sync_custom_subswitches
}

read_hw_json() {
    local cpu_pct=0 temp_c="" mem_used="0.0" mem_tot="0.0" opt_free="0.0" wifi_ip="" eth_ip="" zt_ip="" ts_ip="" v16=""
    local s1 s2 i1 t1 i2 t2 di dt
    s1="$(awk '/^cpu / {idle=$5+$6; tot=0; for(i=2;i<=NF;i++) tot+=$i; print idle, tot; exit}' /proc/stat 2>/dev/null || echo '0 1')"
    sleep 0.12
    s2="$(awk '/^cpu / {idle=$5+$6; tot=0; for(i=2;i<=NF;i++) tot+=$i; print idle, tot; exit}' /proc/stat 2>/dev/null || echo '0 1')"
    read -r i1 t1 <<< "$s1"
    read -r i2 t2 <<< "$s2"
    di=$((i2 - i1))
    dt=$((t2 - t1))
    if [ "$dt" -gt 0 ]; then
        cpu_pct=$(( (100 * (dt - di)) / dt ))
        if [ "$cpu_pct" -lt 0 ]; then cpu_pct=0; fi
        if [ "$cpu_pct" -gt 100 ]; then cpu_pct=100; fi
    fi

    local f v best=0
    for f in /sys/class/hwmon/hwmon*/temp1_input /sys/class/thermal/thermal_zone*/temp; do
        [ -r "$f" ] || continue
        v="$(cat "$f" 2>/dev/null | tr -dc '0-9' || true)"
        if [ -n "$v" ] && [ "$v" -gt 1000 ] && [ "$v" -lt 130000 ]; then v=$((v / 1000)); fi
        if [ -n "$v" ] && [ "$v" -ge 15 ] && [ "$v" -le 125 ] && [ "$v" -gt "$best" ]; then best="$v"; fi
    done
    if [ "$best" -gt 0 ]; then temp_c="${best}°C"; else temp_c="台架模拟"; fi

    read -r mem_used mem_tot <<< "$(awk '/MemTotal:/{t=$2} /MemAvailable:/{a=$2} END{if(t>0) printf "%.1f %.1f", (t-a)/1048576.0, t/1048576.0; else print "0.0 0.0"}' /proc/meminfo 2>/dev/null || echo '0.0 0.0')"
    opt_free="$(df -Pm /opt/games/usr 2>/dev/null | awk 'NR==2 {printf "%.1f", $4/1024.0}' || echo '0.0')"

    wifi_ip="$(ip -4 addr show dev wlan0 2>/dev/null | awk '/inet / {sub(/\/.*/,"",$2); print $2; exit}' || true)"
    eth_ip="$(ip -4 addr show dev eth0 2>/dev/null | awk '/inet / {sub(/\/.*/,"",$2); print $2; exit}' || true)"
    zt_ip="$(ip -4 addr show 2>/dev/null | awk '/inet .* zt/ {sub(/\/.*/,"",$2); print $2; exit}' || true)"
    ts_ip="$(ip -4 addr show 2>/dev/null | awk '/inet .* tailscale/ {sub(/\/.*/,"",$2); print $2; exit}' || true)"
    if [ -z "$zt_ip" ] && [ -f /opt/games/var/WebApp.zerotier.one/config.json ]; then
        if [ "$(jq -r 'if .enabled == true then "true" else "false" end' /opt/games/var/WebApp.zerotier.one/config.json 2>/dev/null || echo false)" = "true" ]; then
            zt_ip="$(jq -r '.virtual_ip // ""' /opt/games/var/WebApp.zerotier.one/config.json 2>/dev/null || true)"
        fi
    fi

    local lv_cand lv_raw
    v16=""
    for lv_cand in ETH_VC_LVBMS_packVoltage ETH_VC_LVBMS_sumCellVoltageFiltered ETH_VCBATT1_LVBMS_packVoltage VAPI_12VBatteryVoltage VAPI_batteryVoltage VAPI_lvBatteryVoltage; do
        lv_raw=""
        if [ -x /usr/local/bin/lv ]; then
            lv_raw="$(timeout 1 /usr/local/bin/lv "$lv_cand" 1 2>/dev/null | tr -d '"\r\n ' || true)"
        fi
        if [ -z "$lv_raw" ] || [ "$lv_raw" = "<invalid>" ] || [ "$lv_raw" = "@invalid" ] || [ "$lv_raw" = "SNA" ]; then
            lv_raw="$(read_dv CarServer "$lv_cand" | tr -d '"\r\n ')"
        fi
        if [ -z "$lv_raw" ] || [ "$lv_raw" = "<invalid>" ] || [ "$lv_raw" = "@invalid" ] || [ "$lv_raw" = "SNA" ]; then
            lv_raw="$(read_dv VehicleService "$lv_cand" | tr -d '"\r\n ')"
        fi
        if [ -n "$lv_raw" ] && awk -v x="$lv_raw" 'BEGIN{exit !(x ~ /^[0-9]+(\.[0-9]+)?$/ && x+0 > 5.0 && x+0 < 25.0)}'; then
            v16="$(awk -v x="$lv_raw" 'BEGIN{printf "%.2f V", x+0}')"
            break
        fi
    done
    [ -n "$v16" ] || v16="--"

    local cpu_model fw_ver
    cpu_model="$(awk -F: '/model name/ {gsub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || echo 'x86_64')"
    fw_ver="$(cat /etc/tesla-version /etc/product-release 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+(\.[0-9]+)*' | head -n1 || echo '2026.x')"

    jq -n --argjson cpu "$cpu_pct" --arg temp "$temp_c" \
          --arg mu "$mem_used" --arg mt "$mem_tot" --arg of "$opt_free" \
          --arg wip "$wifi_ip" --arg eip "$eth_ip" --arg zip "$zt_ip" --arg tsip "$ts_ip" \
          --arg v16 "$v16" --arg cm "$cpu_model" --arg fw "$fw_ver" \
          '{cpu_pct:$cpu, temp:$temp, mem_used_gb:$mu, mem_total_gb:$mt, opt_free_gb:$of, wifi_ip:$wip, eth_ip:$eip, zt_ip:$zip, ts_ip:$tsip, lv_voltage:$v16, cpu_model:$cm, firmware:$fw}'
}

read_ota_json() {
    local block_en block_maps auto_clean fw_rule="false" busy="false" busy_reason=""
    block_en="$(cfg_get 'if .ota_block_enabled == true then "true" else "false" end' 'false')"
    block_maps="$(cfg_get 'if .ota_block_maps == true then "true" else "false" end' 'false')"
    auto_clean="$(cfg_get 'if .ota_auto_clean == true then "true" else "false" end' 'false')"
    if is_ota_fw_rule_active; then fw_rule="true"; fi
    if busy_reason="$(check_ota_flashing_busy)"; then busy="true"; else busy_reason=""; fi

    local zen_st envoy_st gadget_st
    zen_st="$(sv_state_label zen-updater)"
    if [ "$zen_st" = "absent" ]; then zen_st="$(sv_state_label updater)"; fi
    envoy_st="$(sv_state_label updater-envoy)"
    gadget_st="$(sv_state_label gadget-updater)"

    local ota_snap=""
    if [ -x /usr/local/bin/ldvs ]; then
        ota_snap="$(timeout 2 /usr/local/bin/ldvs CenterDisplay 2>/dev/null | grep -E '^(GUI_softwareUpdateVersion|GUI_softwareUpdateStatus|GUI_softwareUpdateState|GUI_softwareUpdatePackageDownloadProgress|GUI_softwareUpdateScheduled),' || true)"
    fi
    ota_dv() {
        printf '%s\n' "$ota_snap" | awk -F, -v k="$1" '$1 == k {sub(/^[^,]*,/,""); gsub(/^"|"$/,""); print; exit}'
    }
    local tgt_ver upd_st upd_state dl_pct sched_raw sched="false"
    tgt_ver="$(ota_dv GUI_softwareUpdateVersion | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [ "$tgt_ver" = "<invalid>" ]; then tgt_ver=""; fi
    upd_st="$(ota_dv GUI_softwareUpdateStatus)"
    if [ -z "$upd_st" ] || [ "$upd_st" = "<invalid>" ]; then upd_st="None"; fi
    upd_state="$(ota_dv GUI_softwareUpdateState)"
    if [ -z "$upd_state" ] || [ "$upd_state" = "<invalid>" ]; then upd_state="Idle"; fi
    dl_pct="$(ota_dv GUI_softwareUpdatePackageDownloadProgress | tr -dc '0-9')"
    [ -n "$dl_pct" ] || dl_pct=0
    sched_raw="$(ota_dv GUI_softwareUpdateScheduled)"
    if [ "$sched_raw" = "true" ]; then sched="true"; fi

    local fw_kb maps_kb fw_mb maps_mb tot_mb
    read -r fw_kb maps_kb <<< "$(calc_ota_kb)"
    fw_mb="$(awk -v k="${fw_kb:-0}" 'BEGIN{printf "%.1f", k/1024.0}')"
    maps_mb="$(awk -v k="${maps_kb:-0}" 'BEGIN{printf "%.1f", k/1024.0}')"
    tot_mb="$(awk -v a="${fw_kb:-0}" -v b="${maps_kb:-0}" 'BEGIN{printf "%.1f", (a+b)/1024.0}')"

    jq -n \
      --argjson blk "$block_en" --argjson bmap "$block_maps" --argjson ac "$auto_clean" \
      --argjson fwr "$fw_rule" --arg zen "$zen_st" --arg env "$envoy_st" --arg gad "$gadget_st" \
      --argjson busy "$busy" --arg br "$busy_reason" \
      --arg tv "$tgt_ver" --arg ust "$upd_st" --arg ustate "$upd_state" \
      --argjson pct "$dl_pct" --argjson sch "$sched" \
      --arg fmb "$fw_mb" --arg mmb "$maps_mb" --arg tmb "$tot_mb" \
      --argjson fkb "${fw_kb:-0}" --argjson mkb "${maps_kb:-0}" \
      '{
        block_enabled: $blk,
        block_maps: $bmap,
        auto_clean: $ac,
        fw_rule_active: $fwr,
        zen_state: $zen,
        envoy_state: $env,
        gadget_state: $gad,
        flashing_busy: $busy,
        busy_reason: $br,
        target_version: $tv,
        update_status: $ust,
        update_state: $ustate,
        download_pct: $pct,
        scheduled: $sch,
        fw_staged_mb: $fmb,
        maps_staged_mb: $mmb,
        total_staged_mb: $tmb,
        fw_staged_kb: $fkb,
        maps_staged_kb: $mkb
      }'
}

read_keys_json() {
    local out='[]' idx=0 line
    if [ -f "$KEYS_FILE" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            idx=$((idx + 1))
            local trimmed
            trimmed="$(printf '%s' "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
            if [ -z "$trimmed" ] || [[ "$trimmed" == \#* ]]; then continue; fi
            local ktype kbody kcomment preview
            read -r ktype kbody kcomment <<< "$trimmed"
            preview="${ktype} ${kbody:0:18}... ${kcomment:-未命名公钥}"
            out="$(echo "$out" | jq --argjson i "$idx" --arg p "$preview" --arg c "${kcomment:-未命名公钥}" --arg t "$ktype" '. + [{line:$i, preview:$p, comment:$c, type:$t}]')"
        done < "$KEYS_FILE"
    fi
    echo "$out"
}

emit_full_status() {
    local msg="${1:-}"
    sync_runtime
    local now gear ssh_running shadow_on override_on port fw_en fw_scope motion_ssh awake_mode awake_exp awake_rem tp_en tp_pwd tp_exp tp_rem show_tb show_sw
    now="$(date +%s)"
    gear="$(get_gear)"
    if is_toolbox_sshd_running; then ssh_running="true"; else ssh_running="false"; fi
    if is_shadow_mounted; then shadow_on="true"; else shadow_on="false"; fi
    if [ -f "$OVERRIDE_SSH" ]; then override_on="true"; else override_on="false"; fi

    port="$(cfg_get '.ssh_port // 2222' '2222')"
    fw_en="$(cfg_get 'if .fw_enabled == true then "true" else "false" end' 'true')"
    fw_scope="$(cfg_get '.fw_scope // "lan"' 'lan')"
    motion_ssh="$(cfg_get 'if .motion_ssh == true then "true" else "false" end' 'true')"
    awake_mode="$(cfg_get '.awake_mode // 0' '0')"
    awake_exp="$(cfg_get '.awake_expires // 0' '0')"
    awake_rem=0
    if [ "$awake_mode" = "999" ]; then awake_rem=999
    elif [ "${awake_exp:-0}" -gt "$now" ]; then awake_rem=$(( (awake_exp - now + 59) / 60 )); fi

    tp_en="$(cfg_get 'if .temp_pwd_enabled == true then "true" else "false" end' 'false')"
    tp_pwd="$(cfg_get '.temp_pwd // ""' '')"
    tp_exp="$(cfg_get '.temp_pwd_expires // 0' '0')"
    tp_rem=0
    if [ "$tp_en" = "true" ] && [ "${tp_exp:-0}" -gt "$now" ]; then tp_rem=$(( tp_exp - now )); fi

    show_tb="$(cfg_get 'if .show_topbar == false then "false" else "true" end' 'true')"
    show_sw="$(cfg_get 'if .show_switch == false then "false" else "true" end' 'true')"

    # Batch-read all CenterDisplay GUI_* / FEATURE_* mode flags in ONE single ldvs call (~80ms vs 6s!)
    local dv_snap
    dv_snap="$(timeout 3 /usr/local/bin/ldvs CenterDisplay 2>/dev/null | sed '1s/^[[:space:]]*true[[:space:]]\+//' | grep -E '^(GUI_serviceMode|GUI_serviceModePlus|GUI_developerMode|GUI_debugToolsMenu|GUI_dasDebugOn|GUI_chromiumDebugLogsEnabled|GUI_factoryMode|GUI_factoryModeLimitOverride|GUI_showroomMode|GUI_screenCleaningMode|GUI_arcadePassengerPlayAllowed|GUI_007Mode|FEATURE_disablePassengerPlay),' || true)"
    snap_bool() {
        local val
        val="$(printf '%s\n' "$dv_snap" | awk -F, -v k="$1" '$1 == k {print $2; exit}')"
        if [ "$val" = "true" ]; then echo "true"; else echo "false"; fi
    }

    local m_svc m_svcp m_dev m_dbg m_das m_chr m_fac m_fac_ov m_show m_clean m_pass m_pass_dis m_007
    m_svc="$(snap_bool GUI_serviceMode)"
    m_svcp="$(snap_bool GUI_serviceModePlus)"
    m_dev="$(snap_bool GUI_developerMode)"
    m_dbg="$(snap_bool GUI_debugToolsMenu)"
    m_das="$(snap_bool GUI_dasDebugOn)"
    m_chr="$(snap_bool GUI_chromiumDebugLogsEnabled)"
    m_fac="$(snap_bool GUI_factoryMode)"
    m_fac_ov="$(snap_bool GUI_factoryModeLimitOverride)"
    m_show="$(snap_bool GUI_showroomMode)"
    m_clean="$(snap_bool GUI_screenCleaningMode)"
    m_pass="$(snap_bool GUI_arcadePassengerPlayAllowed)"
    m_pass_dis="$(snap_bool FEATURE_disablePassengerPlay)"
    if [ "$m_pass_dis" = "true" ]; then m_pass="false"; fi
    m_007="$(snap_bool GUI_007Mode)"

    local svc_ui_up=0
    if sv status service-ui 2>/dev/null | grep -q '^run:'; then svc_ui_up=1; fi

    local svc_level="off"
    if [ "$m_svcp" = "true" ] || { [ "$m_svc" = "true" ] && [ "$svc_ui_up" -eq 1 ]; }; then svc_level="plus"
    elif [ "$m_svc" = "true" ]; then svc_level="std"; fi

    local hw_j keys_j ota_j persist_modes pm_j
    hw_j="$(read_hw_json)"
    keys_j="$(read_keys_json)"
    ota_j="$(read_ota_json)"
    persist_modes="$(cfg_get 'if .persist_modes == false then "false" else "true" end' 'true')"
    pm_j="$(jq -c '.persisted_modes // {}' "$CFG_FILE" 2>/dev/null || echo '{}')"

    # In non-car test/sim environments without ldvs, reflect persisted_modes cleanly
    if [ ! -x /usr/local/bin/ldvs ] && [ "$persist_modes" = "true" ]; then
        svc_level="$(cfg_get '.persisted_modes.service_level // "off"' 'off')"
        m_dev="$(cfg_get 'if .persisted_modes.GUI_developerMode == true then "true" else "false" end' 'false')"
        m_dbg="$(cfg_get 'if .persisted_modes.GUI_debugToolsMenu == true then "true" else "false" end' 'false')"
        m_das="$(cfg_get 'if .persisted_modes.GUI_dasDebugOn == true then "true" else "false" end' 'false')"
        m_chr="$(cfg_get 'if .persisted_modes.GUI_chromiumDebugLogsEnabled == true then "true" else "false" end' 'false')"
        m_show="$(cfg_get 'if .persisted_modes.GUI_showroomMode == true then "true" else "false" end' 'false')"
        m_pass="$(cfg_get 'if .persisted_modes.GUI_arcadePassengerPlayAllowed == true then "true" else "false" end' 'false')"
        m_007="$(cfg_get 'if .persisted_modes.GUI_007Mode == true then "true" else "false" end' 'false')"
    fi

    local custom_sum='{"count":0,"active_bg":0,"panic_suspended":false,"pinned_switches":0}'
    if [ -s "$CUSTOM_FILE" ]; then
        local abg=0 pf pid
        for pf in "$CUSTOM_BG_DIR"/*.pid; do
            [ -f "$pf" ] || continue
            pid="$(cat "$pf" 2>/dev/null || true)"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then abg=$((abg + 1)); fi
        done
        custom_sum="$(jq -c --argjson abg "$abg" '{
            count: ((.cards // []) | length),
            active_bg: $abg,
            panic_suspended: (.panic_suspended == true),
            pinned_switches: ([(.cards // [])[] | select(.pin_topbar_switch == true)] | length)
        }' "$CUSTOM_FILE" 2>/dev/null || echo '{"count":0,"active_bg":0,"panic_suspended":false,"pinned_switches":0}')"
    fi

    jq -n \
      --arg msg "$msg" --arg gear "$gear" \
      --argjson ssh_en "$(cfg_get 'if .ssh_enabled == true then "true" else "false" end' 'true')" \
      --argjson ssh_run "$ssh_running" --argjson port "$port" \
      --argjson fw_en "$fw_en" --arg fw_scope "$fw_scope" \
      --argjson motion "$motion_ssh" --argjson ov_on "$override_on" \
      --argjson aw_mode "$awake_mode" --argjson aw_rem "$awake_rem" \
      --argjson tp_en "$tp_en" --arg tp_pwd "$tp_pwd" --argjson tp_rem "$tp_rem" --argjson sh_on "$shadow_on" \
      --argjson show_tb "$show_tb" --argjson show_sw "$show_sw" \
      --arg svc_lv "$svc_level" \
      --argjson m_dev "$m_dev" --argjson m_dbg "$m_dbg" --argjson m_das "$m_das" --argjson m_chr "$m_chr" \
      --argjson m_fac "$m_fac" --argjson m_fac_ov "$m_fac_ov" \
      --argjson m_show "$m_show" --argjson m_clean "$m_clean" --argjson m_pass "$m_pass" --argjson m_007 "$m_007" \
      --argjson persist_m "$persist_modes" --argjson pm "$pm_j" \
      --argjson ota "$ota_j" --argjson hw "$hw_j" --argjson keys "$keys_j" \
      --argjson csum "$custom_sum" \
      '{
        ok: true,
        version: "1.2.1",
        message: $msg,
        gear: $gear,
        persist_modes: $persist_m,
        persisted_modes: $pm,
        custom_summary: $csum,
        ssh: {
          enabled: $ssh_en,
          running: $ssh_run,
          port: $port,
          fw_enabled: $fw_en,
          fw_scope: $fw_scope,
          motion_ssh: $motion,
          override_file_active: $ov_on,
          awake_mode: $aw_mode,
          awake_rem_min: $aw_rem,
          temp_pwd_enabled: $tp_en,
          temp_pwd: $tp_pwd,
          temp_pwd_rem_sec: $tp_rem,
          shadow_overlay_mounted: $sh_on,
          show_topbar: $show_tb,
          show_switch: $show_sw,
          keys: $keys
        },
        ota: $ota,
        modes: {
          service_level: $svc_lv,
          developer_mode: $m_dev,
          debug_tools_menu: $m_dbg,
          das_debug: $m_das,
          chromium_logs: $m_chr,
          factory_mode: $m_fac,
          factory_limit_override: $m_fac_ov,
          showroom_mode: $m_show,
          screen_cleaning: $m_clean,
          passenger_arcade: $m_pass,
          mode_007: $m_007
        },
        hw: $hw
      }'
}

# ==============================================================================
# Custom Feature Studio (custom_cards.json), $TB_LIB, URL/USB/QR LAN-Drop Engine
# ==============================================================================

sanitize_card_id() {
    local raw="${1:-}" cid=""
    cid="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9_-]/_/g; s/__\+/_/g; s/^[^a-z0-9]*//; s/_*$//')"
    cid="${cid:0:30}"
    if ! [[ "$cid" =~ ^[a-z0-9][a-z0-9_-]{0,29}$ ]]; then
        local rh
        rh="$(openssl rand -hex 4 2>/dev/null || printf '%04x%04x' "$$" "$RANDOM")"
        cid="card_${rh}"
    fi
    echo "$cid"
}

init_custom_cards() {
    if [ ! -s "$CUSTOM_FILE" ] || ! jq -e 'type == "object" and (.cards | type == "array")' "$CUSTOM_FILE" >/dev/null 2>&1; then
        local ctmp="${CUSTOM_FILE}.init.$$"
        cat > "$ctmp" <<'EOF'
{
  "schema": "plaidbox-tbpack/v1",
  "seed_initialized": true,
  "panic_suspended": false,
  "subscriptions": [],
  "cards": [
    {
      "id": "reload_qtcar",
      "title": "重启中控桌面 (QtCar)",
      "group": "系统与服务",
      "description": "修改配置或挂载后如需重载车机界面，可在此一键软重启 QtCar（屏幕短暂黑屏约 5 秒，不断蓝牙）。不需要可随时删除。",
      "require_park": true,
      "show_persist": false,
      "persist_enabled": false,
      "persist_cmd": "",
      "pin_topbar_switch": false,
      "switch_state": false,
      "switch_on_cmd": "",
      "switch_off_cmd": "",
      "status_cmd": "p=$(pgrep -f '/usr/tesla/UI/bin/QtCar' 2>/dev/null | head -n1 || true)\nif [ -n \"$p\" ]; then echo \"green|运行中 PID $p|中控桌面进程在线\"; else echo \"amber|未检测到|可能正在重启或处于仿真环境\"; fi",
      "params": [],
      "param_values": {},
      "actions": [
        {
          "id": "restart",
          "label": "重启 QtCar",
          "style": "danger",
          "confirm": "确认重启车机中控 UI (QtCar)？屏幕将短暂黑屏约 5 秒。",
          "require_park": true,
          "cmd": "tb_popup 'PlaidBox · 正在软重载中控桌面 (QtCar)...' '#60a5fa'\nnohup /bin/bash -c 'sleep 0.6; sv restart qtcar' >/dev/null 2>&1 </dev/null &\necho '已触发 sv restart qtcar，约 5 秒恢复桌面'"
        }
      ]
    }
  ]
}
EOF
        mv -f "$ctmp" "$CUSTOM_FILE"
    fi
}

write_tb_lib() {
    local ltmp="${CUSTOM_LIB}.tmp.$$"
    cat > "$ltmp" <<EOF
#!/bin/bash
# PlaidBox Toolbox Built-in Custom Script Runtime Library (\$TB_LIB)
export TB_DATA_DIR="${CUSTOM_DATA_DIR}"
export TB_RUN_DIR="${CUSTOM_RT}"
export TB_BG_DIR="${CUSTOM_BG_DIR}"
export TOOLBOX_MOCK_DV_FILE="${TOOLBOX_MOCK_DV_FILE:-}"
mkdir -p "\$TB_DATA_DIR" "\$TB_RUN_DIR" "\$TB_BG_DIR" 2>/dev/null || true

tb_dv_get() {
    local key="\$1" svc="\${2:-ALL}" v="" s=""
    if [ -n "\${TOOLBOX_MOCK_DV_FILE:-}" ] && [ -f "\$TOOLBOX_MOCK_DV_FILE" ]; then
        /bin/cat "\$TOOLBOX_MOCK_DV_FILE" | /usr/bin/jq -r --arg k "\$key" '.[\$k] // ""' 2>/dev/null || true
        return 0
    fi
    if [ -x /usr/local/bin/get-local-dv ]; then
        if [ -n "\$svc" ] && [ "\$svc" != "ALL" ] && [ "\$svc" != "auto" ]; then
            v="\$(timeout 2 /usr/local/bin/get-local-dv "\$svc" "\$key" 2>/dev/null | sed -n "s/.*'\\([^']*\\)'.*/\\1/p" | head -n1 || true)"
            if [ -n "\$v" ] && [ "\$v" != "<invalid>" ]; then echo "\$v"; return 0; fi
        fi
        for s in CenterDisplay VehicleService CarServer Media Navigation Connectivity; do
            v="\$(timeout 2 /usr/local/bin/get-local-dv "\$s" "\$key" 2>/dev/null | sed -n "s/.*'\\([^']*\\)'.*/\\1/p" | head -n1 || true)"
            if [ -n "\$v" ] && [ "\$v" != "<invalid>" ]; then echo "\$v"; return 0; fi
        done
    fi
    if [ -x /usr/local/bin/lv ]; then
        v="\$(timeout 1 /usr/local/bin/lv "\$key" 1 2>/dev/null | tr -d '\\r\\n' || true)"
        if [ -n "\$v" ] && [ "\$v" != "<invalid>" ] && [ "\$v" != "@invalid" ]; then echo "\$v"; return 0; fi
    fi
    echo ""
}

tb_dv_set() {
    local key="\$1" val="\$2" svc="\${3:-auto}" ok=0 s=""
    if [ -n "\${TOOLBOX_MOCK_DV_FILE:-}" ]; then
        [ -s "\$TOOLBOX_MOCK_DV_FILE" ] || printf '{}\\n' > "\$TOOLBOX_MOCK_DV_FILE"
        local mt="\${TOOLBOX_MOCK_DV_FILE}.tmp.\$\$"
        /bin/cat "\$TOOLBOX_MOCK_DV_FILE" | /usr/bin/jq --arg k "\$key" --arg v "\$val" '.[\$k] = \$v' > "\$mt" && mv -f "\$mt" "\$TOOLBOX_MOCK_DV_FILE"
        return 0
    fi
    if [ -x /usr/local/bin/sdv ]; then
        timeout 4 /usr/local/bin/sdv "\$key" "\$val" >/dev/null 2>&1 && ok=1 || true
    fi
    if [ -x /usr/local/bin/set-local-dv ]; then
        if [ -n "\$svc" ] && [ "\$svc" != "auto" ] && [ "\$svc" != "ALL" ]; then
            timeout 3 /usr/local/bin/set-local-dv "\$svc" "\$key" "\$val" >/dev/null 2>&1 && ok=1 || true
        else
            case "\$key" in
                GUI_*|FEATURE_*) timeout 3 /usr/local/bin/set-local-dv CenterDisplay "\$key" "\$val" >/dev/null 2>&1 && ok=1 || true ;;
                VAPI_*)
                    timeout 3 /usr/local/bin/set-local-dv VehicleService "\$key" "\$val" >/dev/null 2>&1 && ok=1 || true
                    timeout 2 /usr/local/bin/set-local-dv CenterDisplay "\$key" "\$val" >/dev/null 2>&1 || true ;;
                MEDIA_*)
                    timeout 3 /usr/local/bin/set-local-dv CenterDisplay "\$key" "\$val" >/dev/null 2>&1 && ok=1 || true
                    timeout 2 /usr/local/bin/set-local-dv Media "\$key" "\$val" >/dev/null 2>&1 || true ;;
                *)
                    for s in CenterDisplay VehicleService CarServer; do
                        timeout 2 /usr/local/bin/set-local-dv "\$s" "\$key" "\$val" >/dev/null 2>&1 && ok=1 || true
                    done ;;
            esac
        fi
    fi
    [ "\$ok" -eq 1 ]
}

tb_popup() {
    local msg="\$1" color="\${2:-#34d399}"
    [ -n "\$msg" ] || return 0
    command -v dbus-send >/dev/null 2>&1 || return 0
    dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
        --print-reply --reply-timeout=1200 /CenterDisplayDbus \
        com.tesla.CenterDisplayDbus.displayMessage \
        "string:\${msg}" "string:\${color}" "string:popup" >/dev/null 2>&1 \
    || dbus-send --system --dest=com.tesla.CenterDisplayDbus --type=method_call \
        --print-reply --reply-timeout=1200 /CenterDisplayDbus \
        com.tesla.CenterDisplayDbus.displayMessage \
        "string:\${msg}" "string:\${color}" >/dev/null 2>&1 || true
}

_tb_bg_clean_name() {
    printf '%s' "\$1" | tr -cd 'A-Za-z0-9_.-'
}

tb_bg_running() {
    local name pfile pid
    name="\$(_tb_bg_clean_name "\$1")"
    [ -n "\$name" ] || return 1
    pfile="\$TB_BG_DIR/\${name}.pid"
    [ -f "\$pfile" ] || return 1
    pid="\$(cat "\$pfile" 2>/dev/null | tr -dc '0-9' || true)"
    if [ -n "\$pid" ] && kill -0 "\$pid" 2>/dev/null; then
        echo "\$pid"
        return 0
    fi
    rm -f "\$pfile" 2>/dev/null || true
    return 1
}

tb_bg_stop() {
    local name pfile pid
    name="\$(_tb_bg_clean_name "\$1")"
    [ -n "\$name" ] || return 0
    pfile="\$TB_BG_DIR/\${name}.pid"
    if [ -f "\$pfile" ]; then
        pid="\$(cat "\$pfile" 2>/dev/null | tr -dc '0-9' || true)"
        if [ -n "\$pid" ] && kill -0 "\$pid" 2>/dev/null; then
            kill -TERM -"\$pid" 2>/dev/null || kill -TERM "\$pid" 2>/dev/null || true
            sleep 0.2
            kill -KILL -"\$pid" 2>/dev/null || kill -KILL "\$pid" 2>/dev/null || true
        fi
        rm -f "\$pfile"
    fi
}

tb_bg_start() {
    local name pfile lfile pid
    name="\$(_tb_bg_clean_name "\$1")"
    shift || true
    [ -n "\$name" ] && [ \$# -gt 0 ] || return 1
    if pid="\$(tb_bg_running "\$name")"; then
        echo "\$pid"
        return 0
    fi
    pfile="\$TB_BG_DIR/\${name}.pid"
    lfile="\$TB_BG_DIR/\${name}.log"
    mkdir -p "\$TB_BG_DIR" 2>/dev/null || true
    (
        exec </dev/null >>"\$lfile" 2>&1 6>&- 7>&- 8>&- 9>&-
        if command -v setsid >/dev/null 2>&1; then
            setsid "\$@" &
        else
            nohup "\$@" &
        fi
        echo "\$!" > "\$pfile"
    )
    sleep 0.1
    cat "\$pfile" 2>/dev/null || true
}

tb_bg_log() {
    local name lfile lines
    name="\$(_tb_bg_clean_name "\$1")"
    lines="\${2:-40}"
    lfile="\$TB_BG_DIR/\${name}.log"
    [ -f "\$lfile" ] && tail -n "\$lines" "\$lfile" || true
}
EOF
    chmod 644 "$ltmp"
    mv -f "$ltmp" "$CUSTOM_LIB"
}

stop_all_custom_bg() {
    local pf pid
    for pf in "$CUSTOM_BG_DIR"/*.pid; do
        [ -f "$pf" ] || continue
        pid="$(cat "$pf" 2>/dev/null | tr -dc '0-9' || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill -TERM -"$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
            sleep 0.15
            kill -KILL -"$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
        fi
        rm -f "$pf"
    done
}

build_param_exports() {
    local card_json="$1" override_json="${2:-}"
    [ -n "$override_json" ] || override_json='{}'
    jq -r --argjson ov "$override_json" '
        (reduce (.params // [])[] as $p ({}; .[$p.key] = ($p.default // ""))) as $defs |
        ($defs + (.param_values // {}) + $ov) | to_entries[] |
        select(.key | test("^[A-Za-z_][A-Za-z0-9_]*$")) |
        "export PARAM_" + (.key | ascii_upcase) + "=" + ((.value | tostring) | @sh)
    ' <<< "$card_json" 2>/dev/null || true
}

run_custom_shell_capture() {
    local card_id="$1" card_json="$2" cmd_str="$3" override_json="${4:-}" timeout_s="${5:-25}"
    [ -n "$override_json" ] || override_json='{}'
    write_tb_lib
    relax_xpin
    local script_f="$CUSTOM_RT/run_${card_id}_$$.sh"
    local exports_code
    exports_code="$(build_param_exports "$card_json" "$override_json")"
    {
        printf '#!/bin/bash\n'
        printf 'exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true\n'
        printf 'export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"\n'
        printf 'export TB_CARD_ID=%q\n' "$card_id"
        printf 'export TB_GEAR=%q\n' "$(get_gear)"
        printf 'source %q\n' "$CUSTOM_LIB"
        [ -n "$exports_code" ] && printf '%s\n' "$exports_code"
        printf '%s\n' "$cmd_str"
    } > "$script_f"
    chmod 700 "$script_f"
    local out_f="$CUSTOM_RT/out_${card_id}_$$.txt"
    local rc=0
    if timeout "$timeout_s" /bin/bash "$script_f" </dev/null >"$out_f" 2>&1 6>&- 7>&- 8>&- 9>&-; then
        rc=0
    else
        rc=$?
    fi
    rm -f "$script_f"
    head -c 16384 "$out_f" 2>/dev/null || true
    rm -f "$out_f"
    return "$rc"
}

probe_one_card_status() {
    local card_json="$1" out_tsv="$2"
    local cid scmd
    cid="$(jq -r '.id // ""' <<< "$card_json")"
    scmd="$(jq -r '.status_cmd // ""' <<< "$card_json")"
    if [ -z "$scmd" ]; then
        printf '%s\tgray\t就绪\t\n' "$cid" > "$out_tsv"
        return 0
    fi
    local raw="" rc=0
    if raw="$(run_custom_shell_capture "$cid" "$card_json" "$scmd" '{}' 2)"; then rc=0; else rc=$?; fi
    local first_line=""
    first_line="$(printf '%s\n' "$raw" | awk 'NF {print; exit}' | tr '\t\r' '  ')"
    local dot="gray" badge="未开启" summary=""
    if [[ "$first_line" == *"|"* ]]; then
        dot="${first_line%%|*}"
        local rest="${first_line#*|}"
        if [[ "$rest" == *"|"* ]]; then
            badge="${rest%%|*}"
            summary="${rest#*|}"
        else
            badge="$rest"
            summary=""
        fi
        case "$dot" in
            green|amber|red|blue|gray) ;;
            *) dot="gray" ;;
        esac
    elif [ -n "$first_line" ]; then
        if [ "$rc" -eq 0 ]; then dot="green"; badge="已就绪"; else dot="gray"; badge="未开启"; fi
        summary="$first_line"
    else
        if [ "$rc" -eq 0 ]; then dot="gray"; badge="就绪"; else dot="amber"; badge="探测超时"; fi
    fi
    printf '%s\t%s\t%s\t%s\n' "$cid" "$dot" "$badge" "$summary" > "$out_tsv"
}

sync_custom_subswitches() {
    init_custom_cards
    local panic
    panic="$(jq -r 'if .panic_suspended == true then "true" else "false" end' "$CUSTOM_FILE" 2>/dev/null || echo false)"
    local keep_ids="|"
    if [ "$panic" != "true" ]; then
        local cjson cid title scmd en="false" sub=""
        while IFS= read -r cjson; do
            [ -n "$cjson" ] || continue
            cid="$(jq -r '.id // ""' <<< "$cjson")"
            [ -n "$cid" ] || continue
            keep_ids="${keep_ids}${cid}|"
            title="$(jq -r '.title // .id' <<< "$cjson")"
            scmd="$(jq -r '.status_cmd // ""' <<< "$cjson")"
            if [ -n "$scmd" ]; then
                local ptmp="$CUSTOM_RT/swp_${cid}_$$.tsv"
                probe_one_card_status "$cjson" "$ptmp"
                local pdot pbadge psum
                IFS=$'\t' read -r _ pdot pbadge psum < "$ptmp" || true
                rm -f "$ptmp"
                if [ "$pdot" = "green" ] || [ "$pdot" = "blue" ]; then en="true"; else en="false"; fi
                sub="${pbadge}${psum:+ · ${psum}}"
            else
                en="$(jq -r 'if .switch_state == true then "true" else "false" end' <<< "$cjson")"
                sub="$(if [ "$en" = "true" ]; then echo "自定义开关已开启"; else echo "自定义开关已关闭"; fi)"
            fi
            local sf="$SWITCHES_DIR/tesla.toolbox__${cid}.json"
            local stmp="${sf}.tmp.$$"
            jq -n --arg id "tesla.toolbox__${cid}" --arg pid "tesla.toolbox" \
                  --arg tit "工具箱 · ${title}" --arg sub "$sub" \
                  --argjson en "$en" --arg ts "$(date -Iseconds)" \
                  '{app_id:$id, parent_app_id:$pid, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$stmp"
            mv -f "$stmp" "$sf"
        done < <(jq -c '(.cards // [])[] | select(.pin_topbar_switch == true)' "$CUSTOM_FILE" 2>/dev/null || true)
    fi

    local f bn sub_id
    for f in "$SWITCHES_DIR"/tesla.toolbox__*.json; do
        [ -f "$f" ] || continue
        bn="$(basename "$f" .json)"
        sub_id="${bn#tesla.toolbox__}"
        if [[ "$keep_ids" != *"|${sub_id}|"* ]]; then
            rm -f "$f"
        fi
    done
}

reconcile_custom_cards() {
    local force_rec="${1:-false}"
    init_custom_cards
    [ ! -f /run/appstore/safe_mode_tripped ] || return 0
    local panic has_p
    panic="$(jq -r 'if .panic_suspended == true then "true" else "false" end' "$CUSTOM_FILE" 2>/dev/null || echo false)"
    [ "$panic" != "true" ] || return 0
    has_p="$(jq -r 'if any((.cards // [])[]; .show_persist == true and .persist_enabled == true) then "true" else "false" end' "$CUSTOM_FILE" 2>/dev/null || echo false)"
    [ "$has_p" = "true" ] || return 0

    local now last_rec=0 qt_pid="" prev_qt="" cur_g="" prev_g=""
    now="$(date +%s)"
    [ -f "$CUSTOM_RT/reconciled_at" ] && last_rec="$(cat "$CUSTOM_RT/reconciled_at" 2>/dev/null || echo 0)"
    case "$last_rec" in ''|*[!0-9]*) last_rec=0 ;; esac
    qt_pid="$(pgrep -f '/usr/tesla/UI/bin/QtCar' 2>/dev/null | head -n1 || true)"
    [ -f "$CUSTOM_RT/last_qt.pid" ] && prev_qt="$(cat "$CUSTOM_RT/last_qt.pid" 2>/dev/null || true)"
    cur_g="$(get_gear)"
    [ -f "$CUSTOM_RT/last_gear" ] && prev_g="$(cat "$CUSTOM_RT/last_gear" 2>/dev/null || true)"
    printf '%s\n' "$cur_g" > "$CUSTOM_RT/last_gear" 2>/dev/null || true

    local gear_changed=0
    if [ -n "$prev_g" ] && [ "$cur_g" != "$prev_g" ]; then gear_changed=1; fi
    if [ "$force_rec" != "true" ] && [ "$gear_changed" -eq 0 ] && [ "$qt_pid" = "$prev_qt" ] && [ $((now - last_rec)) -lt 60 ]; then
        return 0
    fi

    local cjson cid pcmd
    while IFS= read -r cjson; do
        [ -n "$cjson" ] || continue
        cid="$(jq -r '.id // ""' <<< "$cjson")"
        pcmd="$(jq -r 'if (.persist_cmd // "") != "" then .persist_cmd elif (.switch_on_cmd // "") != "" then .switch_on_cmd else ((.actions // [])[0].cmd // "") end' <<< "$cjson")"
        [ -n "$pcmd" ] || continue
        run_custom_shell_capture "$cid" "$cjson" "$pcmd" '{}' 6 >/dev/null 2>&1 || true
    done < <(jq -c '(.cards // [])[] | select(.show_persist == true and .persist_enabled == true)' "$CUSTOM_FILE" 2>/dev/null || true)

    printf '%s\n' "$qt_pid" > "$CUSTOM_RT/last_qt.pid" 2>/dev/null || true
    printf '%s\n' "$now" > "$CUSTOM_RT/reconciled_at" 2>/dev/null || true
}

clear_pair_fw_rules() {
    command -v iptables >/dev/null 2>&1 || return 0
    local iface i
    for iface in wlan+ ve-+ ap+ uap+ zt+ tailscale+ usb+ lo; do
        for i in 1 2 3 4 5; do iptables -w 2 -D INPUT -i "$iface" -p tcp --dport "$PAIR_PORT" -j ACCEPT 2>/dev/null || break; done
    done
}

apply_pair_fw_rules() {
    command -v iptables >/dev/null 2>&1 || return 0
    clear_pair_fw_rules
    local iface
    for iface in lo usb+ tailscale+ zt+ uap+ ap+ ve-+ wlan+; do
        iptables -w 2 -I INPUT 1 -i "$iface" -p tcp --dport "$PAIR_PORT" -j ACCEPT 2>/dev/null || true
    done
}

stage_pair_bin() {
    relax_xpin
    mkdir -p "$CUSTOM_PAIR_DIR"
    if [ ! -f "$APP_PAIR_BIN" ]; then
        return 1
    fi
    if [ -x "$RUN_PAIR_BIN" ] && [ ! "$APP_PAIR_BIN" -nt "$RUN_PAIR_BIN" ]; then
        if "$RUN_PAIR_BIN" --self-test >/dev/null 2>&1; then
            echo "$RUN_PAIR_BIN"
            return 0
        fi
    fi
    local tmp="${RUN_PAIR_BIN}.stage.$$"
    if cp -f "$APP_PAIR_BIN" "$tmp" 2>/dev/null && chmod 755 "$tmp" 2>/dev/null && mv -f "$tmp" "$RUN_PAIR_BIN" 2>/dev/null; then
        if "$RUN_PAIR_BIN" --self-test >/dev/null 2>&1; then
            echo "$RUN_PAIR_BIN"
            return 0
        fi
    fi
    rm -f "$tmp" 2>/dev/null || true
    return 2
}

is_pair_running() {
    if [ -f "$PAIR_PID_FILE" ]; then
        local pid
        pid="$(cat "$PAIR_PID_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

stop_pair_daemon() {
    if [ -f "$PAIR_PID_FILE" ]; then
        local pid
        pid="$(cat "$PAIR_PID_FILE" 2>/dev/null | tr -dc '0-9' || true)"
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            sleep 0.15
            kill -9 "$pid" 2>/dev/null || true
        fi
    fi
    local p opid cmdline
    for p in /proc/[0-9]*; do
        [ -r "$p/cmdline" ] || continue
        opid="${p#/proc/}"
        [ "$opid" = "$$" ] && continue
        cmdline="$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null || true)"
        case "$cmdline" in
            *"$RUN_PAIR_BIN"*|*"toolbox-paird --port $PAIR_PORT"*)
                kill "$opid" 2>/dev/null || true
                sleep 0.1
                kill -9 "$opid" 2>/dev/null || true
                ;;
        esac
    done
    rm -f "$PAIR_PID_FILE" "$PAIR_TOKEN_FILE" "$PAIR_EXP_FILE"
    clear_pair_fw_rules
}

cleanup_pair_fw_if_dead() {
    if [ -f "$PAIR_TOKEN_FILE" ] && ! is_pair_running; then
        rm -f "$PAIR_PID_FILE" "$PAIR_TOKEN_FILE" "$PAIR_EXP_FILE"
        clear_pair_fw_rules
    fi
}

collect_pair_candidates_json() {
    local tok="$1"
    local raw=""
    if [ -n "${TOOLBOX_MOCK_IP_ADDR_FILE:-}" ] && [ -r "${TOOLBOX_MOCK_IP_ADDR_FILE}" ]; then
        raw="$(cat "${TOOLBOX_MOCK_IP_ADDR_FILE}" 2>/dev/null || true)"
    elif command -v ip >/dev/null 2>&1; then
        raw="$(ip -4 -o addr show scope global 2>/dev/null || true)"
    fi
    if [ -z "$raw" ]; then
        echo '[]'
        return 0
    fi
    local tsv
    tsv="$(printf '%s\n' "$raw" | awk '
    {
        iface = $2;
        sub(/:.*/, "", iface);
        ip = "";
        for (i = 1; i <= NF; i++) {
            if ($i == "inet" && (i + 1) <= NF) {
                ip = $(i + 1);
                sub(/\/.*/, "", ip);
                break;
            }
        }
        if (ip == "") next;
        if (ip ~ /^127\./ || ip ~ /^169\.254\./ || ip ~ /^192\.168\.9[0-3]\./) next;
        if (iface ~ /^(lo|wwan|rmnet|ccmni|pdp|cell|ppp|docker|br-|veth|virbr|doip|tunl|sit|can|vcan)/) next;
        if (seen[ip]++) next;
        prio = 50;
        lbl = "局域网 (" iface ")";
        if (iface ~ /^(wlan|wl|ap|uap|ve-)/) { prio = 10; lbl = "手机热点 / Wi-Fi (" iface ")"; }
        else if (iface ~ /^zt/) { prio = 20; lbl = "ZeroTier 专网 (" iface ")"; }
        else if (iface ~ /^tailscale/) { prio = 30; lbl = "Tailscale 专网 (" iface ")"; }
        else if (iface ~ /^(usb|enx|eth[1-9])/) { prio = 40; lbl = "外接网卡 (" iface ")"; }
        printf "%02d\t%s\t%s\t%s\n", prio, ip, iface, lbl;
    }' | sort -t$'\t' -k1,1n -k2,2 || true)"
    if [ -z "$tsv" ]; then
        echo '[]'
        return 0
    fi
    printf '%s\n' "$tsv" | jq -Rsc --arg port "$PAIR_PORT" --arg tok "$tok" '
        split("\n")
        | map(select(length > 0) | split("\t"))
        | map(select(length >= 4) | {
            ip: .[1],
            iface: .[2],
            label: .[3],
            url: ("http://" + .[1] + ":" + $port + "/?t=" + $tok)
        })
    '
}

emit_pair_status() {
    cleanup_pair_fw_if_dead
    if ! is_pair_running; then
        jq -n '{ok:true, active:false, remaining_sec:0, candidates:[], url:"", import_seq:0}'
        return 0
    fi
    local tok exp now rem seq
    tok="$(cat "$PAIR_TOKEN_FILE" 2>/dev/null || true)"
    exp="$(cat "$PAIR_EXP_FILE" 2>/dev/null | tr -dc '0-9' || echo 0)"
    now="$(date +%s)"
    rem=$((exp - now))
    [ "$rem" -gt 0 ] || rem=1
    seq="$(cat "$PAIR_SEQ_FILE" 2>/dev/null | tr -dc '0-9' || echo 0)"
    [ -n "$seq" ] || seq=0
    local cands primary_url=""
    cands="$(collect_pair_candidates_json "$tok")"
    primary_url="$(jq -r '.[0].url // ""' <<< "$cands")"
    jq -n --argjson rem "$rem" --argjson cands "$cands" --arg url "$primary_url" --argjson seq "$seq" --argjson port "$PAIR_PORT" \
        '{ok:true, active:true, port:$port, remaining_sec:$rem, no_lan:($cands | length == 0), candidates:$cands, url:$url, import_seq:$seq}'
}

emit_custom_list() {
    init_custom_cards
    write_tb_lib
    local pdir="$CUSTOM_RT/probes_$$"
    mkdir -p "$pdir"
    local idx=0 cjson
    while IFS= read -r cjson; do
        [ -n "$cjson" ] || continue
        idx=$((idx + 1))
        probe_one_card_status "$cjson" "$pdir/p_${idx}.tsv" &
    done < <(jq -c '(.cards // [])[]' "$CUSTOM_FILE" 2>/dev/null || true)
    wait || true

    local status_map='{}'
    if compgen -G "$pdir/p_*.tsv" >/dev/null 2>&1; then
        status_map="$(cat "$pdir"/p_*.tsv 2>/dev/null | jq -Rn '
            reduce inputs as $line ({};
                ($line | split("\t")) as $p |
                if ($p[0] // "") != "" then
                    .[$p[0]] = { dot: ($p[1] // "gray"), badge: ($p[2] // "就绪"), summary: ($p[3] // "") }
                else . end
            )
        ' 2>/dev/null || echo '{}')"
    fi
    rm -rf "$pdir"

    local last_out='null'
    if [ -s "$LAST_OUT_FILE" ] && jq -e 'type == "object"' "$LAST_OUT_FILE" >/dev/null 2>&1; then
        last_out="$(cat "$LAST_OUT_FILE")"
    fi
    local pair_on="false"
    if is_pair_running; then pair_on="true"; fi

    jq --argjson smap "$status_map" --argjson lo "$last_out" --argjson pon "$pair_on" '
        {
            ok: true,
            panic_suspended: (.panic_suspended == true),
            pair_active: $pon,
            subscriptions: (.subscriptions // []),
            last_output: $lo,
            cards: ((.cards // []) | map(. + { live_status: ($smap[.id] // {dot:"gray", badge:"就绪", summary:""}) }))
        }
    ' "$CUSTOM_FILE"
}

normalize_and_save_single_card() {
    local card_json="$1"
    init_custom_cards
    local raw_id title cid
    raw_id="$(jq -r '.id // ""' <<< "$card_json" 2>/dev/null || true)"
    title="$(jq -r '.title // ""' <<< "$card_json" 2>/dev/null || true)"
    if [ -z "$title" ]; then
        jq -n '{ok:false, message:"卡片标题不能为空"}'
        return 1
    fi
    if [ -n "$raw_id" ]; then
        cid="$(sanitize_card_id "$raw_id")"
    else
        cid="$(sanitize_card_id "$title")"
    fi
    local normalized
    normalized="$(jq -c --arg id "$cid" '{
        id: $id,
        title: (.title | tostring),
        group: ((.group // "自定义功能") | tostring),
        description: ((.description // "") | tostring),
        source_url: ((.source_url // "") | tostring),
        pack_name: ((.pack_name // "") | tostring),
        require_park: (.require_park == true),
        show_persist: (.show_persist == true),
        persist_enabled: (if .show_persist == true then (.persist_enabled == true) else false end),
        persist_cmd: ((.persist_cmd // "") | tostring),
        pin_topbar_switch: (.pin_topbar_switch == true),
        switch_state: (.switch_state == true),
        switch_on_cmd: ((.switch_on_cmd // "") | tostring),
        switch_off_cmd: ((.switch_off_cmd // "") | tostring),
        status_cmd: ((.status_cmd // "") | tostring),
        params: (if (.params | type) == "array" then .params else [] end),
        param_values: (if (.param_values | type) == "object" then .param_values else {} end),
        actions: (if (.actions | type) == "array" then .actions else [] end)
    }' <<< "$card_json" 2>/dev/null || true)"
    if [ -z "$normalized" ]; then
        jq -n '{ok:false, message:"卡片 JSON 格式无效"}'
        return 1
    fi
    local ctmp="${CUSTOM_FILE}.tmp.$$"
    jq --arg id "$cid" --argjson card "$normalized" '
        .cards = (
            if any((.cards // [])[]; .id == $id) then
                (.cards // []) | map(if .id == $id then ($card + {param_values: ((.param_values // {}) + ($card.param_values // {}))}) else . end)
            else
                (.cards // []) + [$card]
            end
        )
    ' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
    sync_custom_subswitches
    jq -n --arg id "$cid" --arg t "$title" '{ok:true, id:$id, message:("已保存自定义功能：" + $t)}'
}

import_pack_json() {
    local raw_json="$1"
    init_custom_cards
    if ! jq -e 'type == "object" or type == "array"' <<< "$raw_json" >/dev/null 2>&1; then
        jq -n '{ok:false, message:"导入内容不是有效的 JSON"}'
        return 1
    fi
    local pack_name source_url subscribe
    pack_name="$(jq -r 'if type == "object" then (.pack_name // .name // "导入功能包") else "导入功能包" end' <<< "$raw_json" 2>/dev/null || echo "导入功能包")"
    source_url="$(jq -r 'if type == "object" then (.source_url // "") else "" end' <<< "$raw_json" 2>/dev/null || echo "")"
    subscribe="$(jq -r 'if type == "object" and .subscribe == true then "true" else "false" end' <<< "$raw_json" 2>/dev/null || echo "false")"

    local cards_arr
    cards_arr="$(jq -c '
        if type == "array" then .
        elif (.cards | type) == "array" then .cards
        elif (.title != null or .actions != null) then [.]
        else [] end
    ' <<< "$raw_json" 2>/dev/null || echo '[]')"

    local cnt=0 imported_ids='[]' cjson
    while IFS= read -r cjson; do
        [ -n "$cjson" ] || continue
        local enriched
        enriched="$(jq -c --arg su "$source_url" --arg pn "$pack_name" '. + {source_url: (.source_url // $su), pack_name: (.pack_name // $pn)}' <<< "$cjson")"
        local res_id
        res_id="$(normalize_and_save_single_card "$enriched" | jq -r 'if .ok == true then .id else "" end' 2>/dev/null || true)"
        if [ -n "$res_id" ]; then
            cnt=$((cnt + 1))
            imported_ids="$(jq -c --arg id "$res_id" '. + [$id]' <<< "$imported_ids")"
        fi
    done < <(jq -c '.[]' <<< "$cards_arr" 2>/dev/null || true)

    if [ "$cnt" -eq 0 ]; then
        jq -n '{ok:false, message:"未在导入包中找到有效的自定义功能卡片"}'
        return 1
    fi

    if [ "$subscribe" = "true" ] && [ -n "$source_url" ]; then
        local sid ts ctmp="${CUSTOM_FILE}.sub.$$"
        sid="sub_$(printf '%s' "$source_url" | openssl dgst -sha256 2>/dev/null | awk '{print substr($NF,1,10)}' || echo "$$")"
        ts="$(date -Iseconds)"
        jq --arg sid "$sid" --arg pn "$pack_name" --arg su "$source_url" --arg ts "$ts" --argjson cids "$imported_ids" '
            .subscriptions = (
                ((.subscriptions // []) | map(select(.url != $su))) + [{
                    id: $sid, name: $pn, url: $su, last_sync: $ts, card_ids: $cids
                }]
            )
        ' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
    fi

    tesla_popup "✓ PlaidBox 工具箱 · 已导入 ${cnt} 个自定义功能" "#34d399"
    jq -n --argjson cnt "$cnt" --arg pn "$pack_name" --argjson ids "$imported_ids" \
        '{ok:true, imported_count:$cnt, ids:$ids, message:("已成功导入 " + ($cnt|tostring) + " 个自定义功能 (" + $pn + ")")}'
}

preview_remote_url_json() {
    local url="$1"
    if ! [[ "$url" =~ ^https?:// ]]; then
        jq -n '{ok:false, message:"仅支持 http:// 或 https:// 链接"}'
        return 1
    fi
    local tmpf="$CUSTOM_RT/url_preview_$$.json"
    if ! curl -fsSL --connect-timeout 6 --max-time 14 --max-filesize 524288 "$url" -o "$tmpf" 2>/dev/null; then
        rm -f "$tmpf"
        jq -n '{ok:false, message:"拉取远程链接失败（请检查车机网络连接或改用手机扫码 5G 代拉）"}'
        return 1
    fi
    if ! jq -e 'type == "object" or type == "array"' "$tmpf" >/dev/null 2>&1; then
        rm -f "$tmpf"
        jq -n '{ok:false, message:"远程链接返回的不是合法的 JSON 功能包"}'
        return 1
    fi
    jq --arg u "$url" '
        (if type == "array" then {name:"远程功能包", cards:.}
         elif (.cards | type) == "array" then {name:(.name // .pack_name // "远程功能包"), cards:.cards}
         elif (.title != null or .actions != null) then {name:(.title // "远程功能卡"), cards:[.]}
         else {name:"", cards:[]} end) as $p |
        if ($p.cards | length) > 0 then
            {ok:true, pack:($p + {url:$u}), message:("解析成功：共 " + (($p.cards|length)|tostring) + " 个功能")}
        else
            {ok:false, message:"JSON 中未包含有效卡片 (cards 或 title/actions)"}
        end
    ' "$tmpf"
    rm -f "$tmpf"
}

do_dv_query() {
    local payload="$1"
    local q raw_q cat star_only svc
    raw_q="$(echo "$payload" | jq -r '.q // ""' 2>/dev/null)"
    q="$(printf '%s' "$raw_q" | tr '[:upper:]' '[:lower:]')"
    cat="$(echo "$payload" | jq -r '.cat // "all"' 2>/dev/null)"
    star_only="$(echo "$payload" | jq -r 'if .star == true then "true" else "false" end' 2>/dev/null)"
    svc="$(echo "$payload" | jq -r '.svc // "ALL"' 2>/dev/null)"

    local star_csv
    star_csv="$(jq -r '.[]' "$STAR_FILE" 2>/dev/null | tr '\n' '|' || true)"

    local tmp_raw="$RT_DIR/dv_raw.$$"
    : > "$tmp_raw"
    if [ -n "${TOOLBOX_MOCK_DV_FILE:-}" ] && [ -f "$TOOLBOX_MOCK_DV_FILE" ]; then
        jq -r 'to_entries[] | "\(.key),\(.value)"' "$TOOLBOX_MOCK_DV_FILE" > "$tmp_raw" 2>/dev/null || true
    elif [ -x /usr/local/bin/ldvs ]; then
        if [ -n "$svc" ] && [ "$svc" != "ALL" ]; then
            timeout 4 /usr/local/bin/ldvs "$svc" 2>/dev/null | sed '1s/^[[:space:]]*true[[:space:]]\+//' > "$tmp_raw" || true
        else
            timeout 6 /usr/local/bin/ldvs 2>/dev/null | sed '1s/^[[:space:]]*true[[:space:]]\+//' > "$tmp_raw" || true
        fi
    fi
    if [ ! -s "$tmp_raw" ] && [ -x /usr/local/bin/get-local-dv ]; then
        local fk fv
        for fk in GUI_developerMode GUI_serviceMode GUI_serviceModePlus GUI_debugToolsMenu GUI_dasDebugOn GUI_factoryMode GUI_factoryModeLimitOverride GUI_softwareUpdateState GUI_softwareUpdateVersion GUI_shiftState VAPI_gear VAPI_12VBatteryVoltage ETH_VC_LVBMS_packVoltage BMS_nominalFullPackEnergy BMS_nominalEnergyRemaining; do
            fv="$(read_dv_any "$fk" "$svc")"
            if [ -n "$fv" ]; then
                printf '%s,%s\n' "$fk" "$fv" >> "$tmp_raw"
            fi
        done
    fi
    # If user searched an exact hidden key name not in ldvs dump, probe get-local-dv directly!
    if [[ "$raw_q" =~ ^[A-Za-z0-9_.-]{3,96}$ ]]; then
        if ! grep -q "^${raw_q}," "$tmp_raw" 2>/dev/null; then
            local direct_v
            direct_v="$(read_dv_any "$raw_q" "$svc")"
            if [ -n "$direct_v" ]; then
                printf '%s,%s\n' "$raw_q" "$direct_v" >> "$tmp_raw"
            fi
        fi
    fi

    awk -v q="$q" -v cat="$cat" -v star_only="$star_only" -v star_csv="|${star_csv}|" '
    BEGIN { total=0; emitted=0 }
    {
        gsub(/\r$/, "")
        pos = index($0, ",")
        if (pos <= 1) next
        k = substr($0, 1, pos - 1)
        v = substr($0, pos + 1)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", k)
        if (k == "" || k == "Name" || k ~ /^true[[:space:]]+Name$/) next
        if (seen[k]) next
        seen[k] = 1
        is_star = (index(star_csv, "|" k "|") > 0) ? 1 : 0
        if (star_only == "true" && !is_star) next
        if (cat != "all" && cat != "star") {
            if (index(k, cat "_") != 1 && index(k, "ETH_" cat "_") != 1) next
        }
        if (q != "" && index(tolower(k), q) == 0 && index(tolower(v), q) == 0) next
        total++
        if (emitted < 120) {
            ro = 0
            if (length(v) > 120) v = substr(v, 1, 117) "..."
            printf "%s\t%s\t%d\t%d\n", k, v, is_star, ro
            emitted++
        }
    }
    END { printf "__TOTAL__\t%d\t0\t0\n", total }
    ' "$tmp_raw" | jq -Rn '
      [inputs | split("\t")] as $rows
      | ($rows | map(select(.[0] == "__TOTAL__")) | .[0][1] // "0" | tonumber) as $tot
      | {
          ok: true,
          total: $tot,
          items: (
            $rows
            | map(select(.[0] != "__TOTAL__" and (.[0] | length) > 0))
            | map({
                k: .[0],
                v: (.[1] // ""),
                star: ((.[2] // "0") == "1"),
                ro: ((.[3] // "1") == "1")
              })
          )
        }
    '
    rm -f "$tmp_raw"
}

init_files
init_custom_cards
CMD="${1:-status}"
ARG="${2:-}"
if [ -z "$ARG" ] && [[ "$CMD" == *" "* ]]; then
    ARG="${CMD#* }"
    CMD="${CMD%% *}"
fi

case "$CMD" in
    tick)
        sync_runtime "false"
        ;;
    tick-s3)
        rm -f "$RT_DIR/last_qtcar.pid" "$RT_DIR/modes_reconciled_at" "$RT_DIR/auto_cleaned_boot"
        sync_runtime "true"
        ;;
    set-ota-block)
        cur="$(cfg_get 'if .ota_block_enabled == true then "true" else "false" end' 'false')"
        val="$cur"
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then val="true"
        elif [ "$ARG" = "off" ] || [ "$ARG" = "false" ]; then val="false"
        else [ "$cur" = "true" ] && val="false" || val="true"; fi
        if [ "$val" = "true" ]; then
            if busy_r="$(check_ota_flashing_busy)"; then
                jq -n --arg r "$busy_r" '{ok:false, message:("安全联锁拦截：车机当前正处于固件刷写阶段 (" + $r + ")，请等待刷写完成后再开启 OTA 拦截")}'
                exit 0
            fi
        fi
        cfg_update '.ota_block_enabled = $v' --argjson v "$val"
        rm -f "$RT_DIR/auto_cleaned_boot"
        emit_full_status "$(if [ "$val" = "true" ]; then echo "已开启 OTA 停止拉取（已挂起更新器并阻断外网拉取，重启持久化生效）"; else echo "已恢复原厂 OTA 拉取（已撤回防火墙阻断并拉起更新服务）"; fi)"
        ;;
    set-ota-block-maps)
        cur="$(cfg_get 'if .ota_block_maps == true then "true" else "false" end' 'false')"
        val="$cur"
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then val="true"
        elif [ "$ARG" = "off" ] || [ "$ARG" = "false" ]; then val="false"
        else [ "$cur" = "true" ] && val="false" || val="true"; fi
        cfg_update '.ota_block_maps = $v' --argjson v "$val"
        emit_full_status "$(if [ "$val" = "true" ]; then echo "已开启地图与游戏资源包更新拦截（已持久化）"; else echo "已恢复导航地图与游戏资源包正常更新"; fi)"
        ;;
    set-ota-auto-clean)
        cur="$(cfg_get 'if .ota_auto_clean == true then "true" else "false" end' 'false')"
        val="$cur"
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then val="true"
        elif [ "$ARG" = "off" ] || [ "$ARG" = "false" ]; then val="false"
        else [ "$cur" = "true" ] && val="false" || val="true"; fi
        cfg_update '.ota_auto_clean = $v' --argjson v "$val"
        rm -f "$RT_DIR/auto_cleaned_boot"
        emit_full_status "$(if [ "$val" = "true" ]; then echo "已开启拦截期间启动自动清理半成品固件包（已持久化）"; else echo "已关闭自动清理半成品固件包"; fi)"
        ;;
    clean-ota)
        scope="firmware"
        if [ "$ARG" = "all" ]; then scope="all"; fi
        cur_g="$(get_gear)"
        if [ "$cur_g" != "P" ]; then
            jq -n --arg g "$cur_g" '{ok:false, message:("安全联锁：当前档位为 " + $g + "，仅允许在驻车 P 档清理已下载的 OTA 包！")}'
            exit 0
        fi
        if busy_r="$(check_ota_flashing_busy)"; then
            jq -n --arg r "$busy_r" '{ok:false, message:("安全拦截：检测到车机正处于固件刷写阶段 (" + $r + ")，为防止变砖已禁止清理 OTA 包！")}'
            exit 0
        fi
        read -r bf_fw bf_maps <<< "$(calc_ota_kb)"
        perform_safe_ota_clean_internal "$scope"
        read -r af_fw af_maps <<< "$(calc_ota_kb)"
        freed_kb=$(( (bf_fw + bf_maps) - (af_fw + af_maps) ))
        if [ "$freed_kb" -lt 0 ]; then freed_kb=0; fi
        freed_mb="$(awk -v k="$freed_kb" 'BEGIN{printf "%.1f", k/1024.0}')"
        tesla_popup "✓ PlaidBox · 已安全清理 OTA 暂存包 (释放 ${freed_mb} MB) 并重置更新角标" "#34d399"
        emit_full_status "已安全清理 OTA 下载暂存包（释放 ${freed_mb} MB，原厂更新提示角标已清除，系统分区与用户数据零触碰）"
        ;;
    set-persist-modes)
        cur="$(cfg_get 'if .persist_modes == false then "false" else "true" end' 'true')"
        val="$cur"
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then val="true"
        elif [ "$ARG" = "off" ] || [ "$ARG" = "false" ]; then val="false"
        else [ "$cur" = "true" ] && val="false" || val="true"; fi
        cfg_update '.persist_modes = $v' --argjson v "$val"
        emit_full_status "$(if [ "$val" = "true" ]; then echo "已开启工程与场景开关重启持久化（重启/S3 唤醒自动恢复）"; else echo "已暂停工程模式自动恢复（SSH 与 OTA 拦截配置仍保持持久化）"; fi)"
        ;;
    switch-status)
        sync_runtime
        running_now="false"
        if is_toolbox_sshd_running; then running_now="true"; fi
        jq -n --argjson en "$running_now" '{ok:true, enabled:$en}'
        ;;
    status)
        emit_full_status ""
        ;;
    toggle-ssh|statusbar-toggle|switch-toggle)
        cur="$(cfg_get 'if .ssh_enabled == true then "true" else "false" end' 'true')"
        nxt="true"
        if [ "$cur" = "true" ]; then nxt="false"; fi
        cfg_update '.ssh_enabled = $v' --argjson v "$nxt"
        emit_full_status "$(if [ "$nxt" = "true" ]; then echo "已启动车主独立 SSH 服务"; else echo "已停止车主独立 SSH 服务并回收防火墙规则"; fi)"
        ;;
    switch-on)
        cfg_update '.ssh_enabled = true'
        emit_full_status "已启动车主独立 SSH 服务"
        ;;
    switch-off)
        cfg_update '.ssh_enabled = false'
        emit_full_status "已停止车主独立 SSH 服务"
        ;;
    set-fw)
        val="false"
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then val="true"; fi
        cfg_update '.fw_enabled = $v' --argjson v "$val"
        emit_full_status "$(if [ "$val" = "true" ]; then echo "已动态放行 iptables SSH 防火墙端口"; else echo "已移除防火墙放行规则，恢复原厂 DROP"; fi)"
        ;;
    set-fw-scope)
        sc="lan"
        if [ "$ARG" = "all" ]; then sc="all"; fi
        cfg_update '.fw_scope = $s' --arg s "$sc"
        emit_full_status "已更新防火墙放行范围：$(if [ "$sc" = "all" ]; then echo "全网卡"; else echo "仅 Wi-Fi + ZeroTier 局域网"; fi)"
        ;;
    set-motion)
        val="false"
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then val="true"; fi
        cfg_update '.motion_ssh = $v' --argjson v "$val"
        emit_full_status "$(if [ "$val" = "true" ]; then echo "已写入 /var/etc/override-ssh（挂 D/R 档不断连）"; else echo "已删除 /var/etc/override-ssh（恢复仅 P 档 SSH）"; fi)"
        ;;
    set-awake)
        mins="${ARG:-0}"
        if ! [[ "$mins" =~ ^[0-9]+$ ]]; then mins=0; fi
        now="$(date +%s)"
        exp=0
        if [ "$mins" -eq 999 ]; then exp=9999999999
        elif [ "$mins" -gt 0 ]; then exp=$((now + mins * 60)); fi
        cfg_update '.awake_mode = $m | .awake_expires = $e' --argjson m "$mins" --argjson e "$exp"
        rm -f "$AWAKE_LAST_FILE"
        emit_full_status "$(if [ "$mins" -eq 0 ]; then echo "已关闭锁车防休眠"; elif [ "$mins" -eq 999 ]; then echo "已开启持续防休眠自动续租"; else echo "已开启锁车防休眠 (${mins} 分钟)"; fi)"
        ;;
    set-temp-pwd)
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then
            rand_hex="$(openssl rand -hex 3 2>/dev/null | tr '[:lower:]' '[:upper:]' || echo '7A9F2C')"
            tp="PB-${rand_hex}"
            exp=$(( $(date +%s) + 1800 ))
            cfg_update '.temp_pwd_enabled = true | .temp_pwd = $p | .temp_pwd_expires = $e' --arg p "$tp" --argjson e "$exp"
            emit_full_status "已开启 30 分钟临时密码登录（到期自动卸载 /etc/shadow 内存覆盖）"
        else
            cfg_update '.temp_pwd_enabled = false | .temp_pwd = "" | .temp_pwd_expires = 0'
            emit_full_status "已关闭临时密码并卸载 /etc/shadow 内存覆盖，恢复纯公钥认证"
        fi
        ;;
    import-usb-keys)
        imported=0
        usb_roots=()
        for ur in /mnt/usb /mnt/media /mnt/lightshow /media /run/media; do
            [ -d "$ur" ] && usb_roots+=("$ur")
        done
        if [ "${#usb_roots[@]}" -gt 0 ]; then
            while IFS= read -r kf; do
                [ -f "$kf" ] || continue
                while IFS= read -r kline || [ -n "$kline" ]; do
                    kline="$(printf '%s' "$kline" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
                    if [[ "$kline" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+)[[:space:]]+[A-Za-z0-9+/=]{20,} ]]; then
                        if ! grep -Fxq "$kline" "$KEYS_FILE" 2>/dev/null; then
                            printf '%s\n' "$kline" >> "$KEYS_FILE"
                            imported=$((imported + 1))
                        fi
                    fi
                done < "$kf"
            done < <(find "${usb_roots[@]}" -maxdepth 3 \( -name TeslaCam -o -name SavedClips -o -name SentryClips -o -name RecentClips -o -name dashcam-ecryptfs \) -prune -o -type f \( -name 'authorized_keys' -o -name '*.pub' \) -print 2>/dev/null || true)
        fi
        chmod 600 "$KEYS_FILE" 2>/dev/null || true
        emit_full_status "$(if [ "$imported" -gt 0 ]; then echo "已从 U 盘成功导入 ${imported} 把 SSH 公钥"; else echo "未在手套箱 U 盘 (/mnt/usb 或 /media) 中发现新的 *.pub 或 authorized_keys 公钥"; fi)"
        ;;
    add-key-b64)
        kline="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null | tr -d '\r\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
        if [[ "$kline" =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp[0-9]+)[[:space:]]+[A-Za-z0-9+/=]{20,} ]]; then
            if ! grep -Fxq "$kline" "$KEYS_FILE" 2>/dev/null; then
                printf '%s\n' "$kline" >> "$KEYS_FILE"
                chmod 600 "$KEYS_FILE" 2>/dev/null || true
            fi
            emit_full_status "已将 SSH 公钥写入持久化保险箱"
        else
            jq -n '{ok:false, message:"公钥格式无效（必须以 ssh-ed25519 / ssh-rsa / ecdsa-sha2-nistp256 开头）"}'
        fi
        ;;
    del-key)
        lno="${ARG:-0}"
        if [[ "$lno" =~ ^[0-9]+$ ]] && [ "$lno" -ge 1 ]; then
            awk -v n="$lno" 'NR != n { print }' "$KEYS_FILE" > "${KEYS_FILE}.tmp.$$" && mv -f "${KEYS_FILE}.tmp.$$" "$KEYS_FILE"
            chmod 600 "$KEYS_FILE" 2>/dev/null || true
            emit_full_status "已移除第 ${lno} 条公钥"
        else
            jq -n '{ok:false, message:"无效密钥行号"}'
        fi
        ;;
    set-surface)
        s_key="${ARG%%=*}"
        s_val="${ARG#*=}"
        bval="false"
        if [ "$s_val" = "true" ] || [ "$s_val" = "on" ]; then bval="true"; fi
        if [ "$s_key" = "topbar" ]; then
            cfg_update '.show_topbar = $v' --argjson v "$bval"
        elif [ "$s_key" = "switch" ]; then
            cfg_update '.show_switch = $v' --argjson v "$bval"
        fi
        emit_full_status "已更新多栖入口联动设置"
        ;;
    set-service-mode)
        case "$ARG" in
            off)
                cfg_update '.persisted_modes.service_level = "off"'
                write_dv GUI_serviceModePlus false || true
                write_dv GUI_serviceMode false || true
                sv down service-ui >/dev/null 2>&1 || true
                emit_full_status "已退出服务模式（已同步更新持久化状态）"
                ;;
            std)
                cfg_update '.persisted_modes.service_level = "std"'
                write_dv GUI_serviceModePlus false || true
                sv down service-ui >/dev/null 2>&1 || true
                write_dv GUI_serviceMode true || true
                emit_full_status "已开启标准服务模式 (GUI_serviceMode=true · 已持久化)"
                ;;
            plus)
                cfg_update '.persisted_modes.service_level = "plus"'
                write_dv GUI_serviceMode true || true
                write_dv GUI_serviceModePlus true || true
                sv up service-ui >/dev/null 2>&1 || true
                emit_full_status "已开启服务模式 + Odin service-ui 工程服务（已持久化）"
                ;;
            *)
                jq -n '{ok:false, message:"未知服务模式级别"}'
                ;;
        esac
        ;;
    set-flag)
        fk="${ARG%%=*}"
        fv="${ARG#*=}"
        bval="false"
        if [ "$fv" = "true" ] || [ "$fv" = "on" ] || [ "$fv" = "1" ]; then bval="true"; fi
        case "$fk" in
            GUI_arcadePassengerPlayAllowed)
                cfg_update ".persisted_modes.GUI_arcadePassengerPlayAllowed = \$v" --argjson v "$bval"
                apply_passenger_play_mode "$bval"
                if [ "$bval" = "true" ]; then
                    emit_full_status "已开启副驾行车娱乐解锁（已解除国行 FEATURE 限制、免副驾座椅感应，并同步放行行车游戏/剧院/浏览器视频）"
                else
                    emit_full_status "已关闭副驾行车娱乐解锁（已同步更新持久化状态）"
                fi
                ;;
            GUI_developerMode|GUI_debugToolsMenu|GUI_dasDebugOn|GUI_chromiumDebugLogsEnabled|GUI_showroomMode|GUI_007Mode)
                cfg_update ".persisted_modes.${fk} = \$v" --argjson v "$bval"
                write_dv "$fk" "$bval" || true
                emit_full_status "已设置 ${fk} = ${bval}（重启持久化已保存）"
                ;;
            GUI_debugMenuMode|GUI_screenCleaningMode)
                write_dv "$fk" "$bval" || true
                emit_full_status "已设置 ${fk} = ${bval}（仅本次会话生效）"
                ;;
            *)
                jq -n --arg k "$fk" '{ok:false, message:("不允许修改该标志位: " + $k)}'
                ;;
        esac
        ;;
    set-factory-mode)
        if [ "$ARG" = "on" ] || [ "$ARG" = "true" ]; then
            cur_g="$(get_gear)"
            if [ "$cur_g" != "P" ]; then
                jq -n --arg g "$cur_g" '{ok:false, message:("安全联锁：当前档位为 " + $g + "，仅允许在驻车 P 档开启工厂模式！")}'
                exit 0
            fi
            # Safety guardrail: ALWAYS assert LimitOverride BEFORE FactoryMode (never touches Gateway EEPROM)
            # Note: QtCar intentionally restarts its UI process to enter Factory UI when GUI_factoryMode flips.
            write_dv GUI_factoryModeLimitOverride true || true
            tesla_popup "⚠️ PlaidBox · 正在切换工厂模式 UI (防限速保护已置位 · 约 5 秒重载桌面)" "#fbbf24"
            nohup /bin/bash -c 'sleep 0.5; /usr/local/bin/sdv GUI_factoryMode true >/dev/null 2>&1 || true' >/dev/null 2>&1 </dev/null &
            emit_full_status "已置位防限速保护并触发工厂模式 UI 切换（QtCar 将自动重载约 5 秒）"
        else
            write_dv GUI_factoryModeLimitOverride false || true
            tesla_popup "✓ PlaidBox · 正在退出工厂模式并恢复原厂桌面..." "#34d399"
            nohup /bin/bash -c 'sleep 0.5; /usr/local/bin/sdv GUI_factoryMode false >/dev/null 2>&1 || true' >/dev/null 2>&1 </dev/null &
            emit_full_status "已安全退出工厂模式并还原限速覆盖标志"
        fi
        ;;
    panic-reset)
        for k in GUI_factoryModeLimitOverride GUI_serviceModePlus GUI_serviceMode GUI_developerMode GUI_debugToolsMenu GUI_debugMenuMode GUI_dasDebugOn GUI_chromiumDebugLogsEnabled GUI_showroomMode GUI_screenCleaningMode GUI_arcadePassengerPlayAllowed GUI_007Mode; do
            write_dv "$k" false || true
        done
        apply_passenger_play_mode false
        sv down service-ui >/dev/null 2>&1 || true
        cfg_update '
            .temp_pwd_enabled = false | .temp_pwd = "" | .temp_pwd_expires = 0
            | .persisted_modes = {
                service_level: "off",
                GUI_developerMode: false,
                GUI_debugToolsMenu: false,
                GUI_dasDebugOn: false,
                GUI_chromiumDebugLogsEnabled: false,
                GUI_showroomMode: false,
                GUI_arcadePassengerPlayAllowed: false,
                GUI_007Mode: false
              }
        '
        unmount_shadow_overlay
        # Emergency safety kill-switch for Custom Studio: stop all custom daemons, close QR port, suspend auto-persist (preserve card definitions!)
        stop_all_custom_bg
        stop_pair_daemon
        if [ -s "$CUSTOM_FILE" ]; then
            ctmp="${CUSTOM_FILE}.panic.$$"
            jq '.panic_suspended = true | .cards = ((.cards // []) | map(.switch_state = false))' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
        fi
        rm -f "$SWITCHES_DIR"/tesla.toolbox__*.json 2>/dev/null || true
        if [ "$(read_dv_bool GUI_factoryMode)" = "true" ]; then
            write_dv GUI_factoryMode false || true
        fi
        tesla_popup "✓ PlaidBox 工程工具箱 · 已一键恢复原厂安全态（已挂起自定义后台进程与自动维持）" "#34d399"
        emit_full_status "已退出全部工程/工厂/调试模式、撤销临时密码，并已停止全部自定义后台进程与自动维持（卡片配置已安全保留）"
        ;;
    reload-ui)
        cur_g="$(get_gear)"
        if [ "$cur_g" != "P" ]; then
            jq -n --arg g "$cur_g" '{ok:false, message:("安全联锁：当前档位为 " + $g + "，仅允许在驻车 P 档重载中控桌面！")}'
            exit 0
        fi
        tesla_popup "PlaidBox · 正在执行 3 秒极速软重载中控桌面..." "#60a5fa"
        nohup /bin/bash -c 'sleep 0.7; sv restart qtcar' >/dev/null 2>&1 </dev/null &
        jq -n '{ok:true, message:"已安全触发中控桌面软重载 (sv restart qtcar)，约 3~5 秒完成"}'
        ;;
    reboot-cid)
        cur_g="$(get_gear)"
        if [ "$cur_g" != "P" ]; then
            jq -n --arg g "$cur_g" '{ok:false, message:("安全联锁：当前档位为 " + $g + "，仅允许在驻车 P 档重启车机！")}'
            exit 0
        fi
        tesla_popup "PlaidBox · 正在安全触发完整重启车机电脑 (CID)..." "#fbbf24"
        nohup /bin/bash -c 'sleep 0.9; /usr/local/bin/emit-reboot-cid || reboot' >/dev/null 2>&1 </dev/null &
        jq -n '{ok:true, message:"已触发完整车机重启 (emit-reboot-cid)，重启后将自动回归原厂内存状态"}'
        ;;
    restart-updater)
        if [ -x /usr/local/bin/emit-restart-updater ]; then
            /usr/local/bin/emit-restart-updater >/dev/null 2>&1 || true
        else
            sv restart updater >/dev/null 2>&1 || true
        fi
        tesla_popup "✓ PlaidBox · 已重启 OTA 软件更新服务" "#34d399"
        jq -n '{ok:true, message:"已重启 OTA 软件更新服务"}'
        ;;
    reset-network)
        sv restart connman >/dev/null 2>&1 || true
        tesla_popup "✓ PlaidBox · 已重载车机网络服务栈" "#34d399"
        jq -n '{ok:true, message:"已发送网络栈重载指令"}'
        ;;
    screenshot)
        ts="$(date +'%Y%m%d_%H%M%S')"
        fn="tesla_${ts}.png"
        local_dst="$SHOT_DIR/$fn"
        ok_shot=0
        if [ -x /usr/bin/imlib2_grab ]; then
            if DISPLAY=:0.0 /usr/bin/imlib2_grab "$local_dst" >/dev/null 2>&1 && [ -s "$local_dst" ]; then
                ok_shot=1
            fi
        fi
        if [ "$ok_shot" -eq 0 ] && [ -x /usr/local/bin/screenshot ]; then
            /usr/local/bin/screenshot "plaidbox-${ts}" >/dev/null 2>&1 || true
            latest_s="$(ls -t /home/tesla/.Tesla/data/screenshots/*plaidbox-${ts}*.png 2>/dev/null | head -n1 || true)"
            if [ -n "$latest_s" ] && [ -s "$latest_s" ]; then
                cp -f "$latest_s" "$local_dst"
                ok_shot=1
            fi
        fi
        if [ "$ok_shot" -eq 1 ]; then
            kb="$(( ($(wc -c < "$local_dst" 2>/dev/null || echo 0) + 1023) / 1024 ))"
            usb_saved=""
            for ud in /mnt/usb /mnt/media/* /mnt/lightshow /media/* /media; do
                [ -d "$ud" ] && [ -w "$ud" ] || continue
                fst="$(df -PT "$ud" 2>/dev/null | awk 'NR==2{print $2}' || true)"
                [ "$fst" = "tmpfs" ] && continue
                mkdir -p "$ud/PlaidBox_Screenshots" 2>/dev/null || true
                if cp -f "$local_dst" "$ud/PlaidBox_Screenshots/$fn" 2>/dev/null; then
                    usb_saved="$ud/PlaidBox_Screenshots/$fn"
                    break
                fi
            done
            if [ -n "$usb_saved" ]; then
                tesla_popup "✓ 车机无损截图已存至 U 盘: ${usb_saved} (${kb} KB)" "#34d399"
                jq -n --arg p "$usb_saved" --arg lp "$local_dst" --argjson kb "$kb" \
                    '{ok:true, path:$p, local_path:$lp, size_kb:$kb, message:("截图已保存至 U 盘 " + $p + " (" + ($kb|tostring) + " KB)")}'
            else
                tesla_popup "✓ 车机无损截图已保存: ${local_dst} (${kb} KB)" "#34d399"
                jq -n --arg p "$local_dst" --argjson kb "$kb" \
                    '{ok:true, path:$p, local_path:$p, size_kb:$kb, message:("未检测到可写 U 盘，截图已存至 " + $p + " (" + ($kb|tostring) + " KB)")}'
            fi
        else
            jq -n '{ok:false, message:"截屏失败：未找到 imlib2_grab 或 X11 显示未就绪"}'
        fi
        ;;
    clean-cache)
        before_kb="$(df -Pk /opt/games/usr 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
        rm -rf /tmp/plaidbox-install.* /tmp/plaidbox-*.tmp 2>/dev/null || true
        rm -rf /home/tesla-cef/*/Cache/* /home/tesla-cef/*/Code\ Cache/* 2>/dev/null || true
        rm -rf /home/tesla/.cache/mesa_shader_cache/* 2>/dev/null || true
        for lf in /var/log/appstore-*.log; do
            [ -f "$lf" ] || continue
            lsz="$(wc -c < "$lf" 2>/dev/null || echo 0)"
            if [ "$lsz" -gt 2097152 ]; then
                tail -c 262144 "$lf" > "${lf}.trim" && mv -f "${lf}.trim" "$lf" || true
            fi
        done
        after_kb="$(df -Pk /opt/games/usr 2>/dev/null | awk 'NR==2{print $4}' || echo 0)"
        freed_kb=$((after_kb - before_kb))
        if [ "$freed_kb" -lt 0 ]; then freed_kb=0; fi
        tesla_popup "✓ PlaidBox · 已完成着色器、浏览器缓存与超大日志清理" "#34d399"
        jq -n --argjson fk "$freed_kb" '{ok:true, freed_kb:$fk, message:("缓存清理完成（/opt 净增可用 " + ($fk|tostring) + " KB）")}'
        ;;
    popup-b64)
        pmsg="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        if [ -n "$pmsg" ]; then
            tesla_popup "$pmsg" "#34d399"
            jq -n --arg m "$pmsg" '{ok:true, message:("已发送原生车机弹窗: " + $m)}'
        else
            jq -n '{ok:false, message:"弹窗内容不能为空"}'
        fi
        ;;
    dv-query-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        do_dv_query "$payload"
        ;;
    dv-get-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        dk="$(echo "$payload" | jq -r '.k // ""' 2>/dev/null)"
        dsvc="$(echo "$payload" | jq -r '.svc // "ALL"' 2>/dev/null)"
        if [ -z "$dk" ]; then
            jq -n '{ok:false, message:"信号名不能为空"}'
            exit 0
        fi
        dv_full="$(read_dv_any "$dk" "$dsvc")"
        jq -n --arg k "$dk" --arg v "$dv_full" --arg s "$dsvc" '{ok:true, k:$k, v:$v, svc:$s}'
        ;;
    dv-set-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        dk="$(echo "$payload" | jq -r '.k // ""' 2>/dev/null)"
        dv="$(echo "$payload" | jq -r '.v // ""' 2>/dev/null)"
        dsvc="$(echo "$payload" | jq -r '.svc // "auto"' 2>/dev/null)"
        if ! [[ "$dk" =~ ^[A-Za-z0-9_.-]{1,128}$ ]]; then
            jq -n --arg k "$dk" '{ok:false, message:("无效信号名: " + $k)}'
            exit 0
        fi
        if write_dv_any "$dk" "$dv" "$dsvc"; then
            nv="$(read_dv_any "$dk" "$dsvc")"
            jq -n --arg k "$dk" --arg v "${nv:-$dv}" --arg s "$dsvc" \
                '{ok:true, k:$k, v:$v, svc:$s, message:("已双通道写入 " + $k + " = " + $v)}'
        else
            jq -n --arg k "$dk" '{ok:false, message:("DataValue 写入失败（未找到 sdv/set-local-dv 或写入被拒）：" + $k)}'
        fi
        ;;
    dv-star-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        dk="$(echo "$payload" | jq -r '.k // ""' 2>/dev/null)"
        if [ -n "$dk" ]; then
            tmp="${STAR_FILE}.tmp.$$"
            jq --arg k "$dk" 'if index($k) != null then map(select(. != $k)) else . + [$k] end' "$STAR_FILE" > "$tmp" && mv -f "$tmp" "$STAR_FILE"
        fi
        jq -n --argjson stars "$(cat "$STAR_FILE")" '{ok:true, stars:$stars}'
        ;;
    custom-list)
        emit_custom_list
        ;;
    custom-export-json)
        init_custom_cards
        cat "$CUSTOM_FILE"
        ;;
    custom-save-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        normalize_and_save_single_card "$payload"
        ;;
    custom-save-file)
        if [ -f "$ARG" ]; then
            normalize_and_save_single_card "$(cat "$ARG")"
        else
            jq -n '{ok:false, message:"保存文件不存在"}'
        fi
        ;;
    custom-delete-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        cid="$(echo "$payload" | jq -r '.id // ""' 2>/dev/null)"
        if [ -z "$cid" ]; then
            jq -n '{ok:false, message:"缺少卡片 ID"}'
            exit 0
        fi
        ctmp="${CUSTOM_FILE}.del.$$"
        jq --arg id "$cid" '.cards = ((.cards // []) | map(select(.id != $id)))' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
        rm -f "$SWITCHES_DIR/tesla.toolbox__${cid}.json" 2>/dev/null || true
        jq -n --arg id "$cid" '{ok:true, id:$id, message:"已删除自定义功能卡片"}'
        ;;
    custom-delete-file)
        if [ -f "$ARG" ]; then
            cid="$(jq -r '.id // ""' "$ARG" 2>/dev/null || true)"
            if [ -n "$cid" ]; then
                ctmp="${CUSTOM_FILE}.del.$$"
                jq --arg id "$cid" '.cards = ((.cards // []) | map(select(.id != $id)))' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
                rm -f "$SWITCHES_DIR/tesla.toolbox__${cid}.json" 2>/dev/null || true
                jq -n --arg id "$cid" '{ok:true, id:$id, message:"已从车机删除该自定义卡片"}'
            else
                jq -n '{ok:false, message:"缺少卡片 ID"}'
            fi
        else
            jq -n '{ok:false, message:"请求文件不存在"}'
        fi
        ;;
    custom-toggle-persist-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        cid="$(echo "$payload" | jq -r '.id // ""' 2>/dev/null)"
        en="$(echo "$payload" | jq -r 'if .enabled == true then "true" else "false" end' 2>/dev/null)"
        ctmp="${CUSTOM_FILE}.per.$$"
        jq --arg id "$cid" --argjson en "$en" '
            .cards = ((.cards // []) | map(if .id == $id and .show_persist == true then .persist_enabled = $en else . end))
        ' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
        if [ "$en" = "true" ]; then
            reconcile_custom_cards "true"
            jq -n '{ok:true, message:"已开启该卡片的重启/唤醒自动维持"}'
        else
            jq -n '{ok:true, message:"已关闭该卡片的自动维持"}'
        fi
        ;;
    custom-toggle-pin-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        cid="$(echo "$payload" | jq -r '.id // ""' 2>/dev/null)"
        en="$(echo "$payload" | jq -r 'if .enabled == true then "true" else "false" end' 2>/dev/null)"
        ctmp="${CUSTOM_FILE}.pin.$$"
        jq --arg id "$cid" --argjson en "$en" '
            .cards = ((.cards // []) | map(if .id == $id then .pin_topbar_switch = $en else . end))
        ' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
        sync_custom_subswitches
        jq -n --argjson en "$en" '{ok:true, message:(if $en then "已钉入车机顶栏「快捷开关中心」" else "已从车机顶栏开关中心移除" end)}'
        ;;
    custom-run-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        cid="$(echo "$payload" | jq -r '.id // ""' 2>/dev/null)"
        aid="$(echo "$payload" | jq -r '.action_id // ""' 2>/dev/null)"
        pkey="$(echo "$payload" | jq -r '.param_key // ""' 2>/dev/null)"
        pvals="$(echo "$payload" | jq -c 'if (.param_values | type) == "object" then .param_values else {} end' 2>/dev/null || echo '{}')"
        cjson="$(jq -c --arg id "$cid" '(.cards // [])[] | select(.id == $id)' "$CUSTOM_FILE" 2>/dev/null | head -n1 || true)"
        if [ -z "$cjson" ]; then
            jq -n '{ok:false, message:"未找到对应自定义卡片"}'
            exit 0
        fi
        # Persist updated inline parameter values on the card
        if [ "$pvals" != "{}" ]; then
            ctmp="${CUSTOM_FILE}.pv.$$"
            jq --arg id "$cid" --argjson pv "$pvals" '
                .cards = ((.cards // []) | map(if .id == $id then .param_values = ((.param_values // {}) + $pv) else . end))
            ' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
            cjson="$(jq -c --arg id "$cid" '(.cards // [])[] | select(.id == $id)' "$CUSTOM_FILE" 2>/dev/null | head -n1 || true)"
        fi
        ctitle="$(jq -r '.title // .id' <<< "$cjson")"
        card_park="$(jq -r 'if .require_park == true then "true" else "false" end' <<< "$cjson")"
        act_label="" act_cmd="" act_park="false"
        if [ -n "$pkey" ]; then
            act_label="切换 ${pkey}"
            act_cmd="$(jq -r --arg pk "$pkey" '(.params // [])[] | select(.key == $pk) | .on_change_cmd // ""' <<< "$cjson" | head -n1 || true)"
            if [ -z "$act_cmd" ]; then
                jq -n '{ok:true, message:"参数已保存"}'
                exit 0
            fi
        else
            act_obj="$(jq -c --arg aid "$aid" '((.actions // [])[] | select(.id == $aid)) // ((.actions // [])[0] // null)' <<< "$cjson" | head -n1 || true)"
            if [ -z "$act_obj" ] || [ "$act_obj" = "null" ]; then
                jq -n '{ok:false, message:"该卡片未配置可执行按钮命令"}'
                exit 0
            fi
            act_label="$(jq -r '.label // "执行"' <<< "$act_obj")"
            act_cmd="$(jq -r '.cmd // ""' <<< "$act_obj")"
            act_park="$(jq -r 'if .require_park == true then "true" else "false" end' <<< "$act_obj")"
        fi
        if [ "$card_park" = "true" ] || [ "$act_park" = "true" ]; then
            cur_g="$(get_gear)"
            if [ "$cur_g" != "P" ]; then
                jq -n --arg g "$cur_g" '{ok:false, message:("安全联锁：当前档位为 " + $g + "，该自定义功能仅允许在驻车 P 档执行！")}'
                exit 0
            fi
        fi
        t0_ms="$(date +%s%3N 2>/dev/null || echo 0)"
        run_out=""
        run_rc=0
        if run_out="$(run_custom_shell_capture "$cid" "$cjson" "$act_cmd" "$pvals" 25)"; then run_rc=0; else run_rc=$?; fi
        t1_ms="$(date +%s%3N 2>/dev/null || echo 0)"
        dur_ms=0
        if [[ "$t0_ms" =~ ^[0-9]+$ ]] && [[ "$t1_ms" =~ ^[0-9]+$ ]] && [ "$t1_ms" -ge "$t0_ms" ]; then
            dur_ms=$((t1_ms - t0_ms))
        fi
        lo_tmp="${LAST_OUT_FILE}.tmp.$$"
        jq -n --arg ts "$(date +'%H:%M:%S')" --arg cid "$cid" --arg ct "$ctitle" \
              --arg al "$act_label" --argjson rc "$run_rc" --argjson dur "$dur_ms" --arg out "$run_out" \
              '{ts:$ts, card_id:$cid, card_title:$ct, action_label:$al, exit_code:$rc, duration_ms:$dur, output:$out}' > "$lo_tmp"
        mv -f "$lo_tmp" "$LAST_OUT_FILE"
        sync_custom_subswitches
        ok_b="false"
        if [ "$run_rc" -eq 0 ]; then ok_b="true"; fi
        jq -n --argjson ok "$ok_b" --argjson rc "$run_rc" --argjson dur "$dur_ms" \
              --arg out "$run_out" --argjson lo "$(cat "$LAST_OUT_FILE")" \
              --arg msg "$(if [ "$run_rc" -eq 0 ]; then echo "✓ ${ctitle} · ${act_label} 执行完成 (${dur_ms}ms)"; else echo "✗ ${ctitle} · ${act_label} 退出码 ${run_rc}"; fi)" \
              '{ok:$ok, exit_code:$rc, duration_ms:$dur, output:$out, last_output:$lo, message:$msg}'
        ;;
    subswitch-toggle|subswitch-on|subswitch-off)
        sub_id="${ARG:-}"
        sub_act="${CMD#subswitch-}"
        cjson="$(jq -c --arg id "$sub_id" '(.cards // [])[] | select(.id == $id)' "$CUSTOM_FILE" 2>/dev/null | head -n1 || true)"
        if [ -z "$cjson" ]; then
            jq -n --arg id "$sub_id" '{ok:false, message:("未找到子开关卡片: " + $id)}'
            exit 0
        fi
        panic_s="$(jq -r 'if .panic_suspended == true then "true" else "false" end' "$CUSTOM_FILE" 2>/dev/null || echo false)"
        if [ "$panic_s" = "true" ]; then
            tesla_popup "⚠️ 工具箱安全总闸已挂起自定义开关，请先在工具箱解除挂起" "#fbbf24"
            jq -n '{ok:false, message:"安全总闸已挂起自定义功能"}'
            exit 0
        fi
        card_park="$(jq -r 'if .require_park == true then "true" else "false" end' <<< "$cjson")"
        if [ "$card_park" = "true" ] && [ "$(get_gear)" != "P" ]; then
            tesla_popup "⚠️ 该自定义开关仅限驻车 P 档切换" "#fbbf24"
            jq -n '{ok:false, message:"仅限驻车 P 档切换"}'
            exit 0
        fi
        cur_en="false"
        if [ -f "$SWITCHES_DIR/tesla.toolbox__${sub_id}.json" ]; then
            cur_en="$(jq -r 'if .enabled == true then "true" else "false" end' "$SWITCHES_DIR/tesla.toolbox__${sub_id}.json" 2>/dev/null || echo false)"
        else
            cur_en="$(jq -r 'if .switch_state == true then "true" else "false" end' <<< "$cjson")"
        fi
        tgt="true"
        if [ "$sub_act" = "on" ]; then tgt="true"
        elif [ "$sub_act" = "off" ]; then tgt="false"
        else [ "$cur_en" = "true" ] && tgt="false" || tgt="true"; fi

        scmd=""
        if [ "$tgt" = "true" ]; then
            scmd="$(jq -r 'if (.switch_on_cmd // "") != "" then .switch_on_cmd else ((.actions // [])[0].cmd // "") end' <<< "$cjson")"
        else
            scmd="$(jq -r 'if (.switch_off_cmd // "") != "" then .switch_off_cmd elif ((.actions // []) | length) > 1 then (.actions[1].cmd // "") else ((.actions // [])[0].cmd // "") end' <<< "$cjson")"
        fi
        ctitle="$(jq -r '.title // .id' <<< "$cjson")"
        if [ -n "$scmd" ]; then
            run_custom_shell_capture "$sub_id" "$cjson" "$scmd" '{}' 10 >/dev/null 2>&1 || true
        fi
        ctmp="${CUSTOM_FILE}.sws.$$"
        jq --arg id "$sub_id" --argjson en "$tgt" '
            .cards = ((.cards // []) | map(if .id == $id then .switch_state = $en else . end))
        ' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
        sync_custom_subswitches
        tesla_popup "PlaidBox 工具箱 · ${ctitle} 已$([ "$tgt" = "true" ] && echo 开启 || echo 关闭)" "#34d399"
        jq -n --arg id "$sub_id" --argjson en "$tgt" '{ok:true, id:$id, enabled:$en}'
        ;;
    custom-preview-url-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        u="$(echo "$payload" | jq -r '.url // ""' 2>/dev/null)"
        preview_remote_url_json "$u"
        ;;
    custom-preview-url-file)
        if [ -f "$ARG" ]; then
            u="$(jq -r '.url // ""' "$ARG" 2>/dev/null || true)"
            preview_remote_url_json "$u"
        else
            jq -n '{ok:false, message:"URL 请求文件不存在"}'
        fi
        ;;
    custom-import-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        import_pack_json "$payload"
        ;;
    custom-import-file)
        if [ -f "$ARG" ]; then
            import_pack_json "$(cat "$ARG")"
        else
            jq -n '{ok:false, message:"导入文件不存在"}'
        fi
        ;;
    custom-sync-sub-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        su="$(echo "$payload" | jq -r '.url // ""' 2>/dev/null)"
        prev="$(preview_remote_url_json "$su" || true)"
        if [ "$(jq -r 'if .ok == true then "true" else "false" end' <<< "$prev" 2>/dev/null || echo false)" = "true" ]; then
            imp_payload="$(jq -c '.pack + {source_url: .pack.url, pack_name: .pack.name, subscribe: true}' <<< "$prev")"
            import_pack_json "$imp_payload"
        else
            echo "$prev"
        fi
        ;;
    custom-del-sub-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        su="$(echo "$payload" | jq -r '.url // ""' 2>/dev/null)"
        ctmp="${CUSTOM_FILE}.dsub.$$"
        jq --arg su "$su" '.subscriptions = ((.subscriptions // []) | map(select(.url != $su)))' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
        jq -n '{ok:true, message:"已取消该远程功能包订阅（已导入卡片仍保留）"}'
        ;;
    custom-usb-scan)
        usb_files='[]'
        for ud in /mnt/usb/PlaidBox_Toolbox /mnt/media/*/PlaidBox_Toolbox /mnt/lightshow/PlaidBox_Toolbox /media/*/PlaidBox_Toolbox /media/PlaidBox_Toolbox; do
            [ -d "$ud" ] || continue
            for jf in "$ud"/*.json; do
                [ -f "$jf" ] || continue
                fn="$(basename "$jf")"
                cnt="$(jq -r 'if type == "array" then length elif (.cards | type) == "array" then (.cards | length) elif .title != null then 1 else 0 end' "$jf" 2>/dev/null || echo 0)"
                pname="$(jq -r 'if type == "object" then (.name // .pack_name // .title // "") else "" end' "$jf" 2>/dev/null || true)"
                [ "$cnt" -gt 0 ] || continue
                usb_files="$(jq -c --arg p "$jf" --arg fn "$fn" --arg pn "${pname:-$fn}" --argjson c "$cnt" '. + [{path:$p, filename:$fn, name:$pn, count:$c}]' <<< "$usb_files")"
            done
        done
        jq -n --argjson files "$usb_files" '{ok:true, files:$files}'
        ;;
    custom-usb-import-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        fp="$(echo "$payload" | jq -r '.path // ""' 2>/dev/null)"
        if [ -f "$fp" ]; then
            import_pack_json "$(cat "$fp")"
        else
            jq -n '{ok:false, message:"U 盘功能包文件不存在"}'
        fi
        ;;
    custom-usb-export)
        init_custom_cards
        ts="$(date +'%Y%m%d_%H%M%S')"
        fn="plaidbox-toolbox-pack-${ts}.tbpack.json"
        saved=""
        for ud in /mnt/usb /mnt/media/* /mnt/lightshow /media/* /media; do
            [ -d "$ud" ] && [ -w "$ud" ] || continue
            fst="$(df -PT "$ud" 2>/dev/null | awk 'NR==2{print $2}' || true)"
            [ "$fst" = "tmpfs" ] && continue
            mkdir -p "$ud/PlaidBox_Toolbox" 2>/dev/null || true
            if jq '{schema:"plaidbox-tbpack/v1", name:"PlaidBox 工具箱本地备份", exported_at:(now | todate), cards:(.cards // [])}' "$CUSTOM_FILE" > "$ud/PlaidBox_Toolbox/$fn" 2>/dev/null; then
                saved="$ud/PlaidBox_Toolbox/$fn"
                break
            fi
        done
        if [ -n "$saved" ]; then
            tesla_popup "✓ 自定义功能已备份至 U 盘: ${saved}" "#34d399"
            jq -n --arg p "$saved" '{ok:true, path:$p, message:("已备份全部自定义功能至 U 盘：" + $p)}'
        else
            jq -n '{ok:false, message:"未检测到可写 U 盘 (/mnt/usb 或 /media)"}'
        fi
        ;;
    custom-clear-output)
        rm -f "$LAST_OUT_FILE"
        jq -n '{ok:true, message:"已清空输出日志"}'
        ;;
    custom-resume-panic)
        ctmp="${CUSTOM_FILE}.res.$$"
        jq '.panic_suspended = false' "$CUSTOM_FILE" > "$ctmp" && mv -f "$ctmp" "$CUSTOM_FILE"
        sync_custom_subswitches
        reconcile_custom_cards "true"
        jq -n '{ok:true, message:"已解除安全挂起，恢复自定义卡片自动维持与顶栏开关"}'
        ;;
    pair-start)
        stop_pair_daemon
        if [ ! -f "$APP_PAIR_BIN" ]; then
            jq -n --arg b "$APP_PAIR_BIN" '{ok:false, message:("缺少手机配对组件 toolbox-paird: " + $b)}'
            exit 0
        fi
        pair_bin=""
        if ! pair_bin="$(stage_pair_bin)" || [ -z "$pair_bin" ]; then
            jq -n --arg b "$RUN_PAIR_BIN" '{ok:false, message:("手机配对组件预检失败 (tmpfs staging / xpin): " + $b)}'
            exit 0
        fi
        relax_xpin
        tok="$(openssl rand -hex 12 2>/dev/null || printf '%08x%08x' "$$" "$(date +%s)")"
        ttl=180
        exp=$(( $(date +%s) + ttl ))
        printf '%s\n' "$tok" > "$PAIR_TOKEN_FILE"
        printf '%s\n' "$exp" > "$PAIR_EXP_FILE"
        [ -f "$PAIR_SEQ_FILE" ] || printf '0\n' > "$PAIR_SEQ_FILE"
        : > "$CUSTOM_PAIR_DIR/paird.log"
        apply_pair_fw_rules
        (
            exec </dev/null >>"$CUSTOM_PAIR_DIR/paird.log" 2>&1 6>&- 7>&- 8>&- 9>&-
            setsid "$pair_bin" \
                --port "$PAIR_PORT" \
                --token "$tok" \
                --ttl "$ttl" \
                --web-root "$APP_ROOT/http" \
                --helper "$APP_ROOT/backend/helper.sh" \
                --pid-file "$PAIR_PID_FILE" \
                --seq-file "$PAIR_SEQ_FILE" \
                --tmp-dir "$CUSTOM_PAIR_DIR" &
        )
        for _i in 1 2 3 4 5 6; do
            is_pair_running && break
            sleep 0.1
        done
        if ! is_pair_running; then
            perr="$(tail -n 2 "$CUSTOM_PAIR_DIR/paird.log" 2>/dev/null | tr '\r\n' ' ' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
            stop_pair_daemon
            jq -n --arg e "${perr:-bind/exec error}" '{ok:false, message:("手机配对端口启动失败: " + $e)}'
            exit 0
        fi
        emit_pair_status
        ;;
    pair-stop)
        stop_pair_daemon
        jq -n '{ok:true, active:false, message:"已关闭手机扫码配对端口并回收防火墙规则"}'
        ;;
    pair-status)
        emit_pair_status
        ;;
    on-stop|on-uninstall)
        port="$(cfg_get '.ssh_port // 2222' '2222')"
        stop_toolbox_sshd
        stop_all_custom_bg
        stop_pair_daemon
        unmount_shadow_overlay
        clear_fw_rules "$port"
        if [ "$CMD" = "on-uninstall" ]; then
            clear_ota_fw_rules
            if [ -f "$RT_DIR/ota_downed_by_tb" ] || [ -f "$RT_DIR/maps_downed_by_tb" ]; then
                sv up updater-envoy zen-updater updater gadget-updater >/dev/null 2>&1 || true
            fi
            rm -f "$OVERRIDE_SSH" 2>/dev/null || true
        fi
        rm -f "$SB_FILE" "$SW_FILE" "$SWITCHES_DIR"/tesla.toolbox__*.json
        rm -rf "$RT_DIR" "$CUSTOM_RT" 2>/dev/null || true
        jq -n '{ok:true, app_id:"tesla.toolbox", stopped:true}'
        ;;
    *)
        emit_full_status ""
        ;;
esac
