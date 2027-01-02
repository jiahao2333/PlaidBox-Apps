#!/bin/bash
# Tailscale L4 Backend Helper v1.0.3
# 100% Pure Native Combined Multicall Engine (tailscaled + tailscale CLI, static Go ELF, ZERO server relay).
# Supports car-screen QR login, AuthKey, Headscale (--login-server), Tailscale SSH, subnet routes & Top-Bar Capsule.
# Bash 3.2.57 compatible, AppArmor usr.bin.jq pure-pipe clean, zero Oniguruma jq regex, zero unguarded `[ ] &&`.
set -uo pipefail
exec 6>&- 7>&- 8>&- 9>&- 2>/dev/null || true
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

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
            if /bin/cat -- "${files[0]}" | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
        else
            if { for f in "${files[@]}"; do /bin/cat -- "$f"; printf '\n'; done; } | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
        fi
    elif [ "$has_null_in" -eq 1 ]; then
        if printf '' | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
    else
        if /bin/cat | /usr/bin/jq "${args[@]}" 9>&- | /bin/cat; then rc=0; else rc="${PIPESTATUS[1]:-1}"; if [ "$rc" -eq 0 ]; then rc=1; fi; fi
    fi
    return "$rc"
}

DATA_DIR="/opt/games/var/WebApp.tailscale.vpn"
CFG_FILE="$DATA_DIR/config.json"
TS_STATE="$DATA_DIR/tailscaled.state"
TS_STATEDIR="$DATA_DIR/statedir"
SVC_DIR="/run/appstore/services/tailscale.vpn"
TS_SOCK="$SVC_DIR/tailscaled.sock"
RUNTIME_FILE="$SVC_DIR/runtime.json"
WAKE_FILE="$SVC_DIR/wake"
PS_MARKER="$SVC_DIR/.ps_disabled"
SB_FILE="/run/appstore/statusbar/tailscale.vpn.json"
SW_FILE="/run/appstore/switches/tailscale.vpn.json"
APP_TS_BIN="/opt/games/usr/appstore/webapps/tailscale.vpn/bin/tailscaled"
RUN_TSD_BIN="/run/appstore/bin/tailscaled"
RUN_TS_BIN="/run/appstore/bin/tailscale"

mkdir -p "$DATA_DIR" "$TS_STATEDIR" "$SVC_DIR" /run/appstore/bin /run/appstore/statusbar /run/appstore/switches

