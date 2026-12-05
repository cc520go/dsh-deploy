#!/usr/bin/env bash
#
# lib/hy2.sh — Hysteria2 add-on protocol for DSH (v5 design).
#
# This module adds Hysteria2 as an OPTIONAL second protocol next to the
# existing VLESS + Reality node. It never touches the main line:
#   - no write to ${XRAY_CONF}, ${XRAY_BIN}, xray.service, logrotate, sysctl
#   - HY2 owns its own binary, config, cert, unit, snapshot set and marker
#
# Server core: official Hysteria2 binary (pinned in versions-hy2.conf),
# never the Xray core — Xray has no Hysteria2 inbound.
# Client: V2rayNG only, hysteria2:// link with a hex pinSHA256.
#
# Paths are overridable so the test harness can redirect every filesystem
# effect into a temp dir.

_HY2LIB_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1091
[[ -n "${_HY2LIB_DIR}" ]] && source "${_HY2LIB_DIR}/common.sh"

# -------------------------------------------------------------- paths ----
HY2_BIN="${HY2_BIN:-/usr/local/bin/hysteria}"
HY2_CONF_DIR="${HY2_CONF_DIR:-/etc/hysteria}"
HY2_CONF="${HY2_CONF:-${HY2_CONF_DIR}/config.yaml}"
HY2_CERT="${HY2_CERT:-${HY2_CONF_DIR}/cert.pem}"
HY2_KEY="${HY2_KEY:-${HY2_CONF_DIR}/key.pem}"
HY2_CLIENT_DIR="${HY2_CLIENT_DIR:-/root/.hy2-client}"
HY2_CLIENT_LINK="${HY2_CLIENT_LINK:-${HY2_CLIENT_DIR}/v2rayng.txt}"
HY2_MARKER="${HY2_MARKER:-${HY2_CONF_DIR}/.managed-by-hy2addon}"
HY2_UNIT_DIR="${HY2_UNIT_DIR:-${XRAY_UNIT_DIR:-/etc/systemd/system}}"
HY2_SERVICE="${HY2_SERVICE:-hysteria-server}"
HY2_UNIT="${HY2_UNIT:-${HY2_UNIT_DIR}/${HY2_SERVICE}.service}"
# hy2_conf_port: the port actually written in config.yaml. The menu, link and
# status read this instead of assuming HY2_PORT, so a site that had to move off
# UDP 443 does not need HY2_PORT exported in every shell.
# hy2_gen_secret: 与主密码同标准的 40 字符随机串。
hy2_gen_secret() {
    openssl rand -base64 32 | tr -d '/+=\n' | cut -c1-40
}

hy2_conf_port() {
    [[ -f "${HY2_CONF}" ]] || return 1
    local p
    p="$(sed -n 's/^listen:[[:space:]]*.*:\([0-9][0-9]*\)[[:space:]]*$/\1/p' "${HY2_CONF}" 2>/dev/null | head -1)"
    [[ -n "${p}" ]] || return 1
    printf '%s' "${p}"
}

HY2_USER="${HY2_USER:-hysteria}"
HY2_SNAPSHOT_PARENT="${HY2_SNAPSHOT_PARENT:-${SNAPSHOT_PARENT:-/root}}"
HY2_SNAPSHOT_PREFIX="hy2-backup-"
HY2_SNAPSHOT_KEEP="${HY2_SNAPSHOT_KEEP:-5}"
# UDP buffer tuning lives in its own sysctl.d file; overridable so tests
# never touch the real /etc/sysctl.d.
HY2_UDP_SYSCTL_FILE="${HY2_UDP_SYSCTL_FILE:-/etc/sysctl.d/99-dsh-udp.conf}"
HY2_VERSIONS_FILE="${HY2_VERSIONS_FILE:-$(dirname "${_HY2LIB_DIR}")/versions-hy2.conf}"

# Fixed design values (v5 §1/§4). Not menu options on purpose.
HY2_PORT="${HY2_PORT:-443}"
# Optional obfuscation. Empty/off keeps the shipped profile A (plain QUIC on
# UDP 443). Some carriers drop bare QUIC by fingerprint and/or block UDP 443
# outright; "salamander" makes the payload look random and lets HY2 run on a
# high port. Default stays off so existing installs are untouched.
HY2_OBFS="${HY2_OBFS:-off}"
HY2_OBFS_PASSWORD="${HY2_OBFS_PASSWORD:-}"
# SNI is persisted so a menu change survives reinstall/upgrade.
HY2_SNI_FILE="${HY2_SNI_FILE:-${DSH_STATE_DIR}/hy2.sni}"
if [[ -z "${HY2_SNI:-}" && -f "${HY2_SNI_FILE}" ]]; then
    HY2_SNI="$(tr -d '[:space:]' < "${HY2_SNI_FILE}" 2>/dev/null || true)"
fi
HY2_SNI="${HY2_SNI:-www.apple.com}"
# Server-side bandwidth (Hysteria semantics: server up = client download).
# Declared 250 down / 50 up for the client; only used by Brutal, BBR ignores it.
HY2_BW_UP="${HY2_BW_UP:-250}"
HY2_BW_DOWN="${HY2_BW_DOWN:-50}"
HY2_CERT_DAYS="${HY2_CERT_DAYS:-36500}"
# Default masquerade target for new installs. Existing configs keep their
# current URL unless edited by hand; the menu no longer exposes it.
# Kept equal to the common Reality camouflage site so both protocols look
# like the same destination.
HY2_MASQUERADE_URL="${HY2_MASQUERADE_URL:-https://www.apple.com}"

# ------------------------------------------------------------- pins ----
hy2_pin_value() {
    local key="$1" f="${HY2_VERSIONS_FILE}"
    [[ -f "${f}" ]] || return 1
    awk -F= -v k="${key}" '$1==k {sub(/^[^=]*=/,"",$0); print $0; exit}' "${f}"
}

hy2_default_version() {
    local v
    v="$(hy2_pin_value HYSTERIA_VERSION 2>/dev/null || true)"
    v="${v#app/}"
    v="${v#v}"
    printf '%s' "${v:-2.13.0}"
}

# hy2_sha_for_arch <amd64|amd64-avx|arm64>: prints the pinned SHA256.
hy2_sha_for_arch() {
    hy2_pin_value "SHA256_linux_$1" 2>/dev/null || true
}

# ------------------------------------------------------------ state ----
hy2_installed() {
    [[ -x "${HY2_BIN}" && -f "${HY2_CONF}" && -f "${HY2_UNIT}" ]]
}

hy2_marker_present() { [[ -f "${HY2_MARKER}" ]]; }

hy2_version_installed() {
    local out ver
    [[ -x "${HY2_BIN}" ]] || { printf 'unknown'; return 0; }
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf '%s' "${XRAY_TEST_HY2_VERSION:-$(hy2_default_version)}"
        return 0
    fi
    out="$("${HY2_BIN}" version 2>/dev/null | head -30)"
    ver="$(printf '%s' "${out}" | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
    ver="${ver#v}"
    printf '%s' "${ver:-unknown}"
}

hy2_service_state() {
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf '%s' "${XRAY_TEST_HY2_SERVICE_STATE:-inactive}"
        return 0
    fi
    systemctl is-active "${HY2_SERVICE}" 2>/dev/null || printf 'inactive'
}

hy2_service_enabled() {
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf '%s' "${XRAY_TEST_HY2_SERVICE_ENABLED:-disabled}"
        return 0
    fi
    systemctl is-enabled "${HY2_SERVICE}" 2>/dev/null || printf 'disabled'
}

