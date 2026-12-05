# shellcheck shell=bash
# lib/chain.sh — 家宽链式代理（HTTP / HTTPS / SOCKS5）
#
# 设计约束（见 2026-12-04 新功能指令）：
#   * 只改 Xray 的 outbounds，不动 inbounds：Reality 的端口/UUID/SNI/私钥/ShortId
#     一个字节都不碰，客户端链接因此完全不变。
#   * 生效前必须先用 curl 经代理取一次出口 IP；取不到就中止，现网配置不动。
#   * 切换走「快照 → 临时文件 → xray -test → 原子替换 → 重启并验证」。
#   * 账密只落 600 的状态文件，状态输出里脱敏。

CHAIN_STATE="${CHAIN_STATE:-${DSH_STATE_DIR}/chain.conf}"
CHAIN_ORIG="${CHAIN_ORIG:-${DSH_STATE_DIR}/chain-orig.json}"
CHAIN_TAG="${CHAIN_TAG:-dsh-chain}"
CHAIN_TIMEOUT="${CHAIN_TIMEOUT:-8}"
# 变更确认：后台 systemd-run 一次性定时器，超时自动回滚（断线也生效）。
CHAIN_CONFIRM_SECONDS="${CHAIN_CONFIRM_SECONDS:-180}"
CHAIN_TIMER_UNIT="${CHAIN_TIMER_UNIT:-dsh-chain-rollback}"
CHAIN_TIMER_STATE="${CHAIN_TIMER_STATE:-${DSH_STATE_DIR}/chain.timer}"
CHAIN_ROLLBACK_SCRIPT="${CHAIN_ROLLBACK_SCRIPT:-${DSH_STATE_DIR}/chain-rollback.sh}"

chain_state_dir() {
    mkdir -p "${DSH_STATE_DIR}" 2>/dev/null || true
    chmod 700 "${DSH_STATE_DIR}" 2>/dev/null || true
}

# chain_load: sets CHAIN_TYPE/HOST/PORT/USER/PASS from the state file.
# Returns 1 when no chain has ever been configured.
chain_load() {
    [[ -f "${CHAIN_STATE}" ]] || return 1
    CHAIN_TYPE=""; CHAIN_HOST=""; CHAIN_PORT=""; CHAIN_USER=""; CHAIN_PASS=""
    local k v
    while IFS='=' read -r k v; do
        case "${k}" in
            type) CHAIN_TYPE="${v}" ;;
            host) CHAIN_HOST="${v}" ;;
            port) CHAIN_PORT="${v}" ;;
            user) CHAIN_USER="${v}" ;;
            pass) CHAIN_PASS="${v}" ;;
        esac
    done < "${CHAIN_STATE}"
    [[ -n "${CHAIN_TYPE}" && -n "${CHAIN_HOST}" && -n "${CHAIN_PORT}" ]]
}

# chain_save <type> <host> <port> [user] [pass]
chain_save() {
    chain_state_dir
    umask 077
    {
        printf 'type=%s\n' "$1"
        printf 'host=%s\n' "$2"
        printf 'port=%s\n' "$3"
        printf 'user=%s\n' "${4:-}"
        printf 'pass=%s\n' "${5:-}"
    } > "${CHAIN_STATE}"
    chmod 600 "${CHAIN_STATE}"
}