init_cfg() {
    if [ ! -s "$CFG_FILE" ] || ! jq -e 'type == "object"' "$CFG_FILE" >/dev/null 2>&1; then
        local itmp="${CFG_FILE}.init.$$"
        jq -n '{
            enabled: false,
            show_topbar: true,
            hostname: "tesla-car",
            login_server: "",
            enable_ssh: true,
            accept_routes: true,
            accept_dns: false,
            listen_port: 41642,
            net_optimize: true,
            style: {
                label: "TS",
                theme: "auto",
                display_mode: "full",
                dot: "blue",
                bg_color: "",
                text_color: "",
                border_color: "",
                radius: 16,
                show_dot: true,
                anchor: "auto_left"
            }
        }' > "$itmp"
        mv -f "$itmp" "$CFG_FILE"
    else
        local mtmp="${CFG_FILE}.mig.$$"
        jq '
            .enabled = (if .enabled == true then true else false end)
            | .show_topbar = (if .show_topbar == false then false else true end)
            | .hostname = (if ((.hostname // "") | length) > 0 then .hostname else "tesla-car" end)
            | .login_server = (.login_server // "")
            | .enable_ssh = (if .enable_ssh == false then false else true end)
            | .accept_routes = (if .accept_routes == false then false else true end)
            | .accept_dns = (if .accept_dns == true then true else false end)
            | .listen_port = (if ((.listen_port // 0) | type) == "number" and .listen_port >= 1024 and .listen_port <= 65535 then (.listen_port | floor) else 41642 end)
            | .net_optimize = (if .net_optimize == false then false else true end)
            | .style = ({
                label:"TS", theme:"auto", display_mode:"full", dot:"blue",
                bg_color:"", text_color:"", border_color:"", radius:16,
                show_dot:true, anchor:"auto_left"
              } + (.style // {}))
        ' "$CFG_FILE" > "$mtmp" 2>/dev/null && mv -f "$mtmp" "$CFG_FILE" || rm -f "$mtmp"
    fi
}

has_tun_dev() {
    if [ -c /dev/net/tun ]; then return 0; fi
    if grep -qw "tun" /proc/misc 2>/dev/null; then
        mkdir -p /dev/net
        mknod /dev/net/tun c 10 200 2>/dev/null || true
        chmod 666 /dev/net/tun 2>/dev/null || true
        if [ -c /dev/net/tun ]; then return 0; fi
    fi
    return 1
}

# Atomically stage multicall tailscaled binary into executable /run tmpfs (prevents ETXTBSY)
stage_ts_bins() {
    if [ -x "$RUN_TSD_BIN" ]; then
        if [ ! -f "$APP_TS_BIN" ] || [ ! "$APP_TS_BIN" -nt "$RUN_TSD_BIN" ]; then
            ln -sf "$RUN_TSD_BIN" "$RUN_TS_BIN" 2>/dev/null || true
            if "$RUN_TSD_BIN" --version >/dev/null 2>&1; then
                return 0
            fi
        fi
    fi
    local p tmp_bin
    for p in "$APP_TS_BIN" /usr/sbin/tailscaled /usr/bin/tailscaled /opt/games/usr/appstore/bin/tailscaled; do
        if [ -f "$p" ]; then
            tmp_bin="${RUN_TSD_BIN}.stage.$$"
            if cp -f "$p" "$tmp_bin" 2>/dev/null && chmod 755 "$tmp_bin" 2>/dev/null && mv -f "$tmp_bin" "$RUN_TSD_BIN" 2>/dev/null; then
                ln -sf "$RUN_TSD_BIN" "$RUN_TS_BIN" 2>/dev/null || true
                if "$RUN_TSD_BIN" --version >/dev/null 2>&1; then
                    return 0
                fi
            else
                rm -f "$tmp_bin" 2>/dev/null || true
            fi
        fi
    done
    return 1
}

get_listen_port() {
    local p
    p="$(jq -r '.listen_port // 41642' "$CFG_FILE" 2>/dev/null || echo 41642)"
    case "$p" in ''|*[!0-9]*) p=41642 ;; esac
    if [ "$p" -lt 1024 ] || [ "$p" -gt 65535 ]; then p=41642; fi
    printf '%s' "$p"
}

get_net_optimize() {
    local v
    v="$(jq -r 'if .net_optimize == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    if [ "$v" != "false" ]; then v="true"; fi
    printf '%s' "$v"
}

ensure_wlan_no_ps() {
    if [ "$(get_net_optimize)" != "true" ]; then return 0; fi
    if command -v iw >/dev/null 2>&1 && ip link show wlan0 >/dev/null 2>&1; then
        case "$(iw dev wlan0 get power_save 2>/dev/null || true)" in
            *": on"*)
                if iw dev wlan0 set power_save off 2>/dev/null; then
                    touch "$PS_MARKER" 2>/dev/null || true
                fi
                ;;
        esac
    fi
}

restore_wlan_ps() {
    if [ -f "$PS_MARKER" ]; then
        if command -v iw >/dev/null 2>&1 && ip link show wlan0 >/dev/null 2>&1; then
            iw dev wlan0 set power_save on 2>/dev/null || true
        fi
        rm -f "$PS_MARKER" 2>/dev/null || true
    fi
}

apply_net_tune() {
    if [ "$(get_net_optimize)" != "true" ]; then return 0; fi
    ensure_wlan_no_ps
    if command -v sysctl >/dev/null 2>&1; then
        local kv
        for kv in \
            "net.core.rmem_max=7500000" \
            "net.core.wmem_max=7500000" \
            "net.core.rmem_default=524288" \
            "net.core.wmem_default=524288" \
            "net.core.netdev_max_backlog=4096" \
            "net.ipv4.tcp_rmem=4096 262144 7500000" \
            "net.ipv4.tcp_wmem=4096 65536 7500000" \
            "net.ipv4.tcp_slow_start_after_idle=0" \
            "net.ipv4.tcp_mtu_probing=1" \
            "net.ipv4.tcp_fastopen=3" \
            "net.ipv4.tcp_notsent_lowat=16384" \
            "net.ipv4.udp_rmem_min=16384" \
            "net.ipv4.udp_wmem_min=16384"; do
            sysctl -q -w "$kv" 2>/dev/null || true
        done
    fi
    if ip link show tailscale0 >/dev/null 2>&1; then
        ip link set dev tailscale0 txqueuelen 1000 2>/dev/null || true
    fi
}

apply_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    local ts_port
    ts_port="$(get_listen_port)"
    iptables -w 2 -C INPUT -i tailscale+ -j ACCEPT 2>/dev/null || iptables -w 2 -I INPUT -i tailscale+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -C OUTPUT -o tailscale+ -j ACCEPT 2>/dev/null || iptables -w 2 -I OUTPUT -o tailscale+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -C INPUT -p udp --dport "$ts_port" -j ACCEPT 2>/dev/null || iptables -w 2 -I INPUT -p udp --dport "$ts_port" -j ACCEPT 2>/dev/null || true
    if [ "$ts_port" != "41641" ]; then
        while iptables -w 2 -D INPUT -p udp --dport 41641 -j ACCEPT 2>/dev/null; do :; done
    fi
}

clear_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    local ts_port
    ts_port="$(get_listen_port)"
    iptables -w 2 -D INPUT -i tailscale+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -D OUTPUT -o tailscale+ -j ACCEPT 2>/dev/null || true
    while iptables -w 2 -D INPUT -p udp --dport "$ts_port" -j ACCEPT 2>/dev/null; do :; done
    if [ "$ts_port" != "41641" ]; then
        while iptables -w 2 -D INPUT -p udp --dport 41641 -j ACCEPT 2>/dev/null; do :; done
    fi
}

signal_service_wake() {
    date +%s > "$WAKE_FILE" 2>/dev/null || true
}

status_label_cn() {
    local st="$1" en="$2" ip="$3"
    if [ "$en" != "true" ]; then
        echo "已暂停"
        return 0
    fi
    case "$st" in
        Running)
            if [ -n "$ip" ]; then echo "已组网在线"; else echo "已连接·分配 IP 中"; fi
            ;;
        NeedsLogin)
            echo "待手机扫码登录"
            ;;
        NeedsMachineAuth)
            echo "待控制台审批设备"
            ;;
        Starting|NoState)
            echo "正在连接控制端"
            ;;
        Stopped)
            echo "已停止"
            ;;
        EXEC_BLOCKED)
            echo "内核禁止执行二进制"
            ;;
        *)
            echo "连接中 (${st:-INIT})"
            ;;
    esac
}