# --------------------------------------------------------- preflight ----
# hy2_preflight: hard checks before any write. Never modifies anything.
hy2_preflight() {
    require_root || return 1
    if [[ "${XRAY_TEST_MODE:-0}" != "1" ]]; then
        command -v systemctl >/dev/null 2>&1 || { die "systemd not found: HY2 add-on requires systemd."; return 1; }
        command -v openssl >/dev/null 2>&1 || { die "openssl not found: HY2 add-on needs it for the self-signed cert."; return 1; }
    fi

    if [[ -d "${HY2_CONF_DIR}" ]] && ! hy2_marker_present; then
        die "${HY2_CONF_DIR} 已存在，但没有本项目标记文件 ${HY2_MARKER}。这看起来是别人手动装的 Hysteria2，拒绝覆盖。请先人工确认后清理或改名该目录。"
        return 1
    fi

    # UDP port check: an upgrade runs while HY2 already owns the port, so a
    # listener is only a blocker when it is NOT hysteria. Test mode exercises
    # the same decision through XRAY_TEST_HY2_PORT_OWNER (self|other|none).
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        case "${XRAY_TEST_HY2_PORT_OWNER:-none}" in
            self) : ;;
            other) die "UDP ${HY2_PORT} 已被占用（不是 HY2 自己的服务时就别继续）。先查: ss -ulpn | grep :${HY2_PORT}"; return 1 ;;
        esac
    elif ss -ulpn 2>/dev/null | grep -qE "[:.]${HY2_PORT}[[:space:]]"; then
        # Do not parse a fixed column: ss versions differ in whether the
        # Netid column is repeated per line (awk $5 pointed at the peer
        # address on Debian 12, so an occupied port was never detected).
        if ! hy2_listening; then
            die "UDP ${HY2_PORT} 已被其他进程占用（不是 HY2 自己的服务时就别继续）。先查: ss -ulpn | grep :${HY2_PORT}"; return 1
        fi
        log_info "UDP ${HY2_PORT} 由 HY2 自己监听（升级路径继续）。"
    fi
    if [[ "${XRAY_TEST_MODE:-0}" != "1" ]]; then
        if id -u "${HY2_USER}" >/dev/null 2>&1 && ! hy2_marker_present; then
            die "系统里已有用户 ${HY2_USER}，但本项目没有标记文件。为免踩到别人的安装，拒绝继续。"; return 1
        fi
    fi
    return 0
}

# ------------------------------------------------------------ arch ----
# hy2_detect_arch: prints amd64 | amd64-avx | arm64 (v1 supports these only).
hy2_detect_arch() {
    local m
    m="$(uname -m)"
    case "${m}" in
        x86_64|amd64)
            if grep -qE '(^| )avx( |$)' /proc/cpuinfo 2>/dev/null; then
                printf 'amd64-avx'
            else
                printf 'amd64'
            fi
            ;;
        aarch64|arm64) printf 'arm64' ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------- snapshot ----
# HY2 snapshots live in their own namespace and never mix with xray ones.
hy2_snapshot_create() {
    local stamp ver dir suffix=1 sha_bin sha_conf sha_cert sha_key sha_unit bin_sha_now
    stamp="$(date +%Y%m%d-%H%M%S)"
    ver="$(hy2_version_installed)"
    dir="${HY2_SNAPSHOT_PARENT}/${HY2_SNAPSHOT_PREFIX}${stamp}-${ver}"
    while [[ -e "${dir}" ]]; do
        suffix=$((suffix + 1))
        dir="${HY2_SNAPSHOT_PARENT}/${HY2_SNAPSHOT_PREFIX}${stamp}-${ver}-${suffix}"
    done
    mkdir -p "${dir}" || { die "cannot create HY2 snapshot dir: ${dir}"; return 1; }
    if [[ -f "${HY2_BIN}" ]]; then
        bin_sha_now="$(sha256sum "${HY2_BIN}" | cut -d' ' -f1)"
        # Reuse an older snapshot's binary (same hash), not the live path.
        if ! snapshot_link_previous "${bin_sha_now}" "${dir}" "${HY2_SNAPSHOT_PARENT}" \
                "${HY2_SNAPSHOT_PREFIX}*" 'hysteria.bin'; then
            cp -a "${HY2_BIN}" "${dir}/hysteria.bin" \
                || { log_error "HY2 快照：复制二进制失败，拒绝生成不可恢复的快照"; return 1; }
        fi
    fi
    # Binary + config are what a restore is verified against; if either
    # cannot be captured the snapshot is not a rollback target, so fail
    # instead of handing back a partially usable one.
    if [[ -f "${HY2_CONF}" ]]; then
        cp -a "${HY2_CONF}" "${dir}/config.yaml" \
            || { log_error "HY2 快照：复制配置失败，拒绝生成不可恢复的快照"; return 1; }
    fi
    # cert/key/unit are now digest-verified on restore, so a failed capture
    # must fail the snapshot instead of silently recording "none".
    if [[ -f "${HY2_CERT}" ]]; then
        cp -a "${HY2_CERT}" "${dir}/cert.pem" || { log_error "HY2 快照：复制证书失败"; return 1; }
    fi
    if [[ -f "${HY2_KEY}" ]]; then
        cp -a "${HY2_KEY}" "${dir}/key.pem" || { log_error "HY2 快照：复制私钥失败"; return 1; }
    fi
    if [[ -f "${HY2_UNIT}" ]]; then
        cp -a "${HY2_UNIT}" "${dir}/${HY2_SERVICE}.service" || { log_error "HY2 快照：复制 unit 失败"; return 1; }
    fi
    [[ -f "${HY2_MARKER}" ]] && cp -a "${HY2_MARKER}" "${dir}/marker"     2>/dev/null || true
    sha_bin="none"; sha_conf="none"; sha_cert="none"; sha_key="none"; sha_unit="none"
    [[ -f "${dir}/hysteria.bin" ]] && sha_bin="$(sha256sum "${dir}/hysteria.bin" | cut -d' ' -f1)"
    [[ -f "${dir}/config.yaml" ]] && sha_conf="$(sha256sum "${dir}/config.yaml" | cut -d' ' -f1)"
    [[ -f "${dir}/cert.pem" ]] && sha_cert="$(sha256sum "${dir}/cert.pem" | cut -d' ' -f1)"
    [[ -f "${dir}/key.pem" ]] && sha_key="$(sha256sum "${dir}/key.pem" | cut -d' ' -f1)"
    [[ -f "${dir}/${HY2_SERVICE}.service" ]] && sha_unit="$(sha256sum "${dir}/${HY2_SERVICE}.service" | cut -d' ' -f1)"
    {
        printf 'version=%s\n' "${ver}"
        printf 'created=%s\n' "${stamp}"
        printf 'binary_sha256=%s\n' "${sha_bin}"
        printf 'config_sha256=%s\n' "${sha_conf}"
        printf 'cert_sha256=%s\n' "${sha_cert}"
        printf 'key_sha256=%s\n' "${sha_key}"
        printf 'unit_sha256=%s\n' "${sha_unit}"
    } > "${dir}/meta.txt"
    chmod 700 "${dir}" 2>/dev/null || true
    chmod 600 "${dir}"/* 2>/dev/null || true
    log_info "HY2 快照已创建: ${dir} (version ${ver})"
    hy2_snapshot_prune || true
    printf '%s' "${dir}"
    return 0
}

# hy2_snapshot_list: newest first (stdout, one per line, no trailing slash).
hy2_snapshot_list() {
    local -a dirs
    local d t
    mapfile -t dirs < <(ls -d "${HY2_SNAPSHOT_PARENT}/${HY2_SNAPSHOT_PREFIX}"*/ 2>/dev/null || true)
    [[ "${#dirs[@]}" -eq 0 ]] && return 0
    for d in "${dirs[@]}"; do
        d="${d%/}"
        t="$(stat -c %Y "${d}" 2>/dev/null || echo 0)"
        printf '%s %s\n' "${t}" "${d}"
    done | sort -k1,1nr -k2,2r | awk '{print $2}'
}

# hy2_snapshot_mark_good <dir>: mark a snapshot as the verified known-good
# one. Only one HY2 snapshot carries the marker at a time (the marker moves
# with each verified state), and pruning never deletes a marked snapshot.
hy2_snapshot_mark_good() {
    local dir="$1" other
    [[ -d "${dir}" ]] || return 1
    while IFS= read -r other; do
        [[ -z "${other}" || "${other}" == "${dir}" ]] && continue
        rm -f "${other}/known-good" 2>/dev/null || true
    done < <(hy2_snapshot_list)
    printf '%s\n' "$(date +%Y%m%d-%H%M%S)" > "${dir}/known-good" 2>/dev/null || return 1
    chmod 600 "${dir}/known-good" 2>/dev/null || true
    log_info "HY2 known-good 快照已标记: ${dir}"
    return 0
}