# chain_parse_uri <uri>: 解析 socks5://user:pass@host:port 这类链接，
# 输出 "type host port user pass"（密码里的特殊字符会被正确解码）。
# 不打印、不记录密码本身；解析失败返回 1。
chain_parse_uri() {
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - "$1" <<'PYX'
import sys, urllib.parse
raw = sys.argv[1].strip()
try:
    u = urllib.parse.urlparse(raw)
    scheme = (u.scheme or "").lower()
    kinds = {"socks5": "socks5", "socks5h": "socks5", "http": "http", "https": "https"}
    if scheme not in kinds or not u.hostname:
        raise ValueError("scheme/host")
    if u.fragment or u.query:
        # 未编码的 # 或 ? 会被当成 fragment/query，密码会被悄悄截断。
        raise ValueError("fragment/query")
    port = u.port or (1080 if kinds[scheme] == "socks5" else 8080)
    if not (1 <= int(port) <= 65535):
        raise ValueError("port")
    user = urllib.parse.unquote(u.username or "")
    password = urllib.parse.unquote(u.password or "")
except ValueError as exc:
    msg = str(exc)
    if msg == "fragment/query":
        sys.stderr.write("链接解析失败：密码里的 # 或 ? 必须写成 %23 / %3F\n")
    elif msg == "port":
        sys.stderr.write("链接解析失败：端口必须在 1-65535 之间\n")
    else:
        sys.stderr.write("链接解析失败：只支持 socks5:// / http:// / https://，且必须带 host 与 port\n")
    sys.exit(2)
except Exception:
    sys.stderr.write("链接解析失败：请检查链接格式\n")
    sys.exit(2)
print(kinds[scheme])
print(u.hostname)
print(int(port))
print(user)
print(password)
PYX
}

chain_validate_type() {
    case "$1" in
        http|https|socks5) return 0 ;;
        *) return 1 ;;
    esac
}

