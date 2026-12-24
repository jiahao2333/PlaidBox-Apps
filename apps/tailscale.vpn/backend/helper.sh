#!/bin/bash
# Tailscale L4 Backend Helper v1.0.0
# 100% Pure Native Combined Multicall Engine (tailscaled + tailscale CLI, static Go ELF, ZERO server relay).
# Supports car-screen QR login, AuthKey, Headscale (--login-server), Tailscale SSH, subnet routes & Top-Bar Capsule.
# Bash 3.2.57 compatible, AppArmor usr.bin.jq pure-pipe clean, zero unguarded `[ ] &&`.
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

apply_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    iptables -w 2 -C INPUT -i tailscale+ -j ACCEPT 2>/dev/null || iptables -w 2 -I INPUT -i tailscale+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -C OUTPUT -o tailscale+ -j ACCEPT 2>/dev/null || iptables -w 2 -I OUTPUT -o tailscale+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -C INPUT -p udp --dport 41641 -j ACCEPT 2>/dev/null || iptables -w 2 -I INPUT -p udp --dport 41641 -j ACCEPT 2>/dev/null || true
}

clear_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    iptables -w 2 -D INPUT -i tailscale+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -D OUTPUT -o tailscale+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -D INPUT -p udp --dport 41641 -j ACCEPT 2>/dev/null || true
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

    local style_obj hostname login_srv en_ssh acc_routes acc_dns has_tun="false"
    style_obj="$(jq -c '.style // {}' "$CFG_FILE" 2>/dev/null || echo '{}')"
    hostname="$(jq -r '.hostname // "tesla-car"' "$CFG_FILE" 2>/dev/null || echo "tesla-car")"
    login_srv="$(jq -r '.login_server // ""' "$CFG_FILE" 2>/dev/null || true)"
    en_ssh="$(jq -r 'if .enable_ssh == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    acc_routes="$(jq -r 'if .accept_routes == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    acc_dns="$(jq -r 'if .accept_dns == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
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
        --argjson peers "${peers_json:-[]}" \
        --argjson style "$style_obj" \
        --argjson has_tun "$has_tun" \
        --argjson has_bin "$has_bin" \
        --arg ts "$(date -Iseconds)" \
        '{
            ok: true,
            version: "1.0.1",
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

run_tailscale_up_nonblock() {
    local auth_key="${1:-}"
    local hname lsrv esh ar ad
    hname="$(jq -r '.hostname // "tesla-car"' "$CFG_FILE" 2>/dev/null || echo "tesla-car")"
    lsrv="$(jq -r '.login_server // ""' "$CFG_FILE" 2>/dev/null || true)"
    esh="$(jq -r 'if .enable_ssh == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    ar="$(jq -r 'if .accept_routes == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    ad="$(jq -r 'if .accept_dns == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"

    local up_args=(--socket="$TS_SOCK" up --reset --timeout=3s "--hostname=$hname" "--accept-dns=$ad" "--accept-routes=$ar")
    if [ "$esh" = "true" ]; then up_args+=(--ssh); else up_args+=(--ssh=false); fi
    if [ -n "$lsrv" ]; then up_args+=("--login-server=$lsrv"); fi
    if [ -n "$auth_key" ]; then up_args+=("--auth-key=$auth_key"); fi

    # Run tailscale up non-blocking so tailscaled immediately populates AuthURL or enters Running
    timeout 4 "$RUN_TS_BIN" "${up_args[@]}" >/var/log/appstore-ts-up.log 2>&1 || true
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
        apply_fw_rules
        if ! pgrep -f "tailscaled.*$TS_SOCK" >/dev/null 2>&1; then
            rm -f "$TS_SOCK" 2>/dev/null || true
            nohup "$RUN_TSD_BIN" \
                "--tun=$tun_arg" \
                "--state=$TS_STATE" \
                "--statedir=$TS_STATEDIR" \
                "--socket=$TS_SOCK" \
                --port=41641 \
                >/var/log/appstore-ts-daemon.log 2>&1 </dev/null &
            local i
            for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
                if [ -S "$TS_SOCK" ] && "$RUN_TS_BIN" --socket="$TS_SOCK" status --json >/dev/null 2>&1; then
                    break
                fi
                sleep 0.25
            done
        fi

        local st_json
        st_json="$("$RUN_TS_BIN" --socket="$TS_SOCK" status --json 2>/dev/null || true)"
        if [ -n "$st_json" ]; then
            bst="$(printf '%s' "$st_json" | jq -r '.BackendState // "Starting"' 2>/dev/null || echo "Starting")"
        fi

        if [ "$force_relogin" = "true" ]; then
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
                    relay: (.Relay // ""),
                    os: (.OS // "")
                })] | sort_by((if .online then 0 else 1 end), .hostname) | .[0:12]
            ' 2>/dev/null || echo '[]')"
        fi

        # Fallback: extract auth URL from tailscale up log if status --json has not populated AuthURL yet
        if [ "$bst" = "NeedsLogin" ] && [ -z "$auth_url" ] && [ -s /var/log/appstore-ts-up.log ]; then
            auth_url="$(grep -oE 'https?://[^[:space:]]+' /var/log/appstore-ts-up.log 2>/dev/null | tail -n1 || true)"
        fi

        if [ "$bst" = "Running" ] && [ -n "$vip" ]; then
            online="true"
            msg="原生 Tailscale ${ts_ver} 已组网在线 (${vip} · ${tun_mode}) · 可直接 ssh root@${vip} 连入车机"
        elif [ "$bst" = "NeedsLogin" ]; then
            if [ -n "$auth_url" ]; then
                msg="请用手机扫描下方二维码完成 Tailscale / Headscale 授权登录"
            else
                msg="正在向控制服务器申请扫码授权链接..."
            fi
        elif [ "$bst" = "NeedsMachineAuth" ]; then
            msg="设备已登录，请在 Tailscale / Headscale 控制台批准该车辆上线"
        else
            msg="正在连接 Tailscale 控制端 (${bst})..."
        fi
    else
        if [ -S "$TS_SOCK" ]; then
            timeout 3 "$RUN_TS_BIN" --socket="$TS_SOCK" down >/dev/null 2>&1 || true
        fi
        pkill -f "tailscaled.*$TS_SOCK" 2>/dev/null || true
        rm -f "$TS_SOCK" 2>/dev/null || true
        clear_fw_rules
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
            akey="$(printf '%s' "$opts_json" | jq -r '.auth_key // ""' 2>/dev/null || true)"
            clean_opts="$(printf '%s' "$opts_json" | jq 'del(.auth_key)')"
            tmp="${CFG_FILE}.tmp.$$"
            jq --argjson p "$clean_opts" '
                .enabled = true
                | .hostname = (if (($p.hostname // "") | length) > 0 then ($p.hostname | gsub("[^A-Za-z0-9-]"; "") | .[0:32]) else .hostname end)
                | .login_server = (if ($p | has("login_server")) then ($p.login_server // "") else .login_server end)
                | .enable_ssh = (if ($p | has("enable_ssh")) then ($p.enable_ssh == true) else .enable_ssh end)
                | .accept_routes = (if ($p | has("accept_routes")) then ($p.accept_routes == true) else .accept_routes end)
                | .accept_dns = (if ($p | has("accept_dns")) then ($p.accept_dns == true) else .accept_dns end)
            ' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
            signal_service_wake
            sync_runtime_and_topbar "true" "$akey" "false"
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
            jq --argjson p "$patch_json" '.style = ((.style // {}) + $p)' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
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
        rm -f "$TS_SOCK" "$SB_FILE" "$SW_FILE" "$RUNTIME_FILE" "$WAKE_FILE"
        jq -n '{ok:true, app_id:"tailscale.vpn", stopped:true}'
        ;;
    *)
        sync_runtime_and_topbar "false" "" "false"
        ;;
esac