hy2_snapshot_prune() {
    local -a all
    local i count=0
    mapfile -t all < <(hy2_snapshot_list)
    for ((i = 0; i < ${#all[@]}; i++)); do
        # A marked known-good snapshot never consumes a keep slot and is
        # never pruned, so the last verified-good state cannot be rotated
        # away by later snapshots.
        if [[ -f "${all[$i]}/known-good" ]]; then
            continue
        fi
        count=$((count + 1))
        if [[ "${count}" -le "${HY2_SNAPSHOT_KEEP}" ]]; then
            continue
        fi
        rm -rf -- "${all[$i]}" 2>/dev/null || true
    done
    return 0
}

hy2_snapshot_latest() { hy2_snapshot_list | head -1; }

# hy2_snapshot_meta_value <dir> <key>: prints one meta.txt value or nothing.
hy2_snapshot_meta_value() {
    local dir="$1" key="$2"
    awk -F= -v k="${key}" '$1==k{print $2; exit}' "${dir}/meta.txt" 2>/dev/null | tr -d '\r'
}

# hy2_listening: 0 when HY2's UDP port is bound BY HYSTERIA. `systemctl
# is-active` alone is not enough: a process can report active a moment before
# it binds, and a restore must not be called verified while nothing listens.
# Test mode uses XRAY_TEST_HY2_LISTENING (default 1 = listening).
hy2_listening() {
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        [[ "${XRAY_TEST_HY2_LISTENING:-1}" == "1" ]]
        return
    fi
    # "someone holds UDP 443" is not enough: a dead HY2 with another process on
    # the port would otherwise be reported as "restored and verified". Require
    # the listening socket to belong to the hysteria process.
    local port
    port="$(hy2_conf_port || true)"
    port="${port:-${HY2_PORT}}"
    ss -ulpn 2>/dev/null | grep -E "[:.]${port}[[:space:]]" \
        | grep -q "\"${HY2_PROC_NAME:-hysteria}\""
}

# _hy2_verify_snapshot_file <dir> <file> <meta-key>: verify one optional
# snapshot payload file against its recorded digest. A recorded hash with a
# missing or mismatching file fails closed; a file without a recorded hash is
# a pre-1.4.7 snapshot and is accepted with a warning.
_hy2_verify_snapshot_file() {
    local dir="$1" file="$2" key="$3" meta_val actual
    meta_val="$(hy2_snapshot_meta_value "${dir}" "${key}")"
    if [[ -n "${meta_val}" && "${meta_val}" != "none" ]]; then
        if [[ ! -f "${dir}/${file}" ]]; then
            log_error "HY2 快照 meta.txt 记录了 ${file} 但文件缺失，拒绝恢复: ${dir}"
            return 1
        fi
        actual="$(sha256sum "${dir}/${file}" | cut -d' ' -f1)"
        if [[ "${actual}" != "${meta_val}" ]]; then
            log_error "HY2 快照 ${file} SHA256 不符，拒绝恢复: ${dir}"
            return 1
        fi
        return 0
    fi
    if [[ "${meta_val}" == "none" ]]; then
        # The snapshot recorded "not captured": a file appearing now is not
        # part of that snapshot and must not be restored silently.
        if [[ -f "${dir}/${file}" ]]; then
            log_error "HY2 快照 meta.txt 标记 ${file} 未捕获但文件存在，拒绝恢复: ${dir}"
            return 1
        fi
        return 0
    fi
    if [[ -f "${dir}/${file}" ]]; then
        log_warn "HY2 快照 ${dir} 的 ${file} 没有记录哈希（旧快照），将不校验地恢复。"
    fi
    return 0
}

# hy2_snapshot_verify_meta <dir>: verify a HY2 snapshot payload against its
# meta.txt BEFORE any live file is touched. A snapshot whose binary/config
# hash does not match meta.txt is not a trustworthy rollback target: it could
# silently install a truncated or tampered binary/config. Missing meta.txt,
# missing hash fields, a recorded file that is absent, or a hash mismatch all
# fail closed (return 1).
hy2_snapshot_verify_meta() {
    local dir="$1" b_meta c_meta actual
    if [[ ! -f "${dir}/meta.txt" ]]; then
        log_error "HY2 快照缺少 meta.txt，拒绝恢复: ${dir}"
        return 1
    fi
    b_meta="$(hy2_snapshot_meta_value "${dir}" binary_sha256)"
    c_meta="$(hy2_snapshot_meta_value "${dir}" config_sha256)"
    if [[ -z "${b_meta}" || -z "${c_meta}" ]]; then
        log_error "HY2 快照 meta.txt 缺 binary_sha256/config_sha256，拒绝恢复: ${dir}"
        return 1
    fi
    if [[ -f "${dir}/hysteria.bin" ]]; then
        if [[ "${b_meta}" == "none" ]]; then
            log_error "HY2 快照有二进制但 meta.txt 没记录哈希，拒绝恢复: ${dir}"
            return 1
        fi
        actual="$(sha256sum "${dir}/hysteria.bin" | cut -d' ' -f1)"
        if [[ "${actual}" != "${b_meta}" ]]; then
            log_error "HY2 快照二进制 SHA256 不符，拒绝恢复: ${dir}"
            return 1
        fi
    elif [[ "${b_meta}" != "none" ]]; then
        log_error "HY2 快照 meta.txt 记录了二进制但 hysteria.bin 缺失，拒绝恢复: ${dir}"
        return 1
    fi
    _hy2_verify_snapshot_file "${dir}" "cert.pem" "cert_sha256" || return 1
    _hy2_verify_snapshot_file "${dir}" "key.pem" "key_sha256" || return 1
    _hy2_verify_snapshot_file "${dir}" "${HY2_SERVICE}.service" "unit_sha256" || return 1
    if [[ -f "${dir}/config.yaml" ]]; then
        if [[ "${c_meta}" == "none" ]]; then
            log_error "HY2 快照有配置但 meta.txt 没记录哈希，拒绝恢复: ${dir}"
            return 1
        fi
        actual="$(sha256sum "${dir}/config.yaml" | cut -d' ' -f1)"
        if [[ "${actual}" != "${c_meta}" ]]; then
            log_error "HY2 快照配置 SHA256 不符，拒绝恢复: ${dir}"
            return 1
        fi
    elif [[ "${c_meta}" != "none" ]]; then
        log_error "HY2 快照 meta.txt 记录了配置但 config.yaml 缺失，拒绝恢复: ${dir}"
        return 1
    fi
    return 0
}

# hy2_snapshot_restore <dir>: verify then restore binary/config/cert/unit from
# a snapshot, and verify the service actually came back. Returns 0 only when
# every install step succeeded and the service reports active; a rejected
# snapshot or a service that does not start returns 1, so callers report the
# real outcome instead of claiming a rollback worked.
hy2_snapshot_restore() {
    local dir="$1" state
    if [[ ! -d "${dir}" ]]; then
        log_error "HY2 快照不存在: ${dir}"
        return 1
    fi
    hy2_snapshot_verify_meta "${dir}" || return 1
    run_systemctl stop "${HY2_SERVICE}" >/dev/null 2>&1 || true
    if [[ -f "${dir}/hysteria.bin" ]]; then
        install -m 755 -o root -g root "${dir}/hysteria.bin" "${HY2_BIN}" \
            || { log_error "HY2 恢复二进制失败: ${HY2_BIN}"; return 1; }
    fi
    if [[ -f "${dir}/config.yaml" ]]; then
        install -m 600 -o "${HY2_USER}" -g "${HY2_USER}" "${dir}/config.yaml" "${HY2_CONF}" \
            || { log_error "HY2 恢复配置失败: ${HY2_CONF}"; return 1; }
    fi
    if [[ -f "${dir}/cert.pem" ]]; then
        install -m 600 -o "${HY2_USER}" -g "${HY2_USER}" "${dir}/cert.pem" "${HY2_CERT}" \
            || { log_error "HY2 恢复证书失败: ${HY2_CERT}"; return 1; }
    fi
    if [[ -f "${dir}/key.pem" ]]; then
        install -m 600 -o "${HY2_USER}" -g "${HY2_USER}" "${dir}/key.pem" "${HY2_KEY}" \
            || { log_error "HY2 恢复私钥失败: ${HY2_KEY}"; return 1; }
    fi
    if [[ -f "${dir}/${HY2_SERVICE}.service" ]]; then
        install -m 644 "${dir}/${HY2_SERVICE}.service" "${HY2_UNIT}" \
            || { log_error "HY2 恢复 systemd 单元失败: ${HY2_UNIT}"; return 1; }
    fi
    run_systemctl daemon-reload >/dev/null 2>&1 || true
    run_systemctl start "${HY2_SERVICE}" >/dev/null 2>&1 || true
    state="$(hy2_service_state)"
    if [[ "${state}" != "active" ]]; then
        log_error "HY2 恢复后服务未启动（状态 ${state}），回滚未完成: ${dir}"
        return 1
    fi
    # Wait briefly for the QUIC listener: `active` can precede the bind.
    local i
    for i in 1 2 3 4 5 6 7 8 9 10; do
        hy2_listening && break
        sleep 0.5
    done
    if ! hy2_listening; then
        log_error "HY2 恢复后服务 active 但 UDP ${HY2_PORT} 未监听，回滚未完成: ${dir}"
        return 1
    fi
    log_info "已从快照恢复并验证服务 active 且 UDP ${HY2_PORT} 在监听: ${dir}"
    hy2_snapshot_mark_good "${dir}" >/dev/null 2>&1 || true
    return 0
}

# hy2_rollback_after_failure <snap> <reason>: restore the snapshot after a
# failed change and report the real result. Never claims the rollback worked
# when the snapshot is missing, rejected, or the service did not come back.
hy2_rollback_after_failure() {
    local snap="$1" reason="$2"
    if [[ -z "${snap}" || ! -d "${snap}" ]]; then
        log_error "HY2 操作失败（${reason}），且没有可用快照，无法自动回滚；请人工检查 ${HY2_CONF_DIR} 与 journalctl -u ${HY2_SERVICE}"
        return 1
    fi
    log_warn "HY2 操作失败（${reason}），回滚到 ${snap}"
    if hy2_snapshot_restore "${snap}"; then
        log_info "HY2 已回滚并验证: ${snap}"
        return 0
    fi
    log_error "HY2 ROLLBACK FAILED: 回滚未能恢复并验证服务，HY2 节点可能仍是坏的（快照: ${snap}）；请查看 journalctl -u ${HY2_SERVICE} -n 50"
    return 1
}

# -------------------------------------------------------- install bits ----
hy2_ensure_user() {
    if ! id -u "${HY2_USER}" >/dev/null 2>&1; then
        [[ "${XRAY_TEST_MODE:-0}" == "1" ]] && return 0
        useradd --system --no-create-home --shell /usr/sbin/nologin "${HY2_USER}" \
            || { die "创建用户 ${HY2_USER} 失败"; return 1; }
        log_info "已创建系统用户 ${HY2_USER}"
    fi
    return 0
}

# hy2_download_binary <version> <arch>: download + SHA256 verify, install to HY2_BIN.
hy2_download_binary() {
    local ver="$1" arch="$2" url tmp want got
    validate_mirror_base "${DSH_MIRROR_BASE:-}" || return 1
    if [[ -n "${DSH_MIRROR_BASE:-}" ]]; then
        url="${DSH_MIRROR_BASE%/}/hysteria/v${ver#v}/hysteria-linux-${arch}"
    else
        url="https://github.com/HyNetworks/hysteria/releases/download/app/v${ver#v}/hysteria-linux-${arch}"
    fi
    want="$(hy2_sha_for_arch "${arch}")"
    if [[ -z "${want}" ]]; then
        die "versions-hy2.conf 里没有 SHA256_linux_${arch}，拒绝安装未知架构/未钉死版本。"
        return 1
    fi
    tmp="$(mktemp /tmp/hysteria.XXXXXX)" || return 1
    # shellcheck disable=SC2064
    trap "rm -f -- '${tmp}'" RETURN
    log_info "下载 hysteria ${ver} (${arch}) ..."
    if ! curl -fsSL --retry 3 --connect-timeout 20 -o "${tmp}" "${url}"; then
        die "下载失败: ${url}"; return 1
    fi
    got="$(sha256sum "${tmp}" | cut -d' ' -f1)"
    if [[ "${got}" != "${want}" ]]; then
        die "SHA256 校验失败，拒绝安装。期望 ${want}，实际 ${got}"
        return 1
    fi
    log_info "SHA256 校验通过: ${got}"
    install -m 755 -o root -g root "${tmp}" "${HY2_BIN}" || { die "安装二进制失败"; return 1; }
    return 0
}

# hy2_gen_cert: self-signed EC P-256 leaf, SAN = SNI + public IPv4.
hy2_gen_cert() {
    local ip days tmpkey tmpcrt
    ip="$(hy2_public_ip 2>/dev/null || true)"
    days="${HY2_CERT_DAYS}"
    tmpkey="$(mktemp)"; tmpcrt="$(mktemp)"
    # shellcheck disable=SC2064
    trap "rm -f -- '${tmpkey}' '${tmpcrt}'" RETURN
    openssl ecparam -name prime256v1 -genkey -noout -out "${tmpkey}" 2>/dev/null \
        || { die "生成 EC 私钥失败"; return 1; }
    local san="DNS:${HY2_SNI}"
    [[ -n "${ip}" ]] && san="IP:${ip},DNS:${HY2_SNI}"
    openssl req -new -x509 -key "${tmpkey}" -out "${tmpcrt}" -days "${days}" \
        -subj "/CN=${HY2_SNI}" -addext "subjectAltName=${san}" 2>/dev/null \
        || { die "生成自签证书失败"; return 1; }
    install -m 600 -o "${HY2_USER}" -g "${HY2_USER}" "${tmpkey}" "${HY2_KEY}" || return 1
    install -m 600 -o "${HY2_USER}" -g "${HY2_USER}" "${tmpcrt}" "${HY2_CERT}" || return 1
    log_info "已生成自签叶证书 (EC P-256, ${days} 天, SAN=${san})"
    return 0
}

# hy2_public_ip: multi-source check, >=2 identical wins, else first + warn.
hy2_public_ip() {
    local -a urls=( "https://api.ipify.org" "https://ifconfig.me/ip" "https://ipv4.icanhazip.com" )
    local -a got=()
    local u ip
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf '%s' "${XRAY_TEST_HY2_PUBLIC_IP:-203.0.113.10}"
        return 0
    fi
    for u in "${urls[@]}"; do
        ip="$(curl -fsS --connect-timeout 6 --max-time 10 "${u}" 2>/dev/null | tr -d '[:space:]' || true)"
        [[ "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] && got+=("${ip}")
    done
    if [[ "${#got[@]}" -eq 0 ]]; then
        return 1
    fi
    ip="$(printf '%s\n' "${got[@]}" | sort | uniq -c | sort -rn | head -1 | awk '{print $2}')"
    local same
    same="$(printf '%s\n' "${got[@]}" | grep -c "^${ip}$")"
    if [[ "${same}" -lt 2 ]]; then
        log_warn "公网 IP 未获多源一致确认（${ip}），链接 host 标记为未验证。"
    fi
    printf '%s' "${ip}"
}

# hy2_cert_pin: hex SHA256 of the DER certificate (what V2rayNG pins).
hy2_cert_pin() {
    local f="${HY2_CERT}"
    [[ -f "${f}" ]] || return 1
    openssl x509 -in "${f}" -outform der 2>/dev/null | sha256sum | cut -d' ' -f1
}

hy2_read_password() {
    local f="${HY2_CONF_DIR}/.password"
    [[ -f "${f}" ]] || return 1
    tr -d '[:space:]' < "${f}"
}

hy2_write_password() {
    local pw="$1" f="${HY2_CONF_DIR}/.password"
    printf '%s' "${pw}" > "${f}" || return 1
    chmod 600 "${f}" 2>/dev/null || true
    return 0
}

# hy2_masquerade_url: current masquerade URL from config (stdout), empty
# when the config file or the key is absent.
hy2_masquerade_url() {
    local f="${HY2_CONF}" line
    [[ -f "${f}" ]] || return 1
    line="$(awk '
        /^masquerade:/{m=1; next}
        m && /^[[:space:]]*url:[[:space:]]*/ {
            sub(/^[[:space:]]*url:[[:space:]]*/, "");
            sub(/[[:space:]]*#.*$/, "");
            print; exit
        }
    ' "${f}" 2>/dev/null)"
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    [[ -n "${line}" ]] || return 1
    printf '%s' "${line}"
}

# hy2_validate_masquerade_url <url>: HTTPS-only, public host, no credentials,
# and YAML-safe (no quotes, whitespace or #). Domain-only; private IPs and
# localhost are rejected to avoid obvious SSRF/open-proxy abuse.
hy2_validate_masquerade_url() {
    local url="$1" rest host
    [[ -n "${url}" ]] || { die "伪装地址不能为空。"; return 1; }
    case "${url}" in
        https://*) ;;
        *) die "伪装地址必须是 https:// 开头（got: ${url}）。"; return 1 ;;
    esac
    case "${url}" in
        *'"'*|*"'"*|*'#'*|*[[:space:]]*)
            die "伪装地址不能包含引号、# 或空白。"; return 1 ;;
    esac
    rest="${url#https://}"
    [[ "${rest}" == *"@"* ]] && { die "伪装地址不能包含用户名/密码。"; return 1; }
    host="${rest%%/*}"
    host="${host%%:*}"
    [[ -n "${host}" ]] || { die "伪装地址缺少主机名。"; return 1; }
    case "${host}" in
        localhost|0.0.0.0|127.*|10.*|192.168.*|169.254.*)
            die "伪装地址不能指向本机或私网（${host}）。"; return 1 ;;
        172.1[6-9].*|172.2[0-9].*|172.3[01].*)
            die "伪装地址不能指向私网（${host}）。"; return 1 ;;
        *[!A-Za-z0-9.-]*)
            die "伪装地址主机名不合法（${host}）。"; return 1 ;;
    esac
    case "${host}" in
        *.*) ;;
        *) die "伪装地址需要是域名，不能是裸主机名（${host}）。"; return 1 ;;
    esac
    return 0
}

