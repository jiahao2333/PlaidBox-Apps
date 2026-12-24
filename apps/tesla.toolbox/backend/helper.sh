#!/bin/bash
# PlaidBox Tesla Engineering Toolbox (tesla.toolbox) v1.1.2 — Real-Firmware L4 Backend Helper
# Zero rootfs patch: all persistent state in /opt/games/var/WebApp.tesla.toolbox, all runtime in /run/appstore/toolbox-sshd
set -euo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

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

DATA_DIR="/opt/games/var/WebApp.tesla.toolbox"
CFG_FILE="$DATA_DIR/config.json"
KEYS_FILE="$DATA_DIR/authorized_keys"
HOST_KEY_DIR="$DATA_DIR/host_keys"
HOST_KEY="$HOST_KEY_DIR/ssh_host_ed25519_key"
STAR_FILE="$DATA_DIR/starred_dvs.json"
SHOT_DIR="$DATA_DIR/screenshots"

RT_DIR="/run/appstore/toolbox-sshd"
SSHD_CFG="$RT_DIR/sshd_config"
SSHD_CFG_RUN="$RT_DIR/sshd_config.running"
SSHD_PID="$RT_DIR/sshd.pid"
STOCK_SHADOW="$RT_DIR/stock_shadow"
OVL_SHADOW="$RT_DIR/shadow"
AWAKE_LAST_FILE="$RT_DIR/awake_last_ping"
OVERRIDE_SSH="/var/etc/override-ssh"

SB_FILE="/run/appstore/statusbar/tesla.toolbox.json"
SW_FILE="/run/appstore/switches/tesla.toolbox.json"

mkdir -p "$DATA_DIR" "$HOST_KEY_DIR" "$SHOT_DIR" "$RT_DIR" /run/appstore/statusbar /run/appstore/switches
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
    if [ -x /usr/local/bin/get-local-dv ]; then
        timeout 2 /usr/local/bin/get-local-dv "$svc" "$key" 2>/dev/null | sed -n "s/.*'\([^']*\)'.*/\1/p" | head -n1 || true
    fi
}

read_dv_bool() {
    local key="$1"
    local v
    v="$(read_dv CenterDisplay "$key")"
    if [ "$v" = "true" ]; then echo "true"; else echo "false"; fi
}

write_dv() {
    local key="$1" val="$2"
    if [ -x /usr/local/bin/sdv ]; then
        timeout 4 /usr/local/bin/sdv "$key" "$val" >/dev/null 2>&1 || return 1
        return 0
    fi
    return 1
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

    # 5b. Persistent OTA Pull Blocker & Persisted Engineering/Scene Modes reconciliation
    apply_ota_block_runtime "$ota_block" "$ota_maps" "$ota_auto_clean"
    reconcile_persisted_modes "$force_modes"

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
      '{
        ok: true,
        version: "1.1.2",
        message: $msg,
        gear: $gear,
        persist_modes: $persist_m,
        persisted_modes: $pm,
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

is_safe_editable_gui_dv() {
    local k="$1"
    case "$k" in
        FEATURE_disablePassengerPlay|FEATURE_ignorePassengerPlaySeatSensor) return 0 ;;
    esac
    if ! [[ "$k" =~ ^GUI_[A-Za-z0-9_]+$ ]]; then return 1; fi
    case "$k" in
        *PIN*|*Password*|*factoryReset*|*FactoryReset*|*Erase*|*FactoryWake*) return 1 ;;
    esac
    return 0
}