publish_surfaces() {
    local en="$1" show_tb="$2" vip="$3" vip6="$4" dns_name="$5" tailnet="$6" backend_st="$7" online="$8" auth_url="$9" msg="${10}" ts_ver="${11}" tun_mode="${12}" peers_json="${13}" has_bin="${14}"
    local st_lbl st_theme st_dmode st_dot st_bg st_txt st_bd st_rad st_sdot st_anchor
    st_lbl="$(jq -r '.style.label // "TS"' "$CFG_FILE" 2>/dev/null || echo "TS")"
    if [ -z "$st_lbl" ]; then st_lbl="TS"; fi
    st_theme="$(jq -r '.style.theme // "auto"' "$CFG_FILE" 2>/dev/null || echo "auto")"
    st_dmode="$(jq -r '.style.display_mode // "full"' "$CFG_FILE" 2>/dev/null || echo "full")"
    st_dot="$(jq -r '.style.dot // "blue"' "$CFG_FILE" 2>/dev/null || echo "blue")"
    st_bg="$(jq -r '.style.bg_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_txt="$(jq -r '.style.text_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_bd="$(jq -r '.style.border_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_rad="$(jq -r '.style.radius // 16' "$CFG_FILE" 2>/dev/null || echo 16)"
    case "$st_rad" in ''|*[!0-9]*) st_rad=16 ;; esac
    st_sdot="$(jq -r 'if .style.show_dot == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    if [ "$st_sdot" != "false" ]; then st_sdot="true"; fi
    st_anchor="$(jq -r '.style.anchor // "auto_left"' "$CFG_FILE" 2>/dev/null || echo "auto_left")"

    local cn_label
    cn_label="$(status_label_cn "$backend_st" "$en" "$vip")"

    # Statusbar capsule JSON
    if [ "$show_tb" = "true" ]; then
        local dot="gray" det="已暂停"
        if [ "$en" = "true" ]; then
            if [ "$online" = "true" ] && [ -n "$vip" ]; then
                dot="$st_dot"
                det="$vip"
            elif [ "$backend_st" = "NeedsLogin" ] || [ "$backend_st" = "NeedsMachineAuth" ]; then
                dot="amber"
                det="$cn_label"
            elif [ "$backend_st" = "EXEC_BLOCKED" ]; then
                dot="red"
                det="$cn_label"
            else
                dot="amber"
                det="连接中..."
            fi
        fi
        local sub="${tailnet:-Tailscale}"
        if [ -n "$dns_name" ]; then sub="$dns_name"; fi
        local tmp="${SB_FILE}.tmp.$$"
        jq -n --arg id "tailscale.vpn" --arg lbl "$st_lbl" --arg det "$det" \
              --arg tit "Tailscale 异地组网" --arg sub "$sub" --arg nwid "${tailnet:-}" \
              --arg dot "$dot" --argjson onl "$online" \
              --arg theme "$st_theme" --arg dmode "$st_dmode" --arg anchor "$st_anchor" \
              --arg bgc "$st_bg" --arg txtc "$st_txt" --arg bdc "$st_bd" \
              --argjson rad "$st_rad" --argjson sdot "$st_sdot" --arg ts "$(date -Iseconds)" \
              '{app_id:$id, label:$lbl, detail:$det, title:$tit, subtitle:$sub, nwid:$nwid, dot:$dot, online:$onl, theme:$theme, display_mode:$dmode, anchor:$anchor, bg_color:$bgc, text_color:$txtc, border_color:$bdc, radius:$rad, show_dot:$sdot, updated_at:$ts}' > "$tmp"
        mv -f "$tmp" "$SB_FILE"
    else
        rm -f "$SB_FILE"
    fi

    # Quick Switch Control Center JSON
    local sw_sub sw_tmp="${SW_FILE}.tmp.$$"
    if [ "$en" != "true" ]; then
        sw_sub="已暂停"
    elif [ "$online" = "true" ] && [ -n "$vip" ]; then
        sw_sub="在线 ${vip} · ${tailnet:-Tailscale}"
    elif [ "$backend_st" = "NeedsLogin" ]; then
        sw_sub="待扫码登录 · 打开应用扫二维码"
    else
        sw_sub="${cn_label}"
    fi
    jq -n --arg id "tailscale.vpn" --arg tit "Tailscale 异地组网" --arg sub "$sw_sub" \
          --argjson en "$en" --arg ts "$(date -Iseconds)" \
          '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$sw_tmp"
    mv -f "$sw_tmp" "$SW_FILE"

    local style_obj hostname login_srv en_ssh acc_routes acc_dns listen_port net_opt has_tun="false"
    style_obj="$(jq -c '.style // {}' "$CFG_FILE" 2>/dev/null || echo '{}')"
    hostname="$(jq -r '.hostname // "tesla-car"' "$CFG_FILE" 2>/dev/null || echo "tesla-car")"
    login_srv="$(jq -r '.login_server // ""' "$CFG_FILE" 2>/dev/null || true)"
    en_ssh="$(jq -r 'if .enable_ssh == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    acc_routes="$(jq -r 'if .accept_routes == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    acc_dns="$(jq -r 'if .accept_dns == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
    listen_port="$(get_listen_port)"
    net_opt="$(get_net_optimize)"
    if has_tun_dev; then has_tun="true"; fi

    local out_json
    out_json="$(jq -n \
        --argjson en "$en" \
        --argjson onl "$online" \
        --argjson stb "$show_tb" \
        --arg vip "$vip" \
        --arg vip6 "$vip6" \
        --arg dns "$dns_name" \
        --arg tn "$tailnet" \
        --arg bst "$backend_st" \
        --arg cn_lbl "$cn_label" \
        --arg aurl "$auth_url" \
        --arg msg "$msg" \
        --arg ts_ver "$ts_ver" \
        --arg tmode "$tun_mode" \
        --arg hname "$hostname" \
        --arg lsrv "$login_srv" \
        --argjson esh "$en_ssh" \
        --argjson ar "$acc_routes" \
        --argjson ad "$acc_dns" \
        --argjson lport "$listen_port" \
        --argjson nopt "$net_opt" \
        --argjson peers "${peers_json:-[]}" \
        --argjson style "$style_obj" \
        --argjson has_tun "$has_tun" \
        --argjson has_bin "$has_bin" \
        --arg ts "$(date -Iseconds)" \
        '{
            ok: true,
            version: "1.0.3",
            enabled: $en,
            online: $onl,
            show_topbar: $stb,
            virtual_ip: $vip,
            virtual_ip6: $vip6,
            dns_name: $dns,
            tailnet: $tn,
            backend_state: $bst,
            status_label: $cn_lbl,
            auth_url: $aurl,
            message: $msg,
            ts_version: $ts_ver,
            tun_mode: $tmode,
            hostname: $hname,
            login_server: $lsrv,
            enable_ssh: $esh,
            accept_routes: $ar,
            accept_dns: $ad,
            listen_port: $lport,
            net_optimize: $nopt,
            peers: $peers,
            style: $style,
            tun_available: $has_tun,
            tailscale_bin_found: $has_bin,
            updated_at: $ts
        }')"
    local rtmp="${RUNTIME_FILE}.tmp.$$"
    printf '%s\n' "$out_json" > "$rtmp" && mv -f "$rtmp" "$RUNTIME_FILE"
    printf '%s\n' "$out_json"
}