# hy2_write_config <password> <public-ip> [masquerade-url]
# The URL is preserved from the existing config when omitted, so reinstalls
# and repairs do not silently reset a custom masquerade target.
hy2_write_config() {
    local pw="$1" ip="$2" url="${3:-}" tmp obfs_pw=""
    case "${HY2_OBFS}" in
        off|"") ;;
        salamander)
            obfs_pw="${HY2_OBFS_PASSWORD:-$(hy2_gen_secret)}"
            ;;
        *) die "HY2_OBFS 只支持 off 或 salamander（当前: ${HY2_OBFS}）"; return 1 ;;
    esac
    if [[ -z "${url}" ]]; then
        url="$(hy2_masquerade_url 2>/dev/null || true)"
    fi
    [[ -n "${url}" ]] || url="${HY2_MASQUERADE_URL}"
    hy2_validate_masquerade_url "${url}" || return 1
    tmp="$(mktemp)"
    # shellcheck disable=SC2064
    trap "rm -f -- '${tmp}'" RETURN
    {
        printf 'listen: :%s\n\n' "${HY2_PORT}"
        printf 'tls:\n'
        printf '  cert: %s\n' "${HY2_CERT}"
        printf '  key: %s\n\n' "${HY2_KEY}"
        printf 'auth:\n'
        printf '  type: password\n'
        printf '  password: %s\n\n' "${pw}"
        if [[ -n "${obfs_pw}" ]]; then
            printf '# Obfuscation on: bare QUIC is fingerprinted on some carriers.\n'
            printf 'obfs:\n'
            printf '  type: salamander\n'
            printf '  salamander:\n'
            printf '    password: %s\n\n' "${obfs_pw}"
        fi
        printf '# Fixed by design (v5 §1.6): declared bandwidth turns on Brutal.\n'
        printf 'bandwidth:\n'
        printf '  up: %s mbps\n' "${HY2_BW_UP}"
        printf '  down: %s mbps\n\n' "${HY2_BW_DOWN}"
        printf '# Profile A: no obfuscation, masquerade on.\n'
        printf 'masquerade:\n'
        printf '  type: proxy\n'
        printf '  proxy:\n'
        printf '    url: %s\n' "${url}"
        printf '    rewriteHost: true\n'
    } > "${tmp}"
    install -m 600 -o "${HY2_USER}" -g "${HY2_USER}" "${tmp}" "${HY2_CONF}" || { die "写配置失败"; return 1; }
    [[ -n "${ip}" ]] || true
    return 0
}

