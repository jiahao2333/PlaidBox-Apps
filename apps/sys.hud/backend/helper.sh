#!/bin/bash
# sys.hud helper — Cycles top-bar capsule visual style on popover tap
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

DATA_DIR="/opt/games/var/Plugin.sys.hud"
CFG_FILE="$DATA_DIR/style.json"
mkdir -p "$DATA_DIR"
[ -s "$CFG_FILE" ] || printf '{"theme":"auto","display_mode":"full","label":"CPU","radius":16}\n' > "$CFG_FILE"

CMD="${1:-status}"
case "$CMD" in
    statusbar-toggle|toggle)
        cur_t="$(jq -r '.theme // "auto"' "$CFG_FILE")"
        cur_m="$(jq -r '.display_mode // "full"' "$CFG_FILE")"
        nxt_t="auto"; nxt_m="full"
        if [ "$cur_t" = "auto" ] && [ "$cur_m" = "full" ]; then nxt_t="frameless"; nxt_m="full"
        elif [ "$cur_t" = "frameless" ]; then nxt_t="dark_glass"; nxt_m="full"
        elif [ "$cur_t" = "dark_glass" ]; then nxt_t="auto"; nxt_m="compact"
        else nxt_t="auto"; nxt_m="full"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --arg t "$nxt_t" --arg m "$nxt_m" '.theme = $t | .display_mode = $m' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        jq -n --arg t "$nxt_t" --arg m "$nxt_m" '{ok:true, theme:$t, display_mode:$m}'
        ;;
    *)
        cat "$CFG_FILE"
        ;;
esac
