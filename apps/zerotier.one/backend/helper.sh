#!/bin/bash
# ZeroTier L4 Backend Helper v2.1.0
# 100% Pure Native Engine: bundled official zerotier-one 1.16.2 + /dev/net/tun (ZERO cloud relay, ZERO mock IPs).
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

DATA_DIR="/opt/games/var/WebApp.zerotier.one"
CFG_FILE="$DATA_DIR/config.json"
ZT_STATE="$DATA_DIR/zt-state"
SVC_DIR="/run/appstore/services/zerotier.one"
RUNTIME_FILE="$SVC_DIR/runtime.json"
WAKE_FILE="$SVC_DIR/wake"
SB_FILE="/run/appstore/statusbar/zerotier.one.json"
SW_FILE="/run/appstore/switches/zerotier.one.json"
APP_ZT_BIN="/opt/games/usr/appstore/webapps/zerotier.one/bin/zerotier-one"
RUN_ZT_BIN="/run/appstore/bin/zerotier-one"

mkdir -p "$DATA_DIR" "$ZT_STATE" "$SVC_DIR" /run/appstore/bin /run/appstore/statusbar /run/appstore/switches

init_cfg() {
    if [ ! -s "$CFG_FILE" ] || ! jq -e 'type == "object"' "$CFG_FILE" >/dev/null 2>&1; then
        local itmp="${CFG_FILE}.init.$$"
        jq -n '{
            enabled: false,
            network_id: "",
            show_topbar: true,
            style: {
                label: "ZT",
                theme: "auto",
                display_mode: "full",
                dot: "green",
                bg_color: "",
                text_color: "",
                border_color: "",
                radius: 16,
                show_dot: true,
                anchor: "auto_left"
            },
            saved_networks: []
        }' > "$itmp"
        mv -f "$itmp" "$CFG_FILE"
    else
        # Migrate legacy v1/v2.0 configs cleanly: remove relay/mock fields, keep user network_id/saved_networks/style
        local mtmp="${CFG_FILE}.mig.$$"
        jq '
            del(.virtual_ip, .node_id, .mode, .engine_pref, .relay_server, .forward_ports)
            | .enabled = (if .enabled == true then true else false end)
            | .show_topbar = (if .show_topbar == false then false else true end)
            | .style = ({
                label:"ZT", theme:"auto", display_mode:"full", dot:"green",
                bg_color:"", text_color:"", border_color:"", radius:16,
                show_dot:true, anchor:"auto_left"
              } + (.style // {}))
            | .saved_networks = (
                (.saved_networks // [])
                | map(select((.id // "") != "8056c2e21c000001" or (.name // "") != "默认测试内网"))
              )
            | .network_id = (if (.network_id // "") == "8056c2e21c000001" and ((.saved_networks | length) == 0) then "" else (.network_id // "") end)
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

# Return an actually executable native zerotier-one path (atomic stage to /run tmpfs to avoid ETXTBSY)
find_exec_zt_bin() {
    # Fast path: reuse already-staged executable in /run unless bundled binary is newer
    if [ -x "$RUN_ZT_BIN" ]; then
        if [ ! -f "$APP_ZT_BIN" ] || [ ! "$APP_ZT_BIN" -nt "$RUN_ZT_BIN" ]; then
            if "$RUN_ZT_BIN" -v >/dev/null 2>&1; then
                echo "$RUN_ZT_BIN"
                return 0
            fi
        fi
    fi
    local p tmp_bin
    for p in "$APP_ZT_BIN" /usr/sbin/zerotier-one /usr/bin/zerotier-one /opt/games/usr/zerotier/zerotier-one /opt/games/usr/appstore/bin/zerotier-one; do
        if [ -f "$p" ]; then
            if [ -x "$p" ] && "$p" -v >/dev/null 2>&1; then
                echo "$p"
                return 0
            fi
            tmp_bin="${RUN_ZT_BIN}.stage.$$"
            if cp -f "$p" "$tmp_bin" 2>/dev/null && chmod 755 "$tmp_bin" 2>/dev/null && mv -f "$tmp_bin" "$RUN_ZT_BIN" 2>/dev/null; then
                if "$RUN_ZT_BIN" -v >/dev/null 2>&1; then
                    echo "$RUN_ZT_BIN"
                    return 0
                fi
            else
                rm -f "$tmp_bin" 2>/dev/null || true
            fi
        fi
    done
    echo ""
    return 0
}

apply_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    iptables -w 2 -C INPUT -i zt+ -j ACCEPT 2>/dev/null || iptables -w 2 -I INPUT -i zt+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -C OUTPUT -o zt+ -j ACCEPT 2>/dev/null || iptables -w 2 -I OUTPUT -o zt+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -C INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || iptables -w 2 -I INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || true
}

clear_fw_rules() {
    if ! command -v iptables >/dev/null 2>&1; then return 0; fi
    iptables -w 2 -D INPUT -i zt+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -D OUTPUT -o zt+ -j ACCEPT 2>/dev/null || true
    iptables -w 2 -D INPUT -p udp --dport 9993 -j ACCEPT 2>/dev/null || true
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
        OK)
            if [ -n "$ip" ]; then echo "已组网在线"; else echo "已授权·等待分配 IP"; fi
            ;;
        ACCESS_DENIED)
            echo "待控制台授权"
            ;;
        NOT_FOUND)
            echo "网络 ID 不存在"
            ;;
        REQUESTING_CONFIGURATION|STARTING)
            echo "正在握手 Planet"
            ;;
        EXEC_BLOCKED)
            echo "内核禁止执行二进制"
            ;;
        NO_TUN)
            echo "缺少 /dev/net/tun"
            ;;
        NO_NETWORK)
            echo "未设置网络 ID"
            ;;
        *)
            echo "连接中 (${st:-INIT})"
            ;;
    esac
}