# hy2_set_journal_cap: HY2 logs to journald with no file to rotate, so the
# journal must have a ceiling or it will eventually fill the disk (and take
# the main line down with it). Only writes a drop-in when no SystemMaxUse is
# already configured anywhere — never overrides an operator's own policy.
hy2_set_journal_cap() {
    local dropin="/etc/systemd/journald.conf.d/60-hy2addon.conf"
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        return 0
    fi
    if grep -rqsE '^[[:space:]]*SystemMaxUse=' /etc/systemd/journald.conf /etc/systemd/journald.conf.d/ 2>/dev/null; then
        log_info "journald 已有 SystemMaxUse，沿用（不覆盖）"
        return 0
    fi
    mkdir -p "$(dirname "${dropin}")" || return 0
    {
        printf '# Written by DSH HY2 add-on (%s)\n' "$(date +%F)"
        printf '# HY2 writes to the journal (no log file to rotate); without a\n'
        printf '# ceiling the journal can fill the disk and hurt the main line.\n'
        printf '[Journal]\nSystemMaxUse=200M\n'
    } > "${dropin}" || return 0
    run_systemctl restart systemd-journald >/dev/null 2>&1 || true
    log_info "已给 journald 设 200M 上限（${dropin}）"
    return 0
}

hy2_write_unit() {
    local tmp
    tmp="$(mktemp)"
    # shellcheck disable=SC2064
    trap "rm -f -- '${tmp}'" RETURN
    cat > "${tmp}" <<EOF
[Unit]
Description=Hysteria2 Server (managed by DSH HY2 add-on)
Documentation=https://v2.hysteria.network/
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${HY2_USER}
Group=${HY2_USER}
ExecStart=${HY2_BIN} server -c ${HY2_CONF}
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
PrivateDevices=true
ProtectSystem=full
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6
RestrictNamespaces=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
    install -m 644 "${tmp}" "${HY2_UNIT}" || { die "写 systemd 单元失败"; return 1; }
    return 0
}

# hy2_config_test: run the server in the foreground on a temp UDP port as
# the hysteria user; a clean start (still alive after a few seconds) passes.
# hy2_tune_udp: raise the kernel UDP socket buffers. HY2 is QUIC/UDP, and
# Debian's default (208 KB) is small for a 200 Mbps path — measured on the
# test node, the 4-stream median went 168 -> 185 Mbps after this. Written
# as its own sysctl.d file so it can be removed cleanly.
hy2_tune_udp() {
    local f="${HY2_UDP_SYSCTL_FILE}"
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        return 0
    fi
    if [[ -f "${f}" ]] && grep -q "DSH UDP tuning" "${f}" 2>/dev/null; then
        return 0
    fi
    {
        printf '# DSH UDP tuning (HY2/QUIC needs bigger socket buffers)\n'
        printf 'net.core.rmem_max = 16777216\n'
        printf 'net.core.wmem_max = 16777216\n'
    } > "${f}" || { log_warn "写入 ${f} 失败，跳过 UDP 缓冲调优"; return 0; }
    sysctl --system >/dev/null 2>&1 || true
    log_info "UDP 缓冲已调大（rmem_max/wmem_max=16MB，${f}）"
    return 0
}