chain_validate_port() {
    [[ "$1" =~ ^[0-9]+$ ]] || return 1
    (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

# chain_proxy_url: prints curl-compatible proxy URL (credentials URL-encoded).
chain_proxy_url() {
    local scheme="${CHAIN_TYPE}" auth=""
    [[ "${scheme}" == "https" ]] && scheme="http"
    if [[ -n "${CHAIN_USER}" ]]; then
        auth="$(url_encode "${CHAIN_USER}")"
        [[ -n "${CHAIN_PASS}" ]] && auth="${auth}:$(url_encode "${CHAIN_PASS}")"
        auth="${auth}@"
    fi
    printf '%s://%s%s:%s' "${scheme}" "${auth}" "${CHAIN_HOST}" "${CHAIN_PORT}"
}

# chain_probe [proxy-url]: prints the egress IP seen through the proxy.
# Any failure (DNS, timeout, HTTP error, non-IP answer) returns 1.
chain_probe() {
    local proxy ip
    proxy="$(chain_proxy_url)"
    command -v curl >/dev/null 2>&1 || return 1
    ip="$(curl -fsS --max-time "${CHAIN_TIMEOUT}" --proxy "${proxy}" \
            https://api.ipify.org 2>/dev/null | tr -d '[:space:]')" || return 1
    [[ "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    printf '%s' "${ip}"
}

# chain_render <src> <dst>: write a config with the chain outbound first.
# Inbounds are copied verbatim; only outbounds are reordered/extended.
chain_render() {
    local src="$1" dst="$2"
    command -v python3 >/dev/null 2>&1 || { log_error "家宽代理需要 python3（Debian: apt-get install -y python3）"; return 1; }
    python3 - "${src}" "${dst}" "${CHAIN_TAG}" "${CHAIN_TYPE}" "${CHAIN_HOST}" "${CHAIN_PORT}" "${CHAIN_USER}" "${CHAIN_PASS}" <<'PY'
import json, sys, os
src, dst, tag, typ, host, port, user, password = sys.argv[1:9]
with open(src) as f:
    cfg = json.load(f)

if typ in ("http", "https"):
    proto = "http"
elif typ == "socks5":
    proto = "socks"
else:
    sys.exit(3)

server = {"address": host, "port": int(port)}
if user:
    server["users"] = [{"user": user, "pass": password}]
outbound = {"tag": tag, "protocol": proto, "settings": {"servers": [server]}}

outs = [o for o in cfg.get("outbounds", []) if o.get("tag") != tag]
outs.insert(0, outbound)
cfg["outbounds"] = outs
# UDP 不能走 SOCKS 出站（Xray 的 socks outbound 不承载 UDP），而且 VLESS+Vision
# 对 UDP 支持也有限；链式模式下把 UDP 显式送回直出，避免客户端 DNS/QUIC 全断。
routing = cfg.get("routing") or {}
rules = [r for r in routing.get("rules", [])
         if not (r.get("type") == "field" and r.get("network") == "udp"
                 and r.get("outboundTag") == "direct")]
rules.insert(0, {"type": "field", "network": "udp", "outboundTag": "direct"})
routing["rules"] = rules
cfg["routing"] = routing

tmp = dst + ".tmp"
with open(tmp, "w") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.replace(tmp, dst)
PY
}

chain_active() {
    [[ -f "${XRAY_CONF}" ]] || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    python3 - "${XRAY_CONF}" "${CHAIN_TAG}" <<'PY' >/dev/null 2>&1
import json, sys
cfg = json.load(open(sys.argv[1]))
sys.exit(0 if any(o.get("tag") == sys.argv[2] for o in cfg.get("outbounds", [])) else 1)
PY
}


# chain_install_config <src> [dst]: 同目录临时文件 + 权限收敛 + rename 原子替换。
# 现网 config.json 绝不被就地截断。
chain_install_config() {
    local src="$1" dst="${2:-${XRAY_CONF}}" dir tmp
    dir="$(dirname "${dst}")"
    tmp="$(mktemp "${dir}/.dsh-chain.XXXXXX")" || return 1
    if ! install -m 640 -o root -g "${XRAY_GROUP:-xray}" "${src}" "${tmp}" 2>/dev/null; then
        rm -f -- "${tmp}" 2>/dev/null || true
        return 1
    fi
    if ! mv -f -- "${tmp}" "${dst}"; then
        rm -f -- "${tmp}" 2>/dev/null || true
        return 1
    fi
    return 0
}

# chain_apply: probe → snapshot → render → xray -test → atomic install →
# restart → verify. Any failure restores the pre-change snapshot.
chain_apply() {
    local ip tmp snap
    ip="$(chain_probe)" || {
        log_error "测通失败：经这个代理取不到出口 IP（地址/端口/账密/协议任一不对都会这样）。现网配置未改动。"
        return 1
    }
    log_info "测通成功，代理出口 IP：${ip}"

    [[ -f "${CHAIN_ORIG}" ]] || cp -a "${XRAY_CONF}" "${CHAIN_ORIG}"
    chmod 600 "${CHAIN_ORIG}" 2>/dev/null || true

    snap="$(snapshot_create)" || { log_error "变更前快照失败，已中止。"; return 1; }
    log_info "变更前快照：${snap}"

    tmp="$(mktemp --suffix=.json)"
    if ! chain_render "${XRAY_CONF}" "${tmp}"; then
        rm -f -- "${tmp}"; log_error "生成配置失败，已中止。"; return 1
    fi
    if ! "${XRAY_BIN}" run -test -c "${tmp}" >/dev/null 2>&1; then
        rm -f -- "${tmp}"; log_error "xray -test 未通过，已中止（现网未改动）。"; return 1
    fi
    if ! chain_install_config "${tmp}" "${XRAY_CONF}"; then
        rm -f -- "${tmp}"; log_error "写入配置失败（权限或磁盘），已中止。"; return 1
    fi
    rm -f -- "${tmp}"

    if ! service_restart; then
        log_error "xray 重启失败，正在回滚…"
        chain_restore_orig
        return 1
    fi
    local port
    port="$(read_node_param port 2>/dev/null || true)"
    port="${port:-443}"
    if ! wait_for_listening "${port}"; then
        log_error "重启后 443 未监听，正在回滚…"
        chain_restore_orig
        return 1
    fi
    log_info "家宽代理已开启（${CHAIN_TYPE}://${CHAIN_HOST}:${CHAIN_PORT}），出口 IP ${ip}。客户端链接无需改动。"
    return 0
}

chain_restore_orig() {
    [[ -f "${CHAIN_ORIG}" ]] || return 1
    chain_install_config "${CHAIN_ORIG}" "${XRAY_CONF}" || return 1
    service_restart || return 1
    return 0
}

chain_disable() {
    # 先拆弹再清理：180 秒内关链重开时，旧定时器不能再误杀新链。
    chain_cancel_timer
    if chain_active; then
        if ! chain_restore_orig; then
            log_error "恢复原始配置失败；请用菜单 5 回滚快照。"
            return 1
        fi
    fi
    rm -f -- "${CHAIN_STATE}" "${CHAIN_ORIG}" 2>/dev/null || true
    log_info "已关闭家宽代理，切回 VPS 直出。客户端链接未变。"
    return 0
}

chain_mask_user() {
    [[ -n "${CHAIN_USER}" ]] && printf '%s' "${CHAIN_USER}" || printf '(无)'
}

chain_status_line() {
    if chain_active; then
        chain_load 2>/dev/null || true
        printf '[已启用 · %s]' "$(printf '%s' "${CHAIN_TYPE}" | tr '[:lower:]' '[:upper:]')"
    else
        printf '[未启用]'
    fi
}


# ---------------------------------------------------------- 回滚定时器 ----
# 真正的后台兜底：systemd-run 一次性定时器，SSH 断线/终端关闭也会在
# CHAIN_CONFIRM_SECONDS 秒后触发 chain emergency-rollback。

chain_timer_state_write() {
    chain_state_dir
    printf 'unit=%s\ndeadline=%s\n' "${CHAIN_TIMER_UNIT}" "$(( $(date +%s) + CHAIN_CONFIRM_SECONDS ))" \
        > "${CHAIN_TIMER_STATE}"
    chmod 600 "${CHAIN_TIMER_STATE}" 2>/dev/null || true
}

chain_start_timer() {
    local launcher="${DSH_LAUNCHER:-/usr/local/bin/DSH}"
    chain_state_dir
    cat > "${CHAIN_ROLLBACK_SCRIPT}" <<EOF
#!/usr/bin/env bash
exec "${launcher}" chain emergency-rollback
EOF
    chmod 700 "${CHAIN_ROLLBACK_SCRIPT}"
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf 'timer-start %s %s\n' "${CHAIN_TIMER_UNIT}" "${CHAIN_CONFIRM_SECONDS}" \
            >> "${CHAIN_TEST_TIMER_LOG:-/dev/null}" 2>/dev/null || true
        chain_timer_state_write
        return 0
    fi
    if ! systemd-run --unit="${CHAIN_TIMER_UNIT}" --on-active="${CHAIN_CONFIRM_SECONDS}" \
            --timer-property=AccuracySec=1s --collect "${CHAIN_ROLLBACK_SCRIPT}" >/dev/null 2>&1; then
        log_error "回滚定时器启动失败；为避免留下无兜底的家宽出口，立即回滚。"
        chain_emergency_rollback
        return 1
    fi
    chain_timer_state_write
    log_info "已挂起 ${CHAIN_CONFIRM_SECONDS} 秒回滚定时器（${CHAIN_TIMER_UNIT}）：不确认就自动切回直出。"
    return 0
}

chain_cancel_timer() {
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf 'timer-cancel %s\n' "${CHAIN_TIMER_UNIT}" \
            >> "${CHAIN_TEST_TIMER_LOG:-/dev/null}" 2>/dev/null || true
    else
        systemctl stop "${CHAIN_TIMER_UNIT}.timer" >/dev/null 2>&1 || true
        systemctl stop "${CHAIN_TIMER_UNIT}.service" >/dev/null 2>&1 || true
        systemctl reset-failed "${CHAIN_TIMER_UNIT}.service" >/dev/null 2>&1 || true
    fi
    rm -f -- "${CHAIN_TIMER_STATE}" "${CHAIN_ROLLBACK_SCRIPT}" 2>/dev/null || true
    return 0
}

chain_timer_running() {
    [[ -f "${CHAIN_TIMER_STATE}" ]] || return 1
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        return 0
    fi
    systemctl is-active --quiet "${CHAIN_TIMER_UNIT}.timer"
}

# chain_emergency_rollback: 定时器触发或手动兜底。只有「还原 + 重启 + 端口」
# 全部成功才清理备份；失败一律保留 CHAIN_ORIG / CHAIN_STATE 供人工接手。
chain_emergency_rollback() {
    local port
    if [[ ! -f "${CHAIN_ORIG}" ]]; then
        log_error "自动回滚：找不到变更前配置备份 ${CHAIN_ORIG}；未做任何改动。"
        return 1
    fi
    log_warn "回滚定时器到期：正在切回变更前直出…"
    port="$(read_node_param port 2>/dev/null || true)"
    port="${port:-443}"
    local svc_ok=0
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        svc_ok=1
    elif systemctl is-active --quiet xray; then
        svc_ok=1
    fi
    if chain_install_config "${CHAIN_ORIG}" "${XRAY_CONF}" && service_restart && [[ "${svc_ok}" -eq 1 ]] && wait_for_listening "${port}"; then
        rm -f -- "${CHAIN_STATE}" "${CHAIN_ORIG}" "${CHAIN_TIMER_STATE}" "${CHAIN_ROLLBACK_SCRIPT}" 2>/dev/null || true
        log_info "已自动切回直出，xray active 且 ${port} 正常监听。"
        return 0
    fi
    log_error "自动回滚失败：配置或服务未恢复。已保留 ${CHAIN_ORIG} 与 ${CHAIN_STATE}；请手动处理（DSH chain off / 菜单 5）。"
    return 1
}

chain_cmd_confirm() {
    if [[ ! -f "${CHAIN_TIMER_STATE}" ]]; then
        printf '没有待确认的变更（可能已超时自动回滚）。\n'
        return 0
    fi
    chain_cancel_timer
    log_info "已确认保留家宽代理，回滚定时器已取消。"
    return 0
}

# ------------------------------------------------------------ 菜单 22 ----

chain_cmd_enable() {
    local t host port user pass uri
    printf '粘贴代理链接（如 socks5://user:pass@host:port），直接回车则手动填写: '
    read -r uri || uri=""
    if [[ -n "${uri}" ]]; then
        local -a f
        mapfile -t f < <(chain_parse_uri "${uri}")
        if [[ "${#f[@]}" -ne 5 ]]; then
            return 1
        fi
        t="${f[0]}"; host="${f[1]}"; port="${f[2]}"; user="${f[3]}"; pass="${f[4]}"
        printf '识别为：%s://%s:%s  用户：%s\n' "${t}" "${host}" "${port}" "${user:-(无)}"
        chain_validate_port "${port}" || { log_error "端口不合法：${port}"; return 1; }
    else
        printf '代理协议 [1] HTTP  [2] HTTPS  [3] SOCKS5（默认 3）: '
        read -r t || return 0
    case "${t}" in
        1) t="http" ;;
        2) t="https" ;;
        3|"") t="socks5" ;;
        http|https|socks5) ;;
        *) log_error "未知协议：${t}"; return 1 ;;
    esac
        chain_validate_type "${t}" || { log_error "协议只支持 http / https / socks5"; return 1; }

        printf '家宽地址（IP 或域名）: '
        read -r host || return 0
        [[ -n "${host}" ]] || { log_error "地址不能为空"; return 1; }

        printf '端口: '
        read -r port || return 0
        chain_validate_port "${port}" || { log_error "端口不合法：${port}"; return 1; }

        printf '用户名（没有直接回车）: '
        read -r user || user=""
        pass=""
        if [[ -n "${user}" ]]; then
            printf '密码（输入不回显）: '
            read -rs pass || pass=""
            printf '\n'
        fi
    fi

    # 先测通，再落盘、再改配置：测不通时现网一个字节都不动。
    CHAIN_TYPE="${t}"; CHAIN_HOST="${host}"; CHAIN_PORT="${port}"
    CHAIN_USER="${user}"; CHAIN_PASS="${pass}"
    local ip
    if ! ip="$(chain_probe)"; then
        log_error "测通失败：经 ${t}://${host}:${port} 取不到出口 IP。请核对协议/地址/端口/账密。现网配置未改动。"
        return 1
    fi
    log_info "测通成功，代理出口 IP：${ip}"
    chain_save "${t}" "${host}" "${port}" "${user}" "${pass}"
    chain_apply || return 1
    chain_start_timer || return 1
    if [[ -t 0 ]]; then
        printf '\n已生效。%s 秒内按回车确认保留；超时或 SSH 断线会自动回滚到变更前…' "${CHAIN_CONFIRM_SECONDS}"
        if read -r _; then
            chain_cmd_confirm
        fi
    else
        printf '已生效。请在 %s 秒内运行 `DSH chain confirm` 确认保留，否则自动回滚。\n' "${CHAIN_CONFIRM_SECONDS}"
    fi
    return 0
}