extract_up_error_hint() {
    if [ ! -s /var/log/appstore-ts-up.log ]; then
        return 0
    fi
    grep -iE 'x509:|certificate|connection refused|no such host|i/o timeout|404|502|503|server gave HTTP response|tls:|failed|error' /var/log/appstore-ts-up.log 2>/dev/null \
        | grep -viE 'To authenticate, visit:|timed out waiting|context deadline exceeded.*--timeout' \
        | tail -n 1 \
        | sed -E 's/tskey-[A-Za-z0-9_-]+/[REDACTED]/g; s/^[[:space:]]+//; s/[[:space:]]+$//' \
        | tr '\r\n' '  ' \
        | cut -c1-160 || true
}

run_tailscale_up_nonblock() {
    local auth_key="${1:-}"
    local hname lsrv esh ar ad
    hname="$(jq -r '.hostname // "tesla-car"' "$CFG_FILE" 2>/dev/null || echo "tesla-car")"
    lsrv="$(jq -r '.login_server // ""' "$CFG_FILE" 2>/dev/null || true)"
    esh="$(jq -r 'if .enable_ssh == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    ar="$(jq -r 'if .accept_routes == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    ad="$(jq -r 'if .accept_dns == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"

    local up_args=(--socket="$TS_SOCK" up --reset --timeout=12s "--hostname=$hname" "--accept-dns=$ad" "--accept-routes=$ar")
    if [ "$esh" = "true" ]; then up_args+=(--ssh); else up_args+=(--ssh=false); fi
    if [ -n "$lsrv" ]; then up_args+=("--login-server=$lsrv"); fi
    if [ -n "$auth_key" ]; then up_args+=("--auth-key=$auth_key"); fi

    # Clear stale up log and any lingering previous `tailscale up` attempt
    pkill -f "tailscale.*--socket=$TS_SOCK up" 2>/dev/null || true
    : > /var/log/appstore-ts-up.log 2>/dev/null || true

    # Launch `tailscale up` asynchronously (12s handshake budget for 4G LTE / custom-port Headscale)
    # and poll briefly (~2s) so the UI returns fast while catching quick AuthURL / Running / error transitions.
    nohup timeout 15 "$RUN_TS_BIN" "${up_args[@]}" >/var/log/appstore-ts-up.log 2>&1 </dev/null &
    local poll_i p_json p_bst p_url p_err
    for poll_i in 1 2 3 4 5 6 7 8; do
        sleep 0.25
        p_json="$("$RUN_TS_BIN" --socket="$TS_SOCK" status --json 2>/dev/null || true)"
        if [ -n "$p_json" ]; then
            p_bst="$(printf '%s' "$p_json" | jq -r '.BackendState // ""' 2>/dev/null || true)"
            p_url="$(printf '%s' "$p_json" | jq -r '.AuthURL // ""' 2>/dev/null || true)"
            if [ "$p_bst" = "Running" ] || [ -n "$p_url" ]; then
                break
            fi
        fi
        p_err="$(extract_up_error_hint)"
        if [ -n "$p_err" ]; then
            break
        fi
    done
}

sync_runtime_and_topbar() {
    local trigger_up="${1:-false}"
    local auth_key="${2:-}"
    local force_relogin="${3:-false}"
    init_cfg

    local en show_tb
    en="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
    if [ "$en" != "true" ]; then en="false"; fi
    show_tb="$(jq -r 'if .show_topbar == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    if [ "$show_tb" != "false" ]; then show_tb="true"; fi

    local vip="" vip6="" dns_name="" tailnet="" bst="Stopped" online="false" auth_url="" msg="" ts_ver="" tun_mode="kernel-tun" peers_json="[]"

    if ! stage_ts_bins; then
        local xpin_st
        xpin_st="$(cat /sys/kernel/security/xpin/enforce 2>/dev/null || echo unknown)"
        msg="内置 tailscaled 二进制无法执行（xpin/enforce=${xpin_st}），请检查车机开发环境权限"
        publish_surfaces "$en" "$show_tb" "" "" "" "" "EXEC_BLOCKED" "false" "" "$msg" "" "blocked" "[]" "false"
        return 0
    fi
    ts_ver="$("$RUN_TSD_BIN" --version 2>/dev/null | head -n1 | tr -d '\r\n' || true)"

    local tun_arg="tailscale0"
    if has_tun_dev; then
        tun_mode="kernel-tun"
        tun_arg="tailscale0"
    else
        tun_mode="userspace-tun"
        tun_arg="userspace-networking"
    fi

    if [ "$en" = "true" ]; then
        local nopt_now ts_port
        nopt_now="$(get_net_optimize)"
        apply_fw_rules
        if [ "$nopt_now" = "true" ]; then
            ensure_wlan_no_ps
        else
            restore_wlan_ps
        fi
        if ! pgrep -f "tailscaled.*$TS_SOCK" >/dev/null 2>&1; then
            ts_port="$(get_listen_port)"
            apply_net_tune
            rm -f "$TS_SOCK" 2>/dev/null || true
            nohup "$RUN_TSD_BIN" \
                "--tun=$tun_arg" \
                "--state=$TS_STATE" \
                "--statedir=$TS_STATEDIR" \
                "--socket=$TS_SOCK" \
                "--port=${ts_port}" \
                >/var/log/appstore-ts-daemon.log 2>&1 </dev/null &
            local i
            for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
                if [ -S "$TS_SOCK" ] && "$RUN_TS_BIN" --socket="$TS_SOCK" status --json >/dev/null 2>&1; then
                    break
                fi
                sleep 0.25
            done
            if [ "$nopt_now" = "true" ] && ip link show tailscale0 >/dev/null 2>&1; then
                ip link set dev tailscale0 txqueuelen 1000 2>/dev/null || true
            fi
        fi

        local st_json
        st_json="$("$RUN_TS_BIN" --socket="$TS_SOCK" status --json 2>/dev/null || true)"
        if [ -n "$st_json" ]; then
            bst="$(printf '%s' "$st_json" | jq -r '.BackendState // "Starting"' 2>/dev/null || echo "Starting")"
        fi

        if [ "$force_relogin" = "true" ]; then
            : > /var/log/appstore-ts-up.log 2>/dev/null || true
            timeout 4 "$RUN_TS_BIN" --socket="$TS_SOCK" logout >/dev/null 2>&1 || true
            sleep 0.3
            trigger_up="true"
        fi

        if [ "$trigger_up" = "true" ] || [ "$bst" = "Stopped" ] || [ "$bst" = "NoState" ]; then
            run_tailscale_up_nonblock "$auth_key"
            sleep 0.5
            st_json="$("$RUN_TS_BIN" --socket="$TS_SOCK" status --json 2>/dev/null || true)"
        fi

        if [ -n "$st_json" ] && printf '%s' "$st_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
            bst="$(printf '%s' "$st_json" | jq -r '.BackendState // "Starting"' 2>/dev/null || echo "Starting")"
            auth_url="$(printf '%s' "$st_json" | jq -r '.AuthURL // ""' 2>/dev/null || true)"
            vip="$(printf '%s' "$st_json" | jq -r '(.TailscaleIPs // []) | map(select(contains("."))) | .[0] // ""' 2>/dev/null || true)"
            vip6="$(printf '%s' "$st_json" | jq -r '(.TailscaleIPs // []) | map(select(contains(":"))) | .[0] // ""' 2>/dev/null || true)"
            dns_name="$(printf '%s' "$st_json" | jq -r '.Self.DNSName // ""' 2>/dev/null | sed 's/\.$//' || true)"
            tailnet="$(printf '%s' "$st_json" | jq -r '.CurrentTailnet.Name // ""' 2>/dev/null || true)"
            peers_json="$(printf '%s' "$st_json" | jq -c '
                [(.Peer // {} | to_entries[]? | .value | {
                    hostname: (.HostName // "unknown"),
                    ip: ((.TailscaleIPs // []) | map(select(contains("."))) | .[0] // ""),
                    online: (.Online == true),
                    active: (.Active == true),
                    cur_addr: (.CurAddr // ""),
                    relay: (.Relay // ""),
                    os: (.OS // "")
                })] | sort_by((if .online then 0 else 1 end), .hostname) | .[0:12]
            ' 2>/dev/null || echo '[]')"
        fi

        # Fallback: extract auth URL from tailscale up log if status --json has not populated AuthURL yet
        if [ "$bst" = "NeedsLogin" ] && [ -z "$auth_url" ] && [ -s /var/log/appstore-ts-up.log ]; then
            auth_url="$(grep -oE 'https?://[^[:space:]]+' /var/log/appstore-ts-up.log 2>/dev/null | tail -n1 || true)"
        fi

        local up_err=""
        if [ "$bst" != "Running" ] && [ -z "$auth_url" ]; then
            up_err="$(extract_up_error_hint)"
        fi

        if [ "$bst" = "Running" ] && [ -n "$vip" ]; then
            online="true"
            msg="原生 Tailscale ${ts_ver} 已组网在线 (${vip} · ${tun_mode}) · 可直接 ssh root@${vip} 连入车机"
        elif [ "$bst" = "NeedsLogin" ]; then
            if [ -n "$auth_url" ]; then
                msg="请用手机扫描下方二维码完成 Tailscale / Headscale 授权登录"
            elif [ -n "$up_err" ]; then
                msg="连接控制端失败：${up_err}"
            else
                msg="正在向控制服务器申请扫码授权链接..."
            fi
        elif [ "$bst" = "NeedsMachineAuth" ]; then
            msg="设备已登录，请在 Tailscale / Headscale 控制台批准该车辆上线"
        else
            if [ -n "$up_err" ]; then
                msg="连接控制端异常 (${bst})：${up_err}"
            else
                msg="正在连接 Tailscale 控制端 (${bst})..."
            fi
        fi
    else
        if [ -S "$TS_SOCK" ]; then
            timeout 3 "$RUN_TS_BIN" --socket="$TS_SOCK" down >/dev/null 2>&1 || true
        fi
        pkill -f "tailscaled.*$TS_SOCK" 2>/dev/null || true
        rm -f "$TS_SOCK" 2>/dev/null || true
        clear_fw_rules
        restore_wlan_ps
        msg="Tailscale 原生守护已暂停"
    fi

    publish_surfaces "$en" "$show_tb" "$vip" "$vip6" "$dns_name" "$tailnet" "$bst" "$online" "$auth_url" "$msg" "$ts_ver" "$tun_mode" "$peers_json" "true"
}

init_cfg
CMD="${1:-status}"
ARG="${2:-}"
if [ -z "$ARG" ] && [[ "$CMD" == *" "* ]]; then
    ARG="${CMD#* }"
    CMD="${CMD%% *}"
fi

case "$CMD" in
    status|switch-status)
        sync_runtime_and_topbar "false" "" "false"
        ;;
    s3-wake)
        en_now="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
        if [ "$en_now" = "true" ]; then
            apply_net_tune
            apply_fw_rules
            if ! pgrep -f "tailscaled.*$TS_SOCK" >/dev/null 2>&1 || ! timeout 3 "$RUN_TS_BIN" --socket="$TS_SOCK" status --json >/dev/null 2>&1; then
                pkill -f "tailscaled.*$TS_SOCK" 2>/dev/null || true
                rm -f "$TS_SOCK" 2>/dev/null || true
                sync_runtime_and_topbar "true" "" "false"
            else
                sync_runtime_and_topbar "false" "" "false"
            fi
        else
            sync_runtime_and_topbar "false" "" "false"
        fi
        ;;
    toggle|statusbar-toggle|switch-toggle)
        cur="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
        nxt="true"
        if [ "$cur" = "true" ]; then nxt="false"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson e "$nxt" '.enabled = $e' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "$nxt" "" "false"
        ;;
    switch-on)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true" "" "false"
        ;;
    switch-off|down)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = false' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "false" "" "false"
        ;;
    up-b64)
        opts_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        if [ -n "$opts_json" ] && printf '%s' "$opts_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
            prev_lsrv="$(jq -r '.login_server // ""' "$CFG_FILE" 2>/dev/null || true)"
            prev_port="$(get_listen_port)"
            akey="$(printf '%s' "$opts_json" | jq -r '.auth_key // ""' 2>/dev/null || true)"
            has_lport="$(printf '%s' "$opts_json" | jq -r 'if has("listen_port") then "true" else "false" end' 2>/dev/null || echo "false")"
            if [ "$has_lport" = "true" ]; then
                raw_lport="$(printf '%s' "$opts_json" | jq -r '.listen_port // ""' 2>/dev/null || true)"
                case "$raw_lport" in ''|*[!0-9]*)
                    jq -n '{ok:false, message:"UDP 监听端口范围须为 1024~65535"}'
                    exit 1
                    ;;
                esac
                if [ "$raw_lport" -lt 1024 ] || [ "$raw_lport" -gt 65535 ]; then
                    jq -n '{ok:false, message:"UDP 监听端口范围须为 1024~65535"}'
                    exit 1
                fi
            fi
            raw_hname="$(printf '%s' "$opts_json" | jq -r '.hostname // ""' 2>/dev/null || true)"
            clean_hname="$(printf '%s' "$raw_hname" | tr -cd 'A-Za-z0-9-' | sed -E 's/^-+//; s/-+$//' | cut -c1-32)"
            has_lsrv="$(printf '%s' "$opts_json" | jq -r 'if has("login_server") then "true" else "false" end' 2>/dev/null || echo "false")"
            raw_lsrv="$(printf '%s' "$opts_json" | jq -r '.login_server // ""' 2>/dev/null || true)"
            clean_lsrv="$(printf '%s' "$raw_lsrv" | tr -d ' \t\r\n')"
            clean_lsrv="${clean_lsrv%/}"
            if [ "$has_lsrv" = "true" ] && [ -n "$clean_lsrv" ]; then
                lsrv_re='^https?://[][A-Za-z0-9.:-]+(/.*)?$'
                if ! [[ "$clean_lsrv" =~ $lsrv_re ]]; then
                    jq -n '{ok:false, message:"自定义控制端地址格式无效（示例：https://hs.example.com:8443）"}'
                    exit 1
                fi
            fi
            clean_opts="$(printf '%s' "$opts_json" | jq -c 'del(.auth_key)' 2>/dev/null || echo '{}')"
            tmp="${CFG_FILE}.tmp.$$"
            if jq \
                --arg hname "$clean_hname" \
                --arg lsrv "$clean_lsrv" \
                --argjson has_lsrv "$has_lsrv" \
                --argjson p "$clean_opts" '
                .enabled = true
                | .hostname = (if ($hname | length) > 0 then $hname else .hostname end)
                | .login_server = (if $has_lsrv then $lsrv else .login_server end)
                | .enable_ssh = (if ($p | has("enable_ssh")) then ($p.enable_ssh == true) else .enable_ssh end)
                | .accept_routes = (if ($p | has("accept_routes")) then ($p.accept_routes == true) else .accept_routes end)
                | .accept_dns = (if ($p | has("accept_dns")) then ($p.accept_dns == true) else .accept_dns end)
                | .listen_port = (if ($p | has("listen_port")) and (($p.listen_port | type) == "number") and $p.listen_port >= 1024 and $p.listen_port <= 65535 then ($p.listen_port | floor) else .listen_port end)
                | .net_optimize = (if ($p | has("net_optimize")) then ($p.net_optimize == true) else .net_optimize end)
            ' "$CFG_FILE" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
                mv -f "$tmp" "$CFG_FILE"
            else
                rm -f "$tmp"
                jq -n '{ok:false, message:"保存 Tailscale 配置文件失败"}'
                exit 1
            fi
            new_port="$(get_listen_port)"
            if [ "$new_port" != "$prev_port" ]; then
                if command -v iptables >/dev/null 2>&1; then
                    while iptables -w 2 -D INPUT -p udp --dport "$prev_port" -j ACCEPT 2>/dev/null; do :; done
                fi
                pkill -f "tailscaled.*$TS_SOCK" 2>/dev/null || true
                sleep 0.3
                rm -f "$TS_SOCK" 2>/dev/null || true
            fi
            if [ "$(get_net_optimize)" = "true" ]; then
                apply_net_tune
            else
                restore_wlan_ps
            fi
            new_lsrv="$prev_lsrv"
            if [ "$has_lsrv" = "true" ]; then new_lsrv="$clean_lsrv"; fi
            force_relogin="false"
            if [ "$new_lsrv" != "$prev_lsrv" ]; then
                force_relogin="true"
            fi
            signal_service_wake
            sync_runtime_and_topbar "true" "$akey" "$force_relogin"
        else
            jq -n '{ok:false, message:"无效 Tailscale 配置参数"}'
            exit 1
        fi
        ;;
    logout|relogin)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true" "" "true"
        ;;
    topbar)
        stb="true"
        if [ "$ARG" = "off" ] || [ "$ARG" = "false" ]; then stb="false"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson s "$stb" '.show_topbar = $s' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar "false" "" "false"
        ;;
    style-b64)
        patch_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        if [ -n "$patch_json" ] && printf '%s' "$patch_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
            tmp="${CFG_FILE}.tmp.$$"
            if jq --argjson p "$patch_json" '.style = ((.style // {}) + $p)' "$CFG_FILE" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
                mv -f "$tmp" "$CFG_FILE"
            else
                rm -f "$tmp"
                jq -n '{ok:false, message:"保存顶栏样式配置失败"}'
                exit 1
            fi
            sync_runtime_and_topbar "false" "" "false"
        else
            jq -n '{ok:false, message:"无效样式参数"}'
            exit 1
        fi
        ;;
    on-stop|on-uninstall)
        if [ -S "$TS_SOCK" ] && [ -x "$RUN_TS_BIN" ]; then
            timeout 3 "$RUN_TS_BIN" --socket="$TS_SOCK" down >/dev/null 2>&1 || true
        fi
        pkill -f "tailscaled.*$TS_SOCK" 2>/dev/null || true
        clear_fw_rules
        restore_wlan_ps
        rm -f "$TS_SOCK" "$SB_FILE" "$SW_FILE" "$RUNTIME_FILE" "$WAKE_FILE" "$PS_MARKER"
        jq -n '{ok:true, app_id:"tailscale.vpn", stopped:true}'
        ;;
    *)
        sync_runtime_and_topbar "false" "" "false"
        ;;
esac