hy2_untune_udp() {
    local f="${HY2_UDP_SYSCTL_FILE}"
    if [[ -f "${f}" ]] && grep -q "DSH UDP tuning" "${f}" 2>/dev/null; then
        rm -f -- "${f}"
        sysctl --system >/dev/null 2>&1 || true
        log_info "已移除 UDP 缓冲调优配置"
    fi
    return 0
}

# hy2_fix_perms: the hysteria user must be able to traverse the config dir
# and read its own files. Dir is root:hysteria 750 (not 700 — that would
# lock the service out of its own cert, a real failure seen on a live Debian box).
hy2_fix_perms() {
    [[ -d "${HY2_CONF_DIR}" ]] || return 0
    chown root:"${HY2_USER}" "${HY2_CONF_DIR}" 2>/dev/null || true
    chmod 750 "${HY2_CONF_DIR}" 2>/dev/null || true
    local f
    for f in "${HY2_CONF}" "${HY2_CERT}" "${HY2_KEY}" "${HY2_CONF_DIR}/.password"; do
        [[ -f "${f}" ]] || continue
        chown "${HY2_USER}:${HY2_USER}" "${f}" 2>/dev/null || true
        chmod 600 "${f}" 2>/dev/null || true
    done
    [[ -f "${HY2_MARKER}" ]] && chmod 600 "${HY2_MARKER}" 2>/dev/null || true
    return 0
}

hy2_config_test() {
    local work tmp logf out rc
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        log_info "config test passed (test mode): ${HY2_CONF}"
        return 0
    fi
    command -v timeout >/dev/null 2>&1 || { log_warn "timeout 不可用，跳过前台配置测试"; return 0; }
    # A dedicated work dir: hysteria infers the config type from the file
    # extension (.yaml), so a bare mktemp file would be rejected, and the
    # hysteria user must be able to read both the config and the dir.
    work="$(mktemp -d)" || return 1
    tmp="${work}/config.yaml"
    logf="${work}/server.log"
    # The temporary config contains the HY2 password, so the work dir and
    # config must not be world-readable. hysteria still needs to traverse
    # the dir and read the config: dir 750 root:hysteria, config 640
    # root:hysteria, log 600 root (root opens it before runuser drops).
    chown root:"${HY2_USER}" "${work}" 2>/dev/null || true
    chmod 750 "${work}"
    if ! sed "s/^listen: .*/listen: 127.0.0.1:39871/" "${HY2_CONF}" > "${tmp}"; then
        rm -rf -- "${work}"; die "配置测试：无法生成临时配置"; return 1
    fi
    chown root:"${HY2_USER}" "${tmp}" 2>/dev/null || true
    chmod 640 "${tmp}"
    : > "${logf}"; chmod 600 "${logf}"
    timeout 6 runuser -u "${HY2_USER}" -- "${HY2_BIN}" server -c "${tmp}" >"${logf}" 2>&1
    rc=$?
    out="$(cat "${logf}" 2>/dev/null || true)"
    rm -rf -- "${work}"
    if [[ "${rc}" -eq 124 ]] || printf '%s' "${out}" | grep -qiE 'server up|listening'; then
        log_info "配置测试通过（前台临时端口启动正常）"
        return 0
    fi
    log_error "配置测试失败（exit ${rc}）"
    printf '%s\n' "${out}" | tail -20 >&2
    return 1
}

hy2_selfcheck() {
    local state ok=1
    state="$(hy2_service_state)"
    if [[ "${state}" != "active" ]]; then
        log_warn "自检第一层：服务状态 ${state}（不是 active）"
        ok=1
    else
        log_info "自检第一层：服务 active"
        ok=0
    fi
    log_warn "自检第二层：外部可达性 —— 未验证（本机看不到云安全组，也看不到你客户端那条路）"
    return "${ok}"
}

# hy2_build_link <password> <host> <pin>: hysteria2:// for V2rayNG.
# Obfuscation, when present in the written config, is appended so the link and
# the running server never drift apart.
hy2_build_link() {
    local pw="$1" host="$2" pin="$3" name="DSH-HY2" extra="" otype="" opw=""
    if [[ -f "${HY2_CONF}" ]]; then
        otype="$(awk '/^obfs:/{f=1} f && /^  type:/{print $2; exit}' "${HY2_CONF}" 2>/dev/null || true)"
        opw="$(awk '/^obfs:/{f=1} f && /^    password:/{print $2; exit}' "${HY2_CONF}" 2>/dev/null || true)"
    fi
    if [[ "${otype}" == "salamander" && -n "${opw}" ]]; then
        extra="&obfs=salamander&obfs-password=$(url_encode "${opw}")"
    fi
    local port
    port="$(hy2_conf_port || true)"
    port="${port:-${HY2_PORT}}"
    printf 'hysteria2://%s@%s:%s/?sni=%s&pinSHA256=%s%s#%s' \
        "$(url_encode "${pw}")" "${host}" "${port}" \
        "$(url_encode "${HY2_SNI}")" "${pin}" "${extra}" "${name}"
}

# hy2_save_link <link>: client file per v5 §6.6 — dir 700, file 600.
hy2_save_link() {
    local link="$1"
    mkdir -p "${HY2_CLIENT_DIR}" || return 1
    chmod 700 "${HY2_CLIENT_DIR}" 2>/dev/null || true
    printf '%s\n' "${link}" > "${HY2_CLIENT_LINK}" || return 1
    chmod 600 "${HY2_CLIENT_LINK}" 2>/dev/null || true
    return 0
}

hy2_warn_firewall() {
    printf '\n[提醒] 需要放行 UDP %s（服务器本机防火墙 + 云厂商安全组都要）。\n' "${HY2_PORT}"
    printf '       本工具只提醒，不会替你改防火墙状态。\n'
}