do_dv_query() {
    local payload="$1"
    local q cat star_only
    q="$(echo "$payload" | jq -r '.q // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]')"
    cat="$(echo "$payload" | jq -r '.cat // "all"' 2>/dev/null)"
    star_only="$(echo "$payload" | jq -r 'if .star == true then "true" else "false" end' 2>/dev/null)"

    local star_csv
    star_csv="$(jq -r '.[]' "$STAR_FILE" 2>/dev/null | tr '\n' '|' || true)"

    local tmp_raw="$RT_DIR/dv_raw.$$"
    : > "$tmp_raw"
    if [ -x /usr/local/bin/ldvs ]; then
        # /usr/local/bin/ldvs queries com.tesla.Debug.get_data_values (single full-bus CSV dump);
        # dbus-send --print-reply=literal prefixes line 1 with "   true   " before "Name,Value".
        timeout 6 /usr/local/bin/ldvs 2>/dev/null | sed '1s/^[[:space:]]*true[[:space:]]\+//' > "$tmp_raw" || true
    fi
    if [ ! -s "$tmp_raw" ] && [ -x /usr/local/bin/get-local-dv ]; then
        local fk fv
        for fk in GUI_developerMode GUI_serviceMode GUI_serviceModePlus GUI_debugToolsMenu GUI_dasDebugOn GUI_factoryMode GUI_factoryModeLimitOverride GUI_softwareUpdateState GUI_softwareUpdateVersion GUI_shiftState VAPI_gear VAPI_12VBatteryVoltage ETH_VC_LVBMS_packVoltage BMS_nominalFullPackEnergy BMS_nominalEnergyRemaining; do
            fv="$(read_dv CenterDisplay "$fk")"
            if [ -z "$fv" ]; then fv="$(read_dv VehicleService "$fk")"; fi
            if [ -z "$fv" ]; then fv="$(read_dv CarServer "$fk")"; fi
            if [ -n "$fv" ]; then
                printf '%s,%s\n' "$fk" "$fv" >> "$tmp_raw"
            fi
        done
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
        if (emitted < 100) {
            ro = 1
            if (k ~ /^GUI_[A-Za-z0-9_]+$/ && k !~ /(PIN|Password|factoryReset|FactoryReset|Erase|FactoryWake)/) ro = 0
            # Truncate huge JSON blobs so table stays responsive
            if (length(v) > 96) v = substr(v, 1, 93) "..."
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
        if [ "$(read_dv_bool GUI_factoryMode)" = "true" ]; then
            write_dv GUI_factoryMode false || true
        fi
        tesla_popup "✓ PlaidBox 工程工具箱 · 已一键恢复原厂安全态" "#34d399"
        emit_full_status "已退出全部工程/工厂/调试模式并撤销临时密码（SSH 与 OTA 拦截开关保持不变）"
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
    dv-set-b64)
        payload="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || echo '{}')"
        dk="$(echo "$payload" | jq -r '.k // ""' 2>/dev/null)"
        dv="$(echo "$payload" | jq -r '.v // ""' 2>/dev/null)"
        if ! is_safe_editable_gui_dv "$dk"; then
            jq -n --arg k "$dk" '{ok:false, message:("安全保护：禁止直接修改只读或敏感信号 " + $k)}'
            exit 0
        fi
        if write_dv "$dk" "$dv"; then
            nv="$(read_dv CenterDisplay "$dk")"
            jq -n --arg k "$dk" --arg v "${nv:-$dv}" '{ok:true, k:$k, v:$v, message:("已写入 " + $k + " = " + $v)}'
        else
            jq -n --arg k "$dk" '{ok:false, message:("sdv 写入失败：" + $k)}'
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
    on-stop|on-uninstall)
        port="$(cfg_get '.ssh_port // 2222' '2222')"
        stop_toolbox_sshd
        unmount_shadow_overlay
        clear_fw_rules "$port"
        if [ "$CMD" = "on-uninstall" ]; then
            clear_ota_fw_rules
            if [ -f "$RT_DIR/ota_downed_by_tb" ] || [ -f "$RT_DIR/maps_downed_by_tb" ]; then
                sv up updater-envoy zen-updater updater gadget-updater >/dev/null 2>&1 || true
            fi
            rm -f "$OVERRIDE_SSH" 2>/dev/null || true
        fi
        rm -f "$SB_FILE" "$SW_FILE"
        rm -rf "$RT_DIR" 2>/dev/null || true
        jq -n '{ok:true, app_id:"tesla.toolbox", stopped:true}'
        ;;
    *)
        emit_full_status ""
        ;;
esac