chain_cmd_status() {
    local ip
    if chain_load; then
        printf '配置：%s://%s:%s\n' "${CHAIN_TYPE}" "${CHAIN_HOST}" "${CHAIN_PORT}"
        printf '用户名：%s\n' "$(chain_mask_user)"
        [[ -n "${CHAIN_PASS}" ]] && printf '密码：***\n'
    else
        printf '配置：未配置\n'
    fi
    if chain_active; then
        printf '状态：%s\n' "$(ui_ok '[已启用]')"
        if ip="$(chain_probe 2>/dev/null)"; then
            printf '实测出口 IP：%s\n' "${ip}"
        else
            printf '实测出口 IP：%s\n' "$(ui_warn '取不到（代理可能已失效）')"
        fi
    else
        printf '状态：%s\n' "$(ui_off '[未启用 · VPS 直出]')"
        if ip="$(curl -fsS --max-time "${CHAIN_TIMEOUT}" https://api.ipify.org 2>/dev/null | tr -d '[:space:]')" && [[ -n "${ip}" ]]; then
            printf '当前出口 IP：%s\n' "${ip}"
        fi
    fi
}

chain_cmd_disable() {
    chain_active || { printf '当前没有开启家宽代理。\n'; return 0; }
    confirm "Impact: 出口会切回 VPS 直出，xray 会重启一次；Reality 链接不变。" || return 1
    chain_disable
}