# ----------------------------------------------------------- commands ----
hy2_cmd_install() {
    local target_ver arch ip pw pin snap
    hy2_preflight || return 1

    arch="$(hy2_detect_arch)" || { die "不支持的架构 $(uname -m)：v1 只支持 amd64 / amd64-avx / arm64。"; return 1; }

    if hy2_installed; then
        # Installed -> this menu entry means a manual upgrade.
        target_ver="${1:-}"
        if [[ -z "${target_ver}" ]]; then
            printf 'HY2 已安装（当前 %s）。这一项是自定义升级，不是重装。\n' "$(hy2_version_installed)"
            printf '目标版本 [%s]: ' "$(hy2_default_version)"
            read -r target_ver || return 0
            target_ver="${target_ver:-$(hy2_default_version)}"
        fi
        if ! confirm "将把 HY2 从 $(hy2_version_installed) 升级到 ${target_ver}：先快照，再按架构校验 SHA256，换完做前台配置测试，过了才重启；失败自动回滚。主线 Reality 不动。"; then
            log_info "已取消。"; return 0
        fi
        snap="$(hy2_snapshot_create)" || return 1
        hy2_download_binary "${target_ver}" "${arch}" || { hy2_rollback_after_failure "${snap}" "下载或 SHA256 校验失败" || true; return 1; }
        hy2_fix_perms
        if ! hy2_config_test; then
            hy2_rollback_after_failure "${snap}" "新二进制配置测试未过" || true
            return 1
        fi
        hy2_tune_udp || true
        run_systemctl enable "${HY2_SERVICE}" >/dev/null 2>&1 || true
        run_systemctl restart "${HY2_SERVICE}" || { hy2_rollback_after_failure "${snap}" "升级后服务重启失败" || true; return 1; }
        hy2_selfcheck || log_warn "升级后自检未全过，请人工确认。链接、密码、端口都没变。"
        pw="$(hy2_read_password)" || true
        if [[ -n "${pw}" ]]; then
            pin="$(hy2_cert_pin)" || true
            ip="$(hy2_public_ip || true)"; [[ -z "${ip}" ]] && ip="<你的服务器IP>"
            hy2_save_link "$(hy2_build_link "${pw}" "${ip}" "${pin}")" || true
        fi
        log_info "HY2 升级完成: $(hy2_version_installed)"
        return 0
    fi

    target_ver="${1:-$(hy2_default_version)}"
    if ! confirm "将安装 Hysteria2 ${target_ver}（官方二进制 ${arch}）：写 ${HY2_CONF_DIR}、建 ${HY2_USER} 用户、写 systemd 单元、自签证书。不动主线 VLESS/Reality。"; then
        log_info "已取消。"; return 0
    fi

    hy2_ensure_user || return 1
    mkdir -p "${HY2_CONF_DIR}" || { die "创建 ${HY2_CONF_DIR} 失败"; return 1; }
    hy2_fix_perms
    : > "${HY2_MARKER}" || { die "写标记文件失败"; return 1; }

    hy2_download_binary "${target_ver}" "${arch}" || return 1
    hy2_gen_cert || return 1

    # Reuse the existing password on repair/reinstall; generate only if absent.
    if pw="$(hy2_read_password)"; then
        log_info "沿用已有密码（不重新生成）"
    else
        pw="$(hy2_gen_secret)"
        hy2_write_password "${pw}" || return 1
    fi

    ip="$(hy2_public_ip || true)"
    if [[ -z "${ip}" ]]; then
        log_warn "取不到公网 IP，链接里先留占位符，稍后用菜单 15 重新生成。"
        ip="<你的服务器IP>"
    fi

    hy2_write_config "${pw}" "${ip}" || return 1
    hy2_write_unit || return 1
    hy2_set_journal_cap || true
    hy2_fix_perms
    run_systemctl daemon-reload || true

    if ! hy2_config_test; then
        log_error "配置测试没过，不启动服务。修好后重新点菜单 13（会走修复流程，不重新生成密码）。"
        return 1
    fi

    run_systemctl enable "${HY2_SERVICE}" || log_warn "enable 失败"
    run_systemctl restart "${HY2_SERVICE}" || { log_error "启动失败，查: journalctl -u ${HY2_SERVICE} -n 50"; return 1; }

    hy2_tune_udp || true
    hy2_selfcheck || true
    # Install finished with the config test and restart verified: snapshot the
    # known-good state and mark it, so later repairs cannot rotate it away.
    local good_snap
    good_snap="$(hy2_snapshot_create 2>/dev/null || true)"
    if [[ -n "${good_snap}" ]]; then
        hy2_snapshot_mark_good "${good_snap}" >/dev/null 2>&1 || true
    fi

    pin="$(hy2_cert_pin)"
    local link
    link="$(hy2_build_link "${pw}" "${ip}" "${pin}")"
    hy2_save_link "${link}" || log_warn "客户端链接文件写入失败（不影响服务）"
    printf '\n安装完成。V2rayNG 链接（已存 %s，权限 600）：\n%s\n' "${HY2_CLIENT_LINK}" "${link}"
    hy2_warn_firewall
    printf '\n客户端机器上先跑这条看服务端可达性：\n  curl -v --http3-only https://%s/ 2>&1 | head\n' "${ip}"
    return 0
}

# hy2_cmd_uninstall [--yes] [--keep-snapshots]
#   --yes              skip this function's own confirmation (menu 21 already
#                      confirmed the whole uninstall)
#   --keep-snapshots   keep hy2-backup-* without asking (menu 21 keeps every
#                      snapshot on purpose; deleting them is its own question)
hy2_cmd_uninstall() {
    local keep keep_snapshots=0 assume_yes=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --yes|-y) assume_yes=1 ;;
            --keep-snapshots) keep_snapshots=1 ;;
            *) die "hy2 uninstall: 未知参数 '$1'（支持 --yes --keep-snapshots）"; return 1 ;;
        esac
        shift
    done
    hy2_installed || { [[ -d "${HY2_CONF_DIR}" ]] || { log_info "HY2 没装，什么都不用做。"; return 0; }; }
    if ! hy2_marker_present; then
        die "${HY2_CONF_DIR} 没有本项目标记文件，判断不是本项目装的，拒绝删。"; return 1
    fi
    if [[ "${assume_yes}" -eq 0 ]] \
        && ! confirm "将停止并删除 HY2：服务、二进制、配置、证书、客户端链接、标记文件。主线 VLESS/Reality 完全不动。"; then
        log_info "已取消。"; return 0
    fi
    run_systemctl stop "${HY2_SERVICE}" >/dev/null 2>&1 || true
    run_systemctl disable "${HY2_SERVICE}" >/dev/null 2>&1 || true
    rm -f -- "${HY2_UNIT}" 2>/dev/null || true
    run_systemctl daemon-reload >/dev/null 2>&1 || true
    rm -f -- "${HY2_BIN}" 2>/dev/null || true
    rm -rf -- "${HY2_CONF_DIR}" 2>/dev/null || true
    rm -rf -- "${HY2_CLIENT_DIR}" 2>/dev/null || true
    id -u "${HY2_USER}" >/dev/null 2>&1 && userdel "${HY2_USER}" 2>/dev/null || true

    if [[ "${keep_snapshots}" -eq 1 ]]; then
        log_info "HY2 快照保留在 ${HY2_SNAPSHOT_PARENT}（hy2-backup-*）。"
    else
        printf '要不要顺手删掉 HY2 快照（含明文凭据）？输入 yes 删除，其他保留： '
        read -r keep || keep=""
        if [[ "${keep}" == "yes" ]]; then
            local d
            while IFS= read -r d; do
                [[ -n "${d}" ]] && rm -rf -- "${d}"
            done < <(hy2_snapshot_list)
            log_info "HY2 快照已删除。"
        else
            log_info "HY2 快照保留在 ${HY2_SNAPSHOT_PARENT}（hy2-backup-*）。"
        fi
    fi
    hy2_untune_udp || true
    log_info "HY2 已卸载，主线节点未受影响。"
    return 0
}

hy2_cmd_link() {
    local pw pin ip
    hy2_installed || { die "HY2 还没装。先走菜单 13。"; return 1; }
    pw="$(hy2_read_password)" || { die "找不到密码文件 ${HY2_CONF_DIR}/.password"; return 1; }
    pin="$(hy2_cert_pin)" || { die "读证书指纹失败: ${HY2_CERT}"; return 1; }
    ip="$(hy2_public_ip || true)"
    [[ -z "${ip}" ]] && ip="<你的服务器IP>"
    local link
    link="$(hy2_build_link "${pw}" "${ip}" "${pin}")"
    hy2_save_link "${link}" || true
    printf '%s\n' "${link}"
    # Never written to a log file: terminal + the 600 client file only.
    return 0
}

hy2_cmd_status() {
    local state
    printf 'HY2 服务: %s (%s)\n' "$(hy2_service_state)" "$(hy2_service_enabled)"
    printf '版本: %s\n' "$(hy2_version_installed)"
    local obfs_line="关闭"
    if [[ -f "${HY2_CONF}" ]] && grep -qE '^obfs:' "${HY2_CONF}" 2>/dev/null; then
        obfs_line="salamander"
    fi
    printf '混淆: %s\n' "${obfs_line}"
    local port
    port="$(hy2_conf_port || true)"
    port="${port:-${HY2_PORT}}"
    if [[ "${XRAY_TEST_MODE:-0}" != "1" ]]; then
        printf '监听(UDP %s):\n' "${port}"
        ss -ulpn 2>/dev/null | grep -E "[:.]${port}[[:space:]]" | head -3
        printf 'journal 尾部:\n'
        journalctl -u "${HY2_SERVICE}" -n 10 --no-pager 2>/dev/null | tail -10
    fi
    printf '\n重启 HY2 服务？(每次重启只会重启 HY2，不碰主线) [y/N]: '
    local a; read -r a || a=""
    case "${a}" in
        y|Y|yes) run_systemctl restart "${HY2_SERVICE}" && log_info "已重启 ${HY2_SERVICE}" ;;
        *) : ;;
    esac
    return 0
}

hy2_cmd_logs() {
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        log_info "journal (test mode): empty"
        return 0
    fi
    journalctl -u "${HY2_SERVICE}" -n "${1:-80}" --no-pager 2>/dev/null || die "读 journal 失败"
    return 0
}