publish_surfaces() {
    local en="$1" nwid="$2" show_tb="$3" vip="$4" nid="$5" net_st="$6" online="$7" msg="$8" zt_ver="$9" zt_dev="${10}" peers_cnt="${11}" has_bin="${12}"
    local st_lbl st_theme st_dmode st_dot st_bg st_txt st_bd st_rad st_sdot st_anchor
    st_lbl="$(jq -r '.style.label // "ZT"' "$CFG_FILE" 2>/dev/null || echo "ZT")"
    if [ -z "$st_lbl" ]; then st_lbl="ZT"; fi
    st_theme="$(jq -r '.style.theme // "auto"' "$CFG_FILE" 2>/dev/null || echo "auto")"
    st_dmode="$(jq -r '.style.display_mode // "full"' "$CFG_FILE" 2>/dev/null || echo "full")"
    st_dot="$(jq -r '.style.dot // "green"' "$CFG_FILE" 2>/dev/null || echo "green")"
    st_bg="$(jq -r '.style.bg_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_txt="$(jq -r '.style.text_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_bd="$(jq -r '.style.border_color // ""' "$CFG_FILE" 2>/dev/null || echo "")"
    st_rad="$(jq -r '.style.radius // 16' "$CFG_FILE" 2>/dev/null || echo 16)"
    case "$st_rad" in ''|*[!0-9]*) st_rad=16 ;; esac
    st_sdot="$(jq -r 'if .style.show_dot == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    if [ "$st_sdot" != "false" ]; then st_sdot="true"; fi
    st_anchor="$(jq -r '.style.anchor // "auto_left"' "$CFG_FILE" 2>/dev/null || echo "auto_left")"

    local cn_label
    cn_label="$(status_label_cn "$net_st" "$en" "$vip")"

    # Statusbar capsule JSON
    if [ "$show_tb" = "true" ]; then
        local dot="gray" det="已暂停"
        if [ "$en" = "true" ]; then
            if [ "$online" = "true" ] && [ -n "$vip" ]; then
                dot="$st_dot"
                det="$vip"
            elif [ "$net_st" = "ACCESS_DENIED" ]; then
                dot="amber"
                if [ -n "$nid" ]; then det="待授权 ${nid}"; else det="待控制台授权"; fi
            elif [ "$net_st" = "NOT_FOUND" ] || [ "$net_st" = "EXEC_BLOCKED" ] || [ "$net_st" = "NO_TUN" ]; then
                dot="red"
                det="$cn_label"
            elif [ -z "$nwid" ]; then
                dot="gray"
                det="未配置网络"
            else
                dot="amber"
                det="握手中..."
            fi
        fi
        local sub="NET: ${nwid:-未设置}"
        if [ -n "$nid" ]; then
            sub="Node ${nid} · NET ${nwid:-未设置}"
        fi
        local tmp="${SB_FILE}.tmp.$$"
        jq -n --arg id "zerotier.one" --arg lbl "$st_lbl" --arg det "$det" \
              --arg tit "ZeroTier 车载异地组网" --arg sub "$sub" --arg nwid "$nwid" \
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
        sw_sub="已暂停 · NET ${nwid:-未设置}"
    elif [ "$online" = "true" ] && [ -n "$vip" ]; then
        sw_sub="在线 ${vip} (${zt_dev:-zt0}) · Node ${nid}"
    elif [ "$net_st" = "ACCESS_DENIED" ]; then
        sw_sub="待授权 Node ${nid} · 请在控制台勾选"
    else
        sw_sub="${cn_label} · NET ${nwid:-未设置}"
    fi
    jq -n --arg id "zerotier.one" --arg tit "ZeroTier 车载异地组网" --arg sub "$sw_sub" \
          --argjson en "$en" --arg ts "$(date -Iseconds)" \
          '{app_id:$id, title:$tit, subtitle:$sub, enabled:$en, updated_at:$ts}' > "$sw_tmp"
    mv -f "$sw_tmp" "$SW_FILE"

    local style_obj saved_arr has_tun="false"
    style_obj="$(jq -c '.style // {}' "$CFG_FILE" 2>/dev/null || echo '{}')"
    saved_arr="$(jq -c '.saved_networks // []' "$CFG_FILE" 2>/dev/null || echo '[]')"
    if has_tun_dev; then has_tun="true"; fi
    case "$peers_cnt" in ''|*[!0-9]*) peers_cnt=0 ;; esac

    local out_json
    out_json="$(jq -n \
        --argjson en "$en" \
        --argjson onl "$online" \
        --arg nwid "$nwid" \
        --argjson stb "$show_tb" \
        --arg vip "$vip" \
        --arg nid "$nid" \
        --arg net_st "$net_st" \
        --arg cn_lbl "$cn_label" \
        --arg msg "$msg" \
        --arg zt_ver "$zt_ver" \
        --arg zt_dev "$zt_dev" \
        --argjson peers "$peers_cnt" \
        --argjson style "$style_obj" \
        --argjson saved "$saved_arr" \
        --argjson has_tun "$has_tun" \
        --argjson has_bin "$has_bin" \
        --arg ts "$(date -Iseconds)" \
        '{
            ok: true,
            version: "2.1.2",
            enabled: $en,
            online: $onl,
            network_id: $nwid,
            show_topbar: $stb,
            virtual_ip: $vip,
            node_id: $nid,
            mode: "native-tun",
            net_status: $net_st,
            status_label: $cn_lbl,
            zt_version: $zt_ver,
            zt_dev: $zt_dev,
            peers_count: $peers,
            message: $msg,
            style: $style,
            saved_networks: $saved,
            tun_available: $has_tun,
            zerotier_bin_found: $has_bin,
            updated_at: $ts
        }')"
    local rtmp="${RUNTIME_FILE}.tmp.$$"
    printf '%s\n' "$out_json" > "$rtmp" && mv -f "$rtmp" "$RUNTIME_FILE"
    printf '%s\n' "$out_json"
}