chain_cmd_rollback() {
    [[ -f "${CHAIN_ORIG}" ]] || { printf '没有可回滚的变更前配置。\n'; return 0; }
    chain_cancel_timer
    confirm "Impact: 会把 xray 配置恢复成本次变更前的版本并重启。" || return 1
    if chain_restore_orig; then
        rm -f -- "${CHAIN_STATE}" "${CHAIN_ORIG}" 2>/dev/null || true
        log_info "已恢复到变更前配置，家宽代理关闭。"
    else
        log_error "回滚失败，请用菜单 5 回滚快照。"
        return 1
    fi
}

chain_menu() {
    local c
    while true; do
        local badge
        if chain_active; then badge="$(ui_ok '[已启用]')"; else badge="$(ui_off '[未启用 · VPS 直出]')"; fi
        printf '\n  %s家宽链式代理%s  当前：%s\n' "${C_CYAN_B}" "${C_RESET}" "${badge}"
        printf '  %s────────────────────────────%s\n' "${C_GRAY}" "${C_RESET}"
        printf '   %s1%s 配置并开启家宽（HTTP / HTTPS / SOCKS5）\n' "${C_YELLOW}" "${C_RESET}"
        printf '   %s2%s 一键关闭家宽（切回 VPS 直出）\n' "${C_YELLOW}" "${C_RESET}"
        printf '   %s3%s 查看当前状态与实测出口 IP\n' "${C_YELLOW}" "${C_RESET}"
        printf '   %s4%s 一键回滚到变更前\n' "${C_YELLOW}" "${C_RESET}"
        printf '   %s5%s 确认保留（取消回滚定时器）\n' "${C_YELLOW}" "${C_RESET}"
        printf '   %s0%s 返回主菜单\n' "${C_YELLOW}" "${C_RESET}"
        printf '  请选择 [0-5]: '
        read -r c || return 0
        case "${c}" in
            1) chain_cmd_enable ;;
            2) chain_cmd_disable ;;
            3) chain_cmd_status ;;
            4) chain_cmd_rollback ;;
            5) chain_cmd_confirm ;;
            0) return 0 ;;
            *) printf '无效选择：%s\n' "${c}" ;;
        esac
        printf '按回车继续 ... '
        read -r _ || true
    done
}

chain_cmd() {
    case "${1:-}" in
        on|enable) shift; chain_cmd_enable "$@" ;;
        confirm) chain_cmd_confirm ;;
        emergency-rollback) chain_emergency_rollback ;;
        off|disable) chain_cmd_disable ;;
        status) chain_cmd_status ;;
        rollback) chain_cmd_rollback ;;
        *)
            printf 'Usage: DSH chain on|off|status|rollback\n' >&2
            return 1
            ;;
    esac
}