hy2_cmd_rotate_cert() {
    local snap pin ip pw
    hy2_installed || { die "HY2 还没装。"; return 1; }
    if ! confirm "将生成一张新的自签证书并换掉旧的，然后重启 HY2。⚠ 每个客户端都要用新链接重导（指纹会变），旧链接会连不上。主线 Reality 不受影响。"; then
        log_info "已取消。"; return 0
    fi
    snap="$(hy2_snapshot_create)" || return 1
    hy2_gen_cert || { hy2_rollback_after_failure "${snap}" "生成新证书失败" || true; return 1; }
    if ! hy2_config_test; then
        hy2_rollback_after_failure "${snap}" "新证书配置测试失败" || true
        return 1
    fi
    run_systemctl restart "${HY2_SERVICE}" || { hy2_rollback_after_failure "${snap}" "轮换证书后重启失败" || true; return 1; }
    pw="$(hy2_read_password)" || return 1
    pin="$(hy2_cert_pin)"
    ip="$(hy2_public_ip || true)"; [[ -z "${ip}" ]] && ip="<你的服务器IP>"
    local link
    link="$(hy2_build_link "${pw}" "${ip}" "${pin}")"
    hy2_save_link "${link}" || log_warn "客户端链接文件写入失败（不影响服务）"
    printf '\n证书已轮换。V2rayNG 新链接（旧链接作废，已存 %s）：\n%s\n' "${HY2_CLIENT_LINK}" "${link}"
    return 0
}

hy2_cmd_restore() {
    local d
    d="${1:-$(hy2_snapshot_latest)}"
    [[ -n "${d}" ]] || { die "没有 HY2 快照"; return 1; }
    if ! confirm "将把 HY2 恢复到快照 ${d}（只动 HY2，主线不动）。"; then
        log_info "已取消。"; return 0
    fi
    hy2_snapshot_restore "${d}" || { log_error "HY2 恢复失败，快照未通过校验或服务未起来（快照: ${d}）"; return 1; }
    return 0
}

# hy2_validate_sni <domain>: public DNS name only, no scheme/port/path.
hy2_validate_sni() {
    local d="${1:-}"
    [[ -n "${d}" && "${#d}" -le 253 ]] || return 1
    [[ "${d}" == *.* ]] || return 1
    [[ "${d}" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    [[ "${d}" != *..* && "${d}" != *. ]] || return 1
    [[ ! "${d}" =~ ^[0-9.]+$ ]] || return 1
    case "${d}" in
        localhost|*.local|*.internal) return 1 ;;
    esac
    return 0
}

# hy2_set_sni <domain>: persist SNI, reissue the leaf cert, restart HY2 and
# regenerate the client link (the pin changes, so old links stop working).
hy2_set_sni() {
    local domain="${1:-}" old="${HY2_SNI}" pw pin ip link snap url
    hy2_validate_sni "${domain}" || { die "伪装域名不合法: ${domain}（只接受公网域名，不带协议/端口/路径）"; return 1; }
    url="https://${domain}"
    hy2_validate_masquerade_url "${url}" || { die "伪装页面地址不合法: ${url}"; return 1; }
    hy2_installed || { die "HY2 还没装。先走菜单 13。"; return 1; }
    pw="$(hy2_read_password)" || { die "找不到密码文件"; return 1; }
    ip="$(hy2_public_ip || true)"
    snap="$(hy2_snapshot_create 2>/dev/null || true)"
    printf '%s\n' "${domain}" > "${HY2_SNI_FILE}" || { die "无法写入 ${HY2_SNI_FILE}"; return 1; }
    chmod 600 "${HY2_SNI_FILE}" 2>/dev/null || true
    HY2_SNI="${domain}"
    if ! hy2_gen_cert || ! hy2_write_config "${pw}" "${ip}" "${url}"; then
        printf '%s\n' "${old}" > "${HY2_SNI_FILE}"; HY2_SNI="${old}"
        hy2_rollback_after_failure "${snap}" "重签证书或写配置失败" || true
        return 1
    fi
    hy2_fix_perms
    if ! hy2_config_test || ! run_systemctl restart "${HY2_SERVICE}"; then
        printf '%s\n' "${old}" > "${HY2_SNI_FILE}"; HY2_SNI="${old}"
        if hy2_rollback_after_failure "${snap}" "配置测试或重启失败"; then
            die "HY2 配置/重启失败，已回滚到 ${old}（已验证）。"
        else
            die "HY2 配置/重启失败，且 ROLLBACK FAILED：HY2 节点可能仍是坏的（快照: ${snap:-无}）。"
        fi
        return 1
    fi
    pin="$(hy2_cert_pin)" || { die "读证书指纹失败"; return 1; }
    link="$(hy2_build_link "${pw}" "${ip}" "${pin}")"
    hy2_save_link "${link}" || true
    log_info "HY2 伪装域名与页面已更新: ${domain}（证书已重签，链接已更新）"
    log_info "请用菜单 15 重新导入客户端链接；旧链接因 pin 变化已失效。"
    return 0
}

# hy2_cmd_sni: show/set/reset the HY2 TLS SNI (menu 20).
hy2_cmd_sni() {
    local sub="${1:-}" domain=""
    if [[ -z "${sub}" ]]; then
        printf '当前 HY2 伪装域名(SNI): %s\n' "${HY2_SNI}"
        printf '新域名（如 www.apple.com，回车取消）: '
        read -r domain || return 0
        [[ -n "${domain}" ]] || return 0
        hy2_set_sni "${domain}"
        return $?
    fi
    case "${sub}" in
        show) printf '%s\n' "${HY2_SNI}" ;;
        set)
            domain="${2:-}"
            if [[ -z "${domain}" ]]; then
                printf '新域名: '
                read -r domain || return 0
            fi
            hy2_set_sni "${domain}"
            ;;
        reset) hy2_set_sni "www.apple.com" ;;
        *) die "hy2 sni: 未知子命令 '${sub}' (show|set|reset)"; return 1 ;;
    esac
}

# -------------------------------------------------------------- menu ----
hy2_menu() {
    local c
    printf '%s\n' '┄┄┄┄┄┄┄┄┄┄┄┄┄┄ Hysteria2 附加协议 ┄┄┄┄┄┄┄┄┄┄┄┄┄┄'
    printf ' 13. 安装 HY2（已装时=自定义升级）\n'
    printf ' 14. 卸载 HY2\n'
    printf ' 15. 查看 HY2 链接（V2rayNG）\n'
    printf ' 16. HY2 状态 / 重启服务\n'
    printf ' 17. 查看 HY2 日志\n'
    printf ' 18. 轮换 HY2 证书\n'
    printf ' 20. 自定义伪装域名（重签证书并更新链接）\n'
    
    printf '请选择 [13-18/20]: '
    read -r c || return 0
    case "${c}" in
        13) hy2_cmd_install ;;
        14) hy2_cmd_uninstall ;;
        15) hy2_cmd_link ;;
        16) hy2_cmd_status ;;
        17) hy2_cmd_logs ;;
        18) hy2_cmd_rotate_cert ;;
        20) hy2_cmd_sni ;;
        *) printf '无效选择：%s\n' "${c}"; return 0 ;;
    esac
    return 0
}

hy2_cmd() {
    local sub="${1:-}"
    shift || true
    case "${sub}" in
        install) hy2_cmd_install "$@" ;;
        uninstall) hy2_cmd_uninstall "$@" ;;
        link) hy2_cmd_link ;;
        status) hy2_cmd_status ;;
        logs) hy2_cmd_logs "$@" ;;
        rotate-cert) hy2_cmd_rotate_cert ;;
        sni) hy2_cmd_sni "$@" ;;
        restore) hy2_cmd_restore "$@" ;;
        snapshot) hy2_snapshot_create ;;
        menu|"") hy2_menu ;;
        *) die "hy2: 未知子命令 '${sub}' (install|uninstall|link|status|logs|rotate-cert|sni|restore|snapshot)"; return 1 ;;
    esac
}