sync_runtime_and_topbar() {
    local reconnect="${1:-false}"
    init_cfg

    local en nwid show_tb
    en="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
    if [ "$en" != "true" ]; then en="false"; fi
    nwid="$(jq -r '.network_id // ""' "$CFG_FILE" 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -cd '0-9a-f')"
    show_tb="$(jq -r 'if .show_topbar == false then "false" else "true" end' "$CFG_FILE" 2>/dev/null || echo "true")"
    if [ "$show_tb" != "false" ]; then show_tb="true"; fi

    local nid="" vip="" net_st="OFFLINE" online="false" msg="" zt_ver="" zt_dev="" peers_cnt=0
    if [ -f "$ZT_STATE/identity.public" ]; then
        nid="$(cut -d: -f1 "$ZT_STATE/identity.public" 2>/dev/null || true)"
    fi

    local zt_bin
    zt_bin="$(find_exec_zt_bin)"
    if [ -z "$zt_bin" ]; then
        local xpin_st
        xpin_st="$(cat /sys/kernel/security/xpin/enforce 2>/dev/null || echo unknown)"
        msg="内置 zerotier-one 1.16.2 二进制无法执行（xpin/enforce=${xpin_st}），请检查车机开发环境权限"
        publish_surfaces "$en" "$nwid" "$show_tb" "" "$nid" "EXEC_BLOCKED" "false" "$msg" "" "" 0 "false"
        return 0
    fi
    zt_ver="$("$zt_bin" -v 2>/dev/null | head -n1 | tr -d '\r\n' || true)"

    if ! has_tun_dev; then
        msg="系统未提供 /dev/net/tun 虚拟网卡设备，无法启动原生 ZeroTier"
        publish_surfaces "$en" "$nwid" "$show_tb" "" "$nid" "NO_TUN" "false" "$msg" "$zt_ver" "" 0 "true"
        return 0
    fi

    if [ "$en" = "true" ]; then
        if [ -z "$nwid" ]; then
            publish_surfaces "$en" "$nwid" "$show_tb" "" "$nid" "NO_NETWORK" "false" "请输入您的 16 位 ZeroTier 网络 ID 后点击加入网络" "$zt_ver" "" 0 "true"
            return 0
        fi

        apply_fw_rules
        # Auto-bounce UDP 9993 when vehicle roams between Wi-Fi and LTE default route
        local cur_def_if="" prev_def_if=""
        cur_def_if="$(ip route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' || true)"
        if [ -f "$SVC_DIR/last_def_if" ]; then
            prev_def_if="$(cat "$SVC_DIR/last_def_if" 2>/dev/null | tr -d ' \r\n' || true)"
        fi
        if [ -n "$cur_def_if" ]; then
            if [ -n "$prev_def_if" ] && [ "$cur_def_if" != "$prev_def_if" ]; then
                reconnect="true"
            fi
            printf '%s\n' "$cur_def_if" > "$SVC_DIR/last_def_if" 2>/dev/null || true
        fi
        if [ "$reconnect" = "true" ]; then
            pkill -f "zerotier-one.*$ZT_STATE" 2>/dev/null || true
            sleep 0.4
        fi

        if ! pgrep -f "zerotier-one.*$ZT_STATE" >/dev/null 2>&1; then
            nohup "$zt_bin" -p9993 "$ZT_STATE" >/var/log/appstore-zt-daemon.log 2>&1 </dev/null &
            local i
            for i in 1 2 3 4 5 6 7 8 9 10; do
                if [ -s "$ZT_STATE/authtoken.secret" ] && "$zt_bin" -q -D"$ZT_STATE" info >/dev/null 2>&1; then
                    break
                fi
                sleep 0.25
            done
        fi

        # Explicitly leave & remove every stale network that does not match $nwid
        local cf old_id
        for cf in "$ZT_STATE/networks.d"/*.conf; do
            [ -e "$cf" ] || continue
            old_id="$(basename "$cf" .conf)"
            if [ "$old_id" != "$nwid" ]; then
                "$zt_bin" -q -D"$ZT_STATE" leave "$old_id" >/dev/null 2>&1 || true
                rm -f "$cf" "$ZT_STATE/networks.d/${old_id}.local.conf" 2>/dev/null || true
            fi
        done
        "$zt_bin" -q -D"$ZT_STATE" join "$nwid" >/dev/null 2>&1 || true

        local info_out
        info_out="$("$zt_bin" -q -D"$ZT_STATE" info 2>/dev/null || true)"
        if [ -n "$info_out" ]; then
            local info_nid
            info_nid="$(printf '%s' "$info_out" | awk '{print $3}')"
            if [ -n "$info_nid" ]; then nid="$info_nid"; fi
        fi

        local nets_json
        nets_json="$("$zt_bin" -q -D"$ZT_STATE" listnetworks -j 2>/dev/null || true)"
        if [ -n "$nets_json" ] && printf '%s' "$nets_json" | jq -e 'type == "array"' >/dev/null 2>&1; then
            net_st="$(printf '%s' "$nets_json" | jq -r --arg id "$nwid" '(.[]? | select(.nwid == $id or .id == $id) | .status) // "REQUESTING_CONFIGURATION"' 2>/dev/null | head -n1 || echo "REQUESTING_CONFIGURATION")"
            vip="$(printf '%s' "$nets_json" | jq -r --arg id "$nwid" '(.[]? | select(.nwid == $id or .id == $id) | (.assignedAddresses[0] // ""))' 2>/dev/null | head -n1 | cut -d/ -f1 || true)"
            zt_dev="$(printf '%s' "$nets_json" | jq -r --arg id "$nwid" '(.[]? | select(.nwid == $id or .id == $id) | (.portDeviceName // ""))' 2>/dev/null | head -n1 || true)"
        else
            net_st="REQUESTING_CONFIGURATION"
        fi
        if [ -z "$vip" ] && [ "$net_st" = "OK" ]; then
            vip="$(ip -4 addr show 2>/dev/null | awk '/inet .* zt/ {sub(/\/.*/, "", $2); print $2; exit}' || true)"
        fi
        local peers_json
        peers_json="$("$zt_bin" -q -D"$ZT_STATE" peers -j 2>/dev/null || true)"
        if [ -n "$peers_json" ]; then
            peers_cnt="$(printf '%s' "$peers_json" | jq 'length' 2>/dev/null || echo 0)"
        fi

        if [ "$net_st" = "OK" ] && [ -n "$vip" ]; then
            online="true"
            msg="原生 zerotier-one ${zt_ver} 已组网在线 (${vip} / ${zt_dev:-zt0}) · 可直接 SSH root@${vip} 连入车机"
        elif [ "$net_st" = "ACCESS_DENIED" ]; then
            msg="节点 ${nid} 已请求加入 ${nwid}，请登录 my.zerotier.com 勾选授权该 Node ID"
        elif [ "$net_st" = "NOT_FOUND" ]; then
            msg="ZeroTier 网络 ID ${nwid} 不存在，请核对 16 位十六进制 ID"
        else
            msg="节点 ${nid:-初始化中} 正在向 ZeroTier 网络 ${nwid} 请求配置 (${net_st})..."
        fi
    else
        local cf old_id
        for cf in "$ZT_STATE/networks.d"/*.conf; do
            [ -e "$cf" ] || continue
            old_id="$(basename "$cf" .conf)"
            "$zt_bin" -q -D"$ZT_STATE" leave "$old_id" >/dev/null 2>&1 || true
        done
        pkill -f "zerotier-one.*$ZT_STATE" 2>/dev/null || true
        clear_fw_rules
        msg="ZeroTier 原生守护已暂停"
    fi

    publish_surfaces "$en" "$nwid" "$show_tb" "$vip" "$nid" "$net_st" "$online" "$msg" "$zt_ver" "$zt_dev" "$peers_cnt" "true"
}

do_join_id() {
    local raw_id="$1"
    local target_id
    target_id="$(printf '%s' "$raw_id" | tr '[:upper:]' '[:lower:]' | tr -cd '0-9a-f')"
    if [[ "$target_id" =~ ^[0-9a-f]{16}$ ]]; then
        local tmp="${CFG_FILE}.tmp.$$"
        jq --arg n "$target_id" '
            .enabled = true
            | .network_id = $n
            | .saved_networks = (
                if ((.saved_networks // []) | map(.id) | index($n)) != null
                then (.saved_networks // [])
                else ((.saved_networks // []) + [{id:$n, name:("网络 " + ($n[0:6]) + "...")}])
                end
            )
        ' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true"
    else
        jq -n '{ok:false, message:"Network ID 必须是 16 位十六进制字符（0-9 / a-f）"}'
        exit 1
    fi
}

init_cfg
CMD="${1:-status}"
ARG="${2:-}"
if [ -z "$ARG" ] && [[ "$CMD" == *" "* ]]; then
    ARG="${CMD#* }"
    CMD="${CMD%% *}"
fi

if [[ "$CMD" == statusbar-join-* ]]; then
    do_join_id "${CMD#statusbar-join-}"
    exit 0
fi

case "$CMD" in
    status|switch-status)
        sync_runtime_and_topbar "false"
        ;;
    s3-wake)
        en_now="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
        if [ "$en_now" = "true" ]; then
            if [ -z "$(ip route show default 2>/dev/null | head -n1 || true)" ]; then
                sleep 1
            fi
            sync_runtime_and_topbar "true"
        else
            sync_runtime_and_topbar "false"
        fi
        ;;
    reconnect)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true"
        ;;
    toggle|statusbar-toggle|switch-toggle)
        cur="$(jq -r 'if .enabled == true then "true" else "false" end' "$CFG_FILE" 2>/dev/null || echo "false")"
        nxt="true"
        if [ "$cur" = "true" ]; then nxt="false"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson e "$nxt" '.enabled = $e' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true"
        ;;
    switch-on)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = true' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "true"
        ;;
    switch-off|leave)
        tmp="${CFG_FILE}.tmp.$$"
        jq '.enabled = false' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        signal_service_wake
        sync_runtime_and_topbar "false"
        ;;
    join)
        do_join_id "$ARG"
        ;;
    topbar)
        stb="true"
        if [ "$ARG" = "off" ] || [ "$ARG" = "false" ]; then stb="false"; fi
        tmp="${CFG_FILE}.tmp.$$"
        jq --argjson s "$stb" '.show_topbar = $s' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar "false"
        ;;
    style-b64)
        patch_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        if [ -n "$patch_json" ] && printf '%s' "$patch_json" | jq -e 'type == "object"' >/dev/null 2>&1; then
            tmp="${CFG_FILE}.tmp.$$"
            jq --argjson p "$patch_json" '.style = ((.style // {}) + $p)' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
            sync_runtime_and_topbar "false"
        else
            jq -n '{ok:false, message:"无效样式参数"}'
            exit 1
        fi
        ;;
    save-net-b64)
        net_json="$(printf '%s' "$ARG" | openssl base64 -d -A 2>/dev/null || true)"
        nid_new="$(printf '%s' "$net_json" | jq -r '.id // ""' 2>/dev/null | tr '[:upper:]' '[:lower:]' | tr -cd '0-9a-f')"
        nname_new="$(printf '%s' "$net_json" | jq -r '.name // ""' 2>/dev/null | cut -c1-24)"
        if [[ "$nid_new" =~ ^[0-9a-f]{16}$ ]]; then
            if [ -z "$nname_new" ]; then nname_new="网络 ${nid_new:0:6}"; fi
            tmp="${CFG_FILE}.tmp.$$"
            jq --arg id "$nid_new" --arg nm "$nname_new" '
                .saved_networks = (
                    ((.saved_networks // []) | map(select(.id != $id))) + [{id:$id, name:$nm}]
                )
            ' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
            do_join_id "$nid_new"
        else
            jq -n '{ok:false, message:"收藏网络 ID 必须是 16 位十六进制"}'
            exit 1
        fi
        ;;
    del-net)
        tmp="${CFG_FILE}.tmp.$$"
        jq --arg id "$ARG" '.saved_networks = ((.saved_networks // []) | map(select(.id != $id)))' "$CFG_FILE" > "$tmp" && mv -f "$tmp" "$CFG_FILE"
        sync_runtime_and_topbar "false"
        ;;
    on-stop|on-uninstall)
        pkill -f "zerotier-one.*$ZT_STATE" 2>/dev/null || true
        clear_fw_rules
        rm -f "$SB_FILE" "$SW_FILE" "$RUNTIME_FILE" "$WAKE_FILE"
        jq -n '{ok:true, app_id:"zerotier.one", stopped:true}'
        ;;
    *)
        sync_runtime_and_topbar "false"
        ;;
esac
