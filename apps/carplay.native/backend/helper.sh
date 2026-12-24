#!/bin/bash
# PlaidBox Native CarPlay L4 Helper (Switch Center, Cleanup & Diagnostics)
set -euo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true

ACT="${1:-status}"
SVC_DIR="/run/appstore/services/carplay.native"
DATA_DIR="/opt/games/var/Plugin.carplay.native"
INSTALLED_FILE="/opt/games/usr/appstore/state/installed.json"

case "$ACT" in
  auth-token)
    if [ -f "$INSTALLED_FILE" ]; then
        /bin/cat "$INSTALLED_FILE" | /usr/bin/jq -r '."carplay.native".bridge_token // ""' 2>/dev/null || true
    fi
    ;;
  status)
    if curl -fsS --max-time 2 http://127.0.0.1:49530/api/status 2>/dev/null; then
        exit 0
    fi
    printf '{"ok":false,"running":false,"data_dir":"%s"}\n' "$DATA_DIR"
    ;;
  on-stop|on-uninstall|disable|stop)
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
    killall carplay-d 2>/dev/null || true
    rm -f /run/appstore/statusbar/carplay.native.json "$SVC_DIR/heartbeat.json"
    echo '{"ok":true,"action":"stopped"}'
    ;;
  restart)
    curl -fsS -X POST -H 'Content-Type: application/json' -d '{"action":"restart"}' http://127.0.0.1:49530/api/control 2>/dev/null || true
    ;;
  diagnostic-ping)
    echo "[helper] carplay.native v1.0.13 uid=$(id -u) host=$(hostname) time=$(date -Iseconds)"
    ;;
  *)
    echo '{"ok":false,"error":"unknown action"}'
    exit 1
    ;;
esac
