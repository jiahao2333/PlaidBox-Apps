#!/bin/bash
set -euo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

# Pure-pipe jq wrapper for Tesla OS AppArmor (`usr.bin.jq` pure-pipe confinement)
jq() {
    local args=() files=() filter_seen=0 has_null_in=0
    while [ $# -gt 0 ]; do
        if [ "$filter_seen" -eq 0 ]; then
            case "$1" in
                --arg|--argjson) args+=("$1" "${2:-}" "${3:-}"); shift 3 || break ;;
                --indent)        args+=("$1" "${2:-}"); shift 2 || break ;;
                --null-input)    has_null_in=1; args+=("$1"); shift ;;
                --) shift; if [ $# -gt 0 ]; then args+=("$1"); filter_seen=1; shift; fi; while [ $# -gt 0 ]; do files+=("$1"); shift; done; break ;;
                -?*) case "$1" in *n*) has_null_in=1 ;; esac; args+=("$1"); shift ;;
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
    elif [ "$has_null_in" -eq 1 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; [ "$rc" -ne 0 ] || rc=1; fi
    fi
    return "$rc"
}

SVC_DIR="/run/appstore/services/root.cockpit"
INSTALLED_FILE="/opt/games/usr/appstore/state/installed.json"

case "${1:-}" in
    auth-token)
        if [ -f "$INSTALLED_FILE" ]; then
            jq -r '."root.cockpit".bridge_token // ""' "$INSTALLED_FILE" 2>/dev/null || true
        fi
        ;;
    on-stop|on-uninstall)
        if [ -f "$SVC_DIR/service.pid" ]; then
            pid="$(cat "$SVC_DIR/service.pid" 2>/dev/null || true)"
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
                kill -TERM -- "-$pid" 2>/dev/null || true
                kill -TERM "$pid" 2>/dev/null || true
                sleep 0.2
                kill -KILL -- "-$pid" 2>/dev/null || true
                kill -KILL "$pid" 2>/dev/null || true
            fi
        fi
        killall cockpit-d 2>/dev/null || true
        pkill -f 'cockpit-verity-daemon.sh' 2>/dev/null || true
        pkill -f 'UNIX-LISTEN:/run/appstore/services/root.cockpit/cockpit.sock' 2>/dev/null || true
        pkill -f 'UNIX-CONNECT:/run/appstore/services/root.cockpit/cockpit.sock' 2>/dev/null || true
        pkill -f '/run/appstore/services/root.cockpit/ptys/' 2>/dev/null || true
        rm -rf "$SVC_DIR/netns" "$SVC_DIR/ptys" 2>/dev/null || true
        rm -f "$SVC_DIR/cockpit.lock" "$SVC_DIR/heartbeat.json" "$SVC_DIR/cockpit-d" "$SVC_DIR/cockpit.sock"
        echo "[root.cockpit] cleaned up cockpit-d/verity-daemon and PTY sessions (${1})"
        ;;
    diagnostic-ping)
        echo "[helper] root.cockpit v2.0.0 uid=$(id -u) host=$(hostname) time=$(date -Iseconds)"
        ;;
    *)
        echo "[helper] uid=$(id -u) host=$(hostname) time=$(date -Iseconds) args=$*"
        ;;
esac
