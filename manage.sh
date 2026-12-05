#!/usr/bin/env bash
#
# manage.sh — menu + direct commands for DSH.
#
# Menu display name: DSH 一键部署. Launch command: `DSH` (install.sh
# copies this tool to a persistent dir and creates a /usr/local/bin/DSH
# symlink to the persistent copy; never overwrites an existing regular
# file, and never points the launcher at a /tmp download dir).
#
# Menu:
#   1  system security: change auth method (password off, key login on)  7  node config management
#   2  view current core version               8  DSH-Reality share link
#   3  check official updates                  9  config + service status
#   4  manual core upgrade                    10  line diagnostics
#   5  rollback to latest snapshot            11  logs
#   6  backup (create snapshot)               12  official BBR+FQ
#   0  exit
# Direct `install` command is kept as a fallback (menu 1 no longer shows it).
# Uninstall is NOT in the menu; it stays as a direct command only
# (triple-confirmed for purge). No third-party kernel install exists: menu 12
# only persists/applies the in-tree BBR algorithm plus fq.
# Rollback is menu 5 only (menu 6 is backup only).
#
# Direct commands (same functions, scriptable):
#   manage.sh status|version|check-update|install [ver]|upgrade [ver]|
#             downgrade [ver]|rollback [snapshot]|backup|restore [snapshot]|
#             node <sub>|share|diag [--loopback]|logs|uninstall|bbr <sub>|
#             auth|menu|help
# auth = menu 1, 更改认证方式（关闭密码、开启密钥登录）.
#
# Every destructive/overwriting operation states its impact and requires
# confirmation. No silent auto-upgrade exists anywhere in this tool.

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/download.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/backup.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/perm.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/node.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/service.sh"
# lib/bbr.sh 按需加载：只有菜单 12 或 `DSH bbr` 才会 source，
# 打开菜单/日常操作不再为它付解析成本。
_bbr_lib() {
    # shellcheck disable=SC1091
    [[ -n "${_BBR_LOADED:-}" ]] || { source "${SCRIPT_DIR}/lib/bbr.sh"; _BBR_LOADED=1; }
}
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/hy2.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/ui.sh"
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/lib/chain.sh"


usage() {
    printf 'Usage: %s [command] [args]\n' "$(basename "$0")"
    printf 'Commands: status, version, check-update, install [ver], upgrade [ver], downgrade [ver],\n'
    printf '          rollback [snapshot], backup, restore [snapshot], node <sub>,\n'
    printf '          share, diag [--loopback], logs, uninstall [--yes] [--purge], bbr <sub>, auth,\n'
    printf '          hy2 <install|uninstall|link|status|logs|rotate-cert|sni|restore|snapshot>,
          chain <on|off|status|rollback>, smoke, menu, help\n'
    printf 'auth = menu 1, 更改认证方式（关闭密码、开启密钥登录）\n'
    printf 'hy2 = Hysteria2 附加协议（菜单 13-18，20 = 自定义伪装域名）。\n'
    printf 'BBR = 官方内核 BBR+FQ（菜单 12）；subs: enable, version, status, clear\n'
    printf 'Node subs: show, init, share, sni, restore-main\n'
    printf 'With no command, the interactive menu opens. Type `DSH` to open it.\n'
}

banner() {
    local ver rel codename xr hy2
    ver="$(current_version)"
    rel="$(dsh_release_version)"
    codename="$(dsh_release_codename)"
    xr="$(service_display_state "$(read_node_param port)")"
    xr="${xr%%$'\n'*}"
    hy2="$(hy2_service_state)"

    printf '\n'
    printf '  %s══════════════════════════════════════%s\n' "${C_GRAY}" "${C_RESET}"
    printf '%s' "${C_CYAN}"
    cat <<'EOF'
   ▄▄▄▄▄▄▄▄▄▄▄
  █  D S H  █▄▄▄▄
  █         █    ▀▄
   ▀▀▀▀▀▀▀▀▀▀▀      ▀
EOF
    printf '%s' "${C_RESET}"
    printf '  %sReality%s · %sHysteria2%s' "${C_CYAN}" "${C_RESET}" "${C_CYAN}" "${C_RESET}"
    if [[ "${rel}" != "unknown" ]]; then
        if [[ "${codename}" != "unknown" ]]; then
            printf '       %sDSH %s「%s」%s\n' "${C_GRAY}" "${rel}" "${codename}" "${C_RESET}"
        else
            printf '       %sDSH %s%s\n' "${C_GRAY}" "${rel}" "${C_RESET}"
        fi
    else
        printf '                    %sv%s%s\n' "${C_GRAY}" "${ver}" "${C_RESET}"
    fi
    printf '  %s══════════════════════════════════════%s\n' "${C_GRAY}" "${C_RESET}"
    if [[ "${xr}" == "active" ]]; then
        printf '   Reality %s●%s %s运行中%s' "${C_GREEN}" "${C_RESET}" "${C_GREEN}" "${C_RESET}"
    else
        printf '   Reality %s○%s %s已停止%s' "${C_RED}" "${C_RESET}" "${C_RED}" "${C_RESET}"
    fi
    if [[ "${hy2}" == "active" ]]; then
        printf '     HY2 %s●%s %s运行中%s\n' "${C_GREEN}" "${C_RESET}" "${C_GREEN}" "${C_RESET}"
    else
        printf '     HY2 %s○%s %s已停止%s\n' "${C_RED}" "${C_RESET}" "${C_RED}" "${C_RESET}"
    fi
    printf '\n'
}


# ------------------------------------------------------------ commands ----
cmd_status() {
    printf 'core version : %s (default %s)\n' "$(current_version)" "$(default_version)"
    printf 'service      : %s\n' "$(service_display_state "$(read_node_param port)")"
    printf 'autostart    : %s\n' "$(service_enabled)"
    printf 'listen ports : %s\n' "$(listen_ports)"
    printf 'config       : %s\n' "${XRAY_CONF}"
    if [[ -f "${XRAY_CONF}" ]]; then
        config_test "${XRAY_CONF}" >/dev/null 2>&1 && printf 'config test  : OK\n' || printf 'config test  : FAILED (run option 9/10 for details)\n'
    else
        printf 'config test  : config file missing\n'
    fi
    printf 'snapshots    : %s\n' "$(snapshot_list | wc -l)"
    printf 'service start: %s\n' "$(service_uptime)"
    printf 'log last mod : %s\n' "$(last_error_log_time)"
    return 0
}

# cmd_install [ver]: option 1, ONLY when no core is installed.
# Previously options 1 and 4 both called cmd_upgrade, which was confusing
# and could hide the "already installed" case. Now option 1 refuses when
# a core is already present and points at option 4 instead; option 4
# (cmd_upgrade) refuses nothing new, it is the already-installed path.
cmd_install() {
    if [[ -x "${XRAY_BIN}" ]]; then
        die "core is already installed (version $(current_version)); use option 4 to upgrade, not option 1. 如果配置还没建好，请重跑一键安装补建，而不是用菜单 4 升级 (if the node config is not built yet, re-run the one-click install to build it instead of using option 4 to upgrade)."
        return 1
    fi
    cmd_upgrade "$@"
}

cmd_version() {
    printf 'dsh: %s「%s」\n' "$(dsh_release_version)" "$(dsh_release_codename)"
    printf 'current: %s\n' "$(current_version)"
    printf 'default: %s\n' "$(default_version)"
    return 0
}

cmd_check_update() {
    local cur latest cmp
    cur="$(current_version)"
    latest="$(official_latest_version)" || return 1
    cmp="$(version_cmp "${latest}" "${cur}")"
    printf 'current: %s\n' "${cur}"
    printf 'latest : %s\n' "${latest}"
    if [[ "${cmp}" == "1" ]]; then
        printf 'update available: %s -> %s (run option 4 to upgrade manually; never automatic.)\n' "${cur}" "${latest}"
    elif [[ "${cmp}" == "0" ]]; then
        printf 'up to date.\n'
    else
        printf 'current version is newer than the latest release tag (or a pre-release).\n'
    fi
    return 0
}

cmd_upgrade() {
    local target="${1:-}"
    if [[ -z "${target}" ]]; then
        printf 'Target version (e.g. 26.10.31): '
        read -r target || target=""
    fi
    if [[ -z "${target}" ]]; then
        die "target version is required."
        return 1
    fi
    upgrade_core "${target}"
}

cmd_downgrade() {
    local target="${1:-}" cur cmp
    if [[ -z "${target}" ]]; then
        printf 'Target version to downgrade to (e.g. 26.3.27): '
        read -r target || target=""
    fi
    if [[ -z "${target}" ]]; then
        die "target version is required."
        return 1
    fi
    cur="$(current_version)"
    cmp="$(version_cmp "${target}" "${cur}")"
    if [[ "${cmp}" != "-1" ]]; then
        die "downgrade target ${target} is not older than current ${cur}; use upgrade instead."
        return 1
    fi
    upgrade_core "${target}"
}

cmd_rollback() {
    if [[ -n "${1:-}" ]]; then
        rollback_core "$1"
        return
    fi
    local base latest pick
    base="$(snapshot_baseline 2>/dev/null || true)"
    latest="$(latest_snapshot 2>/dev/null || true)"
    printf '回滚快照\n'
    printf '  新机初始基线：%s\n' "${base:-（无）}"
    printf '  最近一次快照：%s\n' "${latest:-（无）}"
    printf '直接回车=回滚到最近快照；输入 b=回滚到初始基线；也可输入快照路径。\n'
    printf '选择: '
    read -r pick || return 0
    case "${pick}" in
        "") rollback_core "${latest}" ;;
        b|B) [[ -n "${base}" ]] || { printf '没有初始基线快照。\n'; return 1; }; rollback_core "${base}" ;;
        *) rollback_core "${pick}" ;;
    esac
}

cmd_backup() {
    local snap
    snap="$(snapshot_create)" || return 1
    printf 'backup created: %s\n' "${snap}"
    printf 'snapshots:\n'
    snapshot_list
    return 0
}

# ------------------------------------------------------------ node cmds ----
# rollback_node_config <snapshot>: restore a node change and verify it.
# Returns 0 only when the snapshot restored, permission migration passed,
# the restored config passes config_test, and the service restarted.
# Returns 1 otherwise; callers must report a failed rollback honestly
# instead of claiming the previous config was restored.
rollback_node_config() {
    local snap="$1" ok=1
    snapshot_restore "${snap}" full || ok=0
    migrate_permissions || ok=0
    config_test "${XRAY_CONF}" || ok=0
    service_restart || ok=0
    if [[ "${ok}" -eq 1 ]]; then
        log_info "previous config restored and verified: ${snap}"
        return 0
    fi
    log_error "rollback failed: previous config could not be restored and verified; node may still be faulty (snapshot: ${snap})"
    return 1
}

# abort_node_change <reason> <snapshot>: restore and report the real result.
# Never claims success when the rollback could not be verified.
abort_node_change() {
    local reason="$1" snap="$2"
    if rollback_node_config "${snap}"; then
        die "node change aborted: ${reason}; previous config restored and verified."
    else
        die "node change aborted: ${reason}; ROLLBACK FAILED: previous config could not be restored/verified; node may still be faulty (snapshot: ${snap})."
    fi
    return 1
}

# apply_node_config <tmpconf> <label>: test-then-switch + auto-rollback
# for node parameter changes (SNI, Vision on/off). The caller must
# already have: a temp config rendered and tested OK, and confirmation
# done. This helper then: takes a snapshot, stops the service, installs
# the temp config atomically (cp -a), migrates permissions, tests the
# LIVE config, migrates again (root-run tests can create root-owned
# log files), and restarts. On ANY failure after the install, it
# restores the snapshot (original config preserved) and returns 1.
# On success it returns 0; the caller then writes the new params file
# (params are only updated after a successful switch, so params and
# live config can never diverge on failure).
apply_node_config() {
    local tmpconf="$1" label="${2:-node config}" snap
    snap="$(snapshot_create)" || return 1
    # Exposed so a caller whose follow-up step fails (e.g. writing params)
    # can roll the already-switched config back to this snapshot.
    APPLY_NODE_SNAPSHOT="${snap}"
    service_stop || true
    cp -a "${tmpconf}" "${XRAY_CONF}" || {
        log_error "failed to install ${label}; restoring snapshot."
        abort_node_change "install failed" "${snap}"
        return 1
    }
    migrate_permissions || {
        log_error "permission migration failed for ${label}; restoring snapshot."
        abort_node_change "permission migration failed" "${snap}"
        return 1
    }
    if ! config_test "${XRAY_CONF}"; then
        log_error "live config test failed for ${label}; restoring snapshot."
        abort_node_change "live config test failed" "${snap}"
        return 1
    fi
    migrate_permissions || {
        log_error "permission migration failed after ${label} test; restoring snapshot."
        abort_node_change "permission migration failed after test" "${snap}"
        return 1
    }
    if ! service_restart; then
        log_error "service failed to restart with ${label}; restoring snapshot."
        abort_node_change "service restart failed" "${snap}"
        return 1
    fi
    log_info "${label} applied (snapshot kept: ${snap})."
    return 0
}

node_show() {
    local host port flow sni dest
    host="$(read_node_param host)"
    if [[ -z "${host}" ]]; then
        die "no node params file found (${NODE_PARAMS_FILE}). Run 'node init' first to record the existing node, or install a fresh node with install.sh."
        return 1
    fi
    port="$(read_node_param port)"
    flow="$(read_node_param flow)"
    sni="$(read_node_param sni)"
    dest="$(read_node_param dest)"
    masked_summary "${host}" "${port}" "${flow}" "${sni}" "${dest}"
    return 0
}

node_init() {
    local host port sni dest flow uuid priv pub sid
    printf 'Record an existing node (values go to the root-only params file, never to the repo).\n'
    printf 'Server address (IP or domain): '
    read -r host || host=""
    [[ -n "${host}" ]] || { die "server address is required."; return 1; }
    printf 'Port [443]: '
    read -r port || port=""
    port="${port:-443}"
    printf 'SNI: '
    read -r sni || sni=""
    printf 'Reality dest: '
    read -r dest || dest=""
    if [[ -n "${dest}" && "${dest}" != *":"* ]]; then dest="${dest}:443"; fi
    printf 'Flow (vision/none) [vision]: '
    read -r flow || flow=""
    flow="${flow:-vision}"
    printf 'UUID: '
    read -r uuid || uuid=""
    printf 'Reality private key: '
    read -r priv || priv=""
    printf 'Reality public key: '
    read -r pub || pub=""
    printf 'shortId: '
    read -r sid || sid=""
    if [[ -z "${uuid}" || -z "${priv}" || -z "${pub}" || -z "${sid}" || -z "${sni}" || -z "${dest}" ]]; then
        die "all node parameters are required."
        return 1
    fi
    validate_sni "${sni}" || return 1
    confirm "Impact: node parameters will be written to the root-only file ${NODE_PARAMS_FILE} (never to the repo)." || { log_info "node init cancelled."; return 1; }
    write_node_params "${uuid}" "${priv}" "${pub}" "${sid}" "${host}" "${port}" "${sni}" "${dest}" "${flow}" || return 1
    log_info "node params recorded."
    return 0
}

node_share() {
    local uuid host port flow sni pub sid
    uuid="$(read_node_param uuid)"
    host="$(read_node_param host)"
    port="$(read_node_param port)"
    flow="$(read_node_param flow)"
    sni="$(read_node_param sni)"
    pub="$(read_node_param public_key)"
    sid="$(read_node_param shortid)"
    if [[ -z "${uuid}" || -z "${host}" || -z "${port}" || -z "${sni}" || -z "${pub}" || -z "${sid}" ]]; then
        die "node params incomplete; run 'node init' or install a fresh node first."
        return 1
    fi
    printf 'DSH-Reality 链接（仅本终端显示；不要公开发送）：\n'
    build_share_link "${uuid}" "${host}" "${port}" "${flow}" "${sni}" "${pub}" "${sid}" "DSH-Reality"
    printf '\n'
    return 0
}

# node_set_sni [domain]: changes only the Reality SNI (serverNames) to a
# custom domain (default www.apple.com when no domain is given). The node
# identity (uuid/keys/port/dest/flow) is preserved; the service restarts
# and the old share link stops working (clients must re-import the new
# link). An IP SNI is rejected (it breaks the Reality handshake).
node_set_sni() {
    local new_sni="${1:-}" uuid sid priv pub host port dest flow
    uuid="$(read_node_param uuid)"
    sid="$(read_node_param shortid)"
    priv="$(read_node_param private_key)"
    pub="$(read_node_param public_key)"
    host="$(read_node_param host)"
    port="$(read_node_param port)"
    dest="$(read_node_param dest)"
    flow="$(read_node_param flow)"
    if [[ -z "${uuid}" || -z "${sid}" || -z "${priv}" || -z "${pub}" || -z "${host}" || -z "${port}" || -z "${dest}" || -z "${flow}" ]]; then
        die "node params incomplete; run 'node init' first."
        return 1
    fi
    if [[ -z "${new_sni}" ]]; then
        printf 'Custom SNI domain [www.apple.com]: '
        read -r new_sni || new_sni=""
        new_sni="${new_sni:-www.apple.com}"
    fi
    validate_sni "${new_sni}" || return 1
    # Keep Reality's two halves consistent: dest is the same domain on 443.
    dest="${new_sni}:443"
    # Lightweight, warn-only precheck (camouflage case): DNS/TLS warnings
    # never block the change; the confirm below is the user's decision.
    # The local IP is passed only when the node host itself is an IP,
    # and only the "own domain" precheck mode would use it.
    local sni_local_ip=""
    case "${host}" in
        *.*.*.*) sni_local_ip="${host}" ;;
    esac
    sni_precheck "${new_sni}" "${dest}" "camouflage" "${sni_local_ip}" || true
    confirm "Impact: SNI and dest will change to ${new_sni} / ${dest} (kept in sync), the config will be rewritten (other node values preserved), the service will restart, and the old share link will stop working (clients must re-import the new link). A snapshot is taken first." || { log_info "SNI change cancelled."; return 1; }
    # Temp config MUST end in .json: real Xray rejects a bare mktemp
    # file on format detection before content ("Failed to get format").
    local tmpdir tmpconf
    tmpdir="$(mktemp -d)" || { die "cannot create temp dir"; return 1; }
    tmpconf="${tmpdir}/config.json"
    # shellcheck disable=SC2064
    trap "rm -rf -- '${tmpdir}'; trap - RETURN" RETURN
    render_config "${uuid}" "${sid}" "${priv}" "${new_sni}" "${port}" "${flow}" "${dest}" "${tmpconf}" || { rm -rf -- "${tmpdir}"; return 1; }
    config_test "${tmpconf}" || { rm -rf -- "${tmpdir}"; return 1; }
    # Test-then-switch: the temp config is already tested; apply_node_config
    # snapshots, installs, live-tests, and restarts, restoring the snapshot
    # automatically on any failure after the install. Params are written
    # only after a successful switch.
    # Write params to a temp file first, switch, then rename: if the rename
    # fails the live config is rolled back, so params and config never end up
    # one-new-one-old (which used to produce a dead share link).
    local params_tmp="${NODE_PARAMS_FILE}.new.$$"
    if ! ( export NODE_PARAMS_FILE="${params_tmp}"; \
           write_node_params "${uuid}" "${priv}" "${pub}" "${sid}" "${host}" "${port}" "${new_sni}" "${dest}" "${flow}" ); then
        rm -rf -- "${tmpdir}"; rm -f -- "${params_tmp}"
        die "SNI change aborted: could not prepare node.params; live config untouched."
        return 1
    fi
    if ! apply_node_config "${tmpconf}" "SNI change"; then
        rm -rf -- "${tmpdir}"; rm -f -- "${params_tmp}"
        return 1
    fi
    rm -rf -- "${tmpdir}"
    # Failure injection for the regression test (test mode only, like the
    # other XRAY_TEST_* hooks): a failed params rename must roll the already
    # switched config back.
    if [[ "${XRAY_TEST_MODE:-0}" == "1" && "${XRAY_TEST_PARAMS_RENAME_FAIL:-0}" == "1" ]]; then
        rm -f -- "${params_tmp}"
        abort_node_change "node.params write failed (injected)" "${APPLY_NODE_SNAPSHOT}"
        return 1
    fi
    if ! mv -f -- "${params_tmp}" "${NODE_PARAMS_FILE}"; then
        rm -f -- "${params_tmp}"
        abort_node_change "node.params write failed" "${APPLY_NODE_SNAPSHOT}"
        return 1
    fi
    log_info "SNI changed to ${new_sni}."
    masked_summary "${host}" "${port}" "${flow}" "${new_sni}" "${dest}"
    node_share
    return 0
}

# node_restore_main: re-render the Vision main config from params
# (snapshot + confirm + test + restart via apply_node_config).
# The old no-Vision variant file (generate/activate) was removed in
# the slim version; restoring the main node does not need it, and a
# broken config is also recoverable via menu 5 rollback.
node_restore_main() {
    local uuid sid priv sni port dest
    uuid="$(read_node_param uuid)"
    sid="$(read_node_param shortid)"
    priv="$(read_node_param private_key)"
    sni="$(read_node_param sni)"
    port="$(read_node_param port)"
    dest="$(read_node_param dest)"
    if [[ -z "${uuid}" || -z "${sid}" || -z "${priv}" || -z "${sni}" || -z "${port}" || -z "${dest}" ]]; then
        die "node params incomplete; run 'node init' first."
        return 1
    fi
    confirm "Impact: the running node config will be replaced by the Vision main config rendered from params (service will restart). A snapshot is taken first." || { log_info "restore cancelled."; return 1; }
    local tmpdir tmpconf
    tmpdir="$(mktemp -d)" || { die "cannot create temp dir"; return 1; }
    tmpconf="${tmpdir}/config.json"
    # shellcheck disable=SC2064
    trap "rm -rf -- '${tmpdir}'; trap - RETURN" RETURN
    render_config "${uuid}" "${sid}" "${priv}" "${sni}" "${port}" "vision" "${dest}" "${tmpconf}" || { rm -rf -- "${tmpdir}"; return 1; }
    config_test "${tmpconf}" || { rm -rf -- "${tmpdir}"; return 1; }
    apply_node_config "${tmpconf}" "Vision main config" || { rm -rf -- "${tmpdir}"; return 1; }
    rm -rf -- "${tmpdir}"
    log_info "Vision main node restored."
    return 0
}

cmd_node() {
    local sub="${1:-}"
    shift || true
    case "${sub}" in
        ""|show) node_show ;;
        init) node_init ;;
        share) node_share ;;
        sni) node_set_sni "$@" ;;
        restore-main) node_restore_main ;;
        *) die "node: unknown subcommand '${sub}' (show|init|share|sni|restore-main)."; return 1 ;;
    esac
}

cmd_share() {
    node_share
}

# Menu 1 rollback timer (minimal, supplement only — never a substitute
# for testing key login in a new session):
#   Unit name: dsh-auth-rollback (systemd-run transient, 10 minutes).
#   State file: ${DSH_STATE_DIR}/auth-rollback.state
#     (test override: XRAY_TEST_AUTH_STATE, test mode only).
#     Contents: "pending" + bak_main= + bak_list= lines, or "rolled_back".
#   Cancel command: `manage.sh auth-confirm` (also offered when menu 1
#     is re-entered with a pending timer).
#   Timer-fire command: `manage.sh auth-rollback` (restores the backups
#     recorded in the state file, restarts ssh, writes rolled_back).
#   Log file: auth-rollback.log next to the state file.
# The timer is started only AFTER sshd backups are made; if it is never
# confirmed, it restores the backups at 10 minutes and the next menu 1
# entry prints "上次未确认，已自动回滚" once, then clears the state.
# _sshd_restore_bak <backup>: restore one sshd backup to its original path.
# Returns non-zero when the backup is missing or the copy fails, so callers
# can report a failed restore instead of claiming the auth change was undone.
_sshd_restore_bak() {
    local bak="$1" orig
    [[ -n "${bak}" ]] || return 1
    if [[ ! -f "${bak}" ]]; then
        log_error "sshd 备份不存在: ${bak}"
        return 1
    fi
    # backup name is <path>.bak-YYYYMMDD-HHMMSS; strip the suffix.
    orig="$(printf '%s' "${bak}" | sed -E 's/\.bak-[0-9]+-[0-9]+$//')"
    if ! cp -a --remove-destination "${bak}" "${orig}"; then
        log_error "恢复 sshd 配置失败: ${bak} -> ${orig}"
        return 1
    fi
    return 0
}

# _sshd_restore_all <main-backup> <backup-list>: restore every sshd backup.
# Returns 0 only when all copies succeeded; any failure is reported and the
# caller must not claim the previous auth state was restored.
_sshd_restore_all() {
    local main_bak="$1" list="$2" f rc=0
    [[ -n "${main_bak}" ]] && { _sshd_restore_bak "${main_bak}" || rc=1; }
    for f in ${list}; do
        _sshd_restore_bak "${f}" || rc=1
    done
    return "${rc}"
}

# _sshd_restart_best_effort: only for the failed-restart path of cmd_auth.
# Restoring the backups puts the old config back on disk, but the daemon may
# already be stopped: if the operator closes the session nothing brings it
# back. Try to start it again, and never let this attempt change the outcome
# (it always returns 0; the caller still reports the original failure).
# Not a verification: a daemon that fails to come back is NOT reported as
# success anywhere. Test mode records the attempt instead of touching the
# real service, so the failure path can be exercised without risk.
_sshd_restart_best_effort() {
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        if [[ -n "${XRAY_TEST_SSHD_RESTART_LOG:-}" ]]; then
            printf 'attempt\n' >> "${XRAY_TEST_SSHD_RESTART_LOG}" 2>/dev/null || true
        fi
        printf '测试模式：已模拟“回滚后尽力重启 sshd”这一步（不碰真实服务）。\n'
        return 0
    fi
    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
    else
        service ssh restart 2>/dev/null || service sshd restart 2>/dev/null || true
    fi
    return 0
}

auth_state_file() {
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        test_override XRAY_TEST_AUTH_STATE || printf '/tmp/dsh-auth-rollback-test.state'
        return 0
    fi
    printf '%s' "${DSH_STATE_DIR}/auth-rollback.state"
}
auth_log_file() {
    local state
    state="$(auth_state_file)"
    printf '%s/auth-rollback.log' "$(dirname "${state}")"
}
auth_timer_start() {
    local bak_main="$1" bak_list="$2" state log
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf '测试模式：回滚定时器已模拟启动（10 分钟，单元 dsh-auth-rollback），不调用 systemd-run，不写真实状态文件。\n'
        return 0
    fi
    state="$(auth_state_file)"; log="$(auth_log_file)"
    if ! mkdir -p "$(dirname "${state}")" 2>/dev/null; then
        log_error "auth rollback timer: cannot create state dir for ${state}; no automatic rollback available."
        return 1
    fi
    if ! {
        printf 'pending\n'
        printf 'bak_main=%s\n' "${bak_main}"
        printf 'bak_list=%s\n' "${bak_list}"
    } > "${state}" 2>/dev/null; then
        log_error "auth rollback timer: cannot write state file ${state}; no automatic rollback available."
        return 1
    fi
    printf '%s auth rollback timer starting: 10 minutes, unit dsh-auth-rollback, state %s, log %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '')" "${state}" "${log}" >> "${log}" 2>/dev/null || true
    if ! command -v systemd-run >/dev/null 2>&1; then
        rm -f "${state}" 2>/dev/null || true
        log_error "auth rollback timer: systemd-run not available; no automatic rollback will happen."
        return 1
    fi
    if ! systemd-run --on-active=10min --unit=dsh-auth-rollback --timer-property=AccuracySec=1s "${SCRIPT_DIR}/manage.sh" auth-rollback >/dev/null 2>&1; then
        rm -f "${state}" 2>/dev/null || true
        log_error "auth rollback timer: systemd-run failed; no automatic rollback will happen."
        return 1
    fi
    printf '回滚定时器已启动：10 分钟内回菜单确认测通，否则自动恢复备份的 sshd 配置。确认命令：DSH auth-confirm（或再次进菜单 1）。\n'
    return 0
}
auth_timer_cancel() {
    local state
    state="$(auth_state_file)"
    if [[ "${XRAY_TEST_MODE:-0}" != "1" ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl stop dsh-auth-rollback.timer 2>/dev/null || true
        systemctl stop dsh-auth-rollback.service 2>/dev/null || true
        # Stop a timer left by the pre-rename (lisa) release so it cannot
        # fire later and restore stale sshd backups.
        systemctl stop lisa-auth-rollback.timer 2>/dev/null || true
        systemctl stop lisa-auth-rollback.service 2>/dev/null || true
    fi
    rm -f "${state}" 2>/dev/null || true
    return 0
}
cmd_auth_confirm() {
    local state
    state="$(auth_state_file)"
    if [[ ! -f "${state}" ]] || ! grep -q '^pending' "${state}" 2>/dev/null; then
        printf '没有待确认的认证更改。\n'
        return 0
    fi
    auth_timer_cancel
    printf '已确认新会话密钥登录测通，回滚定时器已取消。\n'
    return 0
}
cmd_auth_rollback() {
    local state bak_main bak_list
    state="$(auth_state_file)"
    if [[ ! -f "${state}" ]] || ! grep -q '^pending' "${state}" 2>/dev/null; then
        log_info "auth rollback: no pending timer state, nothing to restore."
        return 0
    fi
    bak_main="$(grep '^bak_main=' "${state}" 2>/dev/null | cut -d= -f2-)"
    bak_list="$(grep '^bak_list=' "${state}" 2>/dev/null | cut -d= -f2-)"
    if ! _sshd_restore_all "${bak_main}" "${bak_list}"; then
        log_error "auth rollback: 恢复 sshd 备份失败，无法保证密码登录已恢复；备份仍在（${bak_main:-无}），请人工检查后重试。"
        printf 'rolled_back_failed\n' > "${state}" 2>/dev/null || true
        printf '%s auth rollback FAILED: could not restore sshd backups (timer not confirmed in 10 minutes).\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '')" >> "$(auth_log_file)" 2>/dev/null || true
        printf '自动回滚失败：sshd 配置可能仍是关闭密码登录的状态，请人工检查备份并重试。\n'
        return 1
    fi
    if [[ "${XRAY_TEST_MODE:-0}" != "1" ]]; then
        if ! { systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || service ssh restart 2>/dev/null || service sshd restart 2>/dev/null; }; then
            log_error "auth rollback: sshd 配置已恢复，但重启 ssh 服务失败；请立即检查 sshd 是否在运行。"
            printf 'rolled_back_failed\n' > "${state}" 2>/dev/null || true
            return 1
        fi
    fi
    if [[ "${XRAY_TEST_MODE:-0}" != "1" ]] && command -v sshd >/dev/null 2>&1 && ! sshd -t 2>/dev/null; then
        log_error "auth rollback: 配置已恢复，但恢复后的 sshd -t 校验失败；请人工检查 ${bak_main:-备份文件}。"
        printf 'rolled_back_failed\n' > "${state}" 2>/dev/null || true
        return 1
    fi
    printf 'rolled_back\n' > "${state}" 2>/dev/null || true
    printf '%s auth rollback fired: sshd backups restored and verified (timer not confirmed in 10 minutes).\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || printf '')" >> "$(auth_log_file)" 2>/dev/null || true
    printf '回滚定时器到点未确认，已自动恢复备份的 sshd 配置。\n'
    return 0
}

# cmd_auth [pubkey]: menu 1, 更改认证方式（关闭密码、开启密钥登录）.
# Foolproof flow: user pastes ONE public key line. The script validates
# the format, rejects private keys (-----BEGIN, multiline, empty), never
# prints key material (only comments), backs up authorized_keys before
# appending, sets .ssh 700 / authorized_keys 600, shows key count and
# comments, then asks a second confirmation before closing password.
# Closing password: backups sshd_config + sshd_config.d/*.conf, changes
# BOTH main file and drop-ins (first-match trap, 2026-10-31 main-machine
# lesson), sets PasswordAuthentication no, KbdInteractiveAuthentication
# no, ChallengeResponseAuthentication no, PubkeyAuthentication yes,
# PermitRootLogin prohibit-password. sshd -t failure restores backups
# and does NOT restart; success restarts ssh and rechecks sshd -T.
# No key (no input, validation fail, authorized_keys empty) = refuse.
# Test mode (XRAY_TEST_MODE=1): never touches real sshd, real
# authorized_keys, or real systemctl. Test files come from
# XRAY_TEST_AUTH_KEYS, XRAY_TEST_SSHD_CONFIG, XRAY_TEST_SSHD_DIR
# (via test_override), sshd -T / restart are simulated, and the same
# validation, backup, append, and count logic runs on those test files.
cmd_auth() {
    local pubkey="${1:-}"
    local sshd_config sshd_dir auth_keys ssh_dir
    sshd_config="$(test_override XRAY_TEST_SSHD_CONFIG || printf '/etc/ssh/sshd_config')"
    sshd_dir="$(test_override XRAY_TEST_SSHD_DIR || printf '/etc/ssh/sshd_config.d')"
    auth_keys="$(test_override XRAY_TEST_AUTH_KEYS || printf '%s/.ssh/authorized_keys' "${HOME}")"
    ssh_dir="$(dirname "${auth_keys}")"
    # Rollback-timer state, shown once on next menu 1 entry:
    local _auth_state
    _auth_state="$(auth_state_file)"
    if [[ -f "${_auth_state}" ]] && grep -q '^rolled_back_failed' "${_auth_state}" 2>/dev/null; then
        printf '警告：上次自动回滚失败，sshd 配置可能仍是关闭密码登录的状态。请人工检查备份文件，再运行 DSH auth-rollback。\n'
        rm -f "${_auth_state}" 2>/dev/null || true
    elif [[ -f "${_auth_state}" ]] && grep -q '^rolled_back' "${_auth_state}" 2>/dev/null; then
        printf '上次未确认，已自动回滚。\n'
        rm -f "${_auth_state}" 2>/dev/null || true
    elif [[ -f "${_auth_state}" ]] && grep -q '^pending' "${_auth_state}" 2>/dev/null; then
        printf '已有待确认的认证更改（回滚定时器运行中）。\n'
        if confirm "Impact: 确认你已在新会话里测通密钥登录，取消回滚定时器？" ; then
            auth_timer_cancel
            printf '已确认，回滚定时器已取消。\n'
            return 0
        else
            log_info "回滚定时器仍在运行，本次不开始新的认证更改。"
            return 1
        fi
    fi
    printf '更改认证方式（关闭密码、开启密钥登录）\n'
    printf '========================================\n'
    printf '当前 sshd 生效状态（sshd -T）：\n'
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        printf '  passwordauthentication no (测试模式模拟)\n'
        printf '  pubkeyauthentication yes (测试模式模拟)\n'
        printf '  permitrootlogin prohibit-password (测试模式模拟)\n'
        printf '  kbdinteractiveauthentication no (测试模式模拟)\n'
    elif command -v sshd >/dev/null 2>&1; then
        sshd -T 2>/dev/null | grep -iE '^(passwordauthentication|pubkeyauthentication|permitrootlogin|kbdinteractiveauthentication) ' || printf '  （sshd -T 无输出，请检查 sshd 是否可用）\n'
    else
        printf '  （sshd 未安装，无法显示当前状态）\n'
    fi
    if [[ -z "${pubkey}" ]]; then
        printf '请粘贴一行公钥（不要粘贴私钥，只粘贴公钥那一行）：\n'
        read -r pubkey || pubkey=""
    fi
    if [[ -z "${pubkey}" ]]; then
        die "公钥不能为空，拒绝关闭密码。"
        return 1
    fi
    if printf '%s' "${pubkey}" | grep -q 'BEGIN.*PRIVATE KEY'; then
        die "这是私钥，不是公钥，拒绝保存、拒绝关闭密码。请只粘贴公钥那一行。"
        return 1
    fi
    if [[ "${pubkey}" == *$'\n'* ]]; then
        die "公钥必须是单行，拒绝保存、拒绝关闭密码。"
        return 1
    fi
    if ! [[ "${pubkey}" =~ ^(ssh-ed25519|ssh-rsa|ssh-dss|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com)[[:space:]][A-Za-z0-9+/=]+([[:space:]].*)?$ ]]; then
        die "公钥格式不对，拒绝保存、拒绝关闭密码。必须是 ssh-ed25519 / ssh-rsa / ecdsa-* / sk-* 开头的公钥单行。"
        return 1
    fi
    local key_material key_comment
    key_material="$(printf '%s' "${pubkey}" | awk '{print $2}')"
    key_comment="$(printf '%s' "${pubkey}" | awk '{for(i=3;i<=NF;i++) printf "%s ", $i; print ""}' | sed 's/ *$//')"
    [[ -n "${key_comment}" ]] || key_comment="(无注释)"
    printf '你输入的公钥注释：%s（密钥值不打印）\n' "${key_comment}"
    local count=0 line comment
    if [[ -f "${auth_keys}" ]]; then
        while IFS= read -r line || [[ -n "${line}" ]]; do
            [[ -z "${line}" ]] && continue
            case "${line}" in \#*) continue ;; esac
            count=$((count+1))
            comment="$(printf '%s' "${line}" | awk '{for(i=3;i<=NF;i++) printf "%s ", $i; print ""}' | sed 's/ *$//')"
            [[ -n "${comment}" ]] || comment="(无注释)"
            printf '  已有密钥 %s：%s\n' "${count}" "${comment}"
        done < "${auth_keys}"
    fi
    printf '已有密钥数量：%s\n' "${count}"
    if [[ -f "${auth_keys}" ]] && grep -qF "${key_material}" "${auth_keys}" 2>/dev/null; then
        printf '该公钥已在 authorized_keys 里，跳过追加。\n'
    else
        local stamp bak_keys
        stamp="$(date +%Y%m%d-%H%M%S 2>/dev/null || printf 'bak')"
        mkdir -p "${ssh_dir}" || { die "无法创建 ${ssh_dir}"; return 1; }
        if [[ -f "${auth_keys}" ]]; then
            bak_keys="${auth_keys}.bak-${stamp}"
            cp -a "${auth_keys}" "${bak_keys}" || { die "备份 authorized_keys 失败，拒绝继续。"; return 1; }
            printf '已备份 authorized_keys 到：%s（只显示路径，不打印密钥）\n' "${bak_keys}"
        fi
        printf '%s\n' "${pubkey}" >> "${auth_keys}" || { die "追加公钥失败，拒绝关闭密码。"; return 1; }
        chmod 700 "${ssh_dir}" 2>/dev/null || true
        chmod 600 "${auth_keys}" 2>/dev/null || true
        printf '已追加公钥（注释：%s）。\n' "${key_comment}"
        count=$((count+1))
        printf '追加后密钥数量：%s\n' "${count}"
    fi
    if [[ "${count}" -eq 0 ]]; then
        die "authorized_keys 为空，拒绝关闭密码。请先加一把公钥。"
        return 1
    fi
    if [[ "${count}" -eq 1 ]]; then
        printf '警告：只有 1 把密钥。关闭密码后如果这把密钥丢了，会被锁在外面。\n'
        printf '请先在新会话里测通密钥登录，不要关掉当前会话。\n'
    fi
    confirm "Impact: 关闭密码登录，只留密钥登录。sshd_config 和 sshd_config.d/*.conf 都会备份并一起改，sshd -t 失败会恢复备份不重启，通过才重启 ssh 并用 sshd -T 复核。请确认你已在新会话里测通密钥登录。" || { log_info "更改认证方式已取消，密码未关闭。"; return 1; }
    local stamp bak_main bak_file f
    stamp="$(date +%Y%m%d-%H%M%S 2>/dev/null || printf 'bak')"
    if [[ -f "${sshd_config}" ]]; then
        bak_main="${sshd_config}.bak-${stamp}"
        cp -a "${sshd_config}" "${bak_main}" || { die "备份 sshd_config 失败，拒绝继续。"; return 1; }
        printf '已备份：%s\n' "${bak_main}"
    else
        die "找不到 sshd_config：${sshd_config}，拒绝继续。"
        return 1
    fi
    local bak_list=""
    if [[ -d "${sshd_dir}" ]]; then
        for f in "${sshd_dir}"/*.conf; do
            [[ -f "${f}" ]] || continue
            bak_file="${f}.bak-${stamp}"
            cp -a "${f}" "${bak_file}" || { die "备份 ${f} 失败，拒绝继续。"; return 1; }
            bak_list="${bak_list} ${bak_file}"
            printf '已备份：%s\n' "${bak_file}"
        done
    fi
    # set_sshd_value <file> <key> <value>: replace existing (uncommented)
    # directive, else append. Must run on main + every drop-in.
    set_sshd_value() {
        local file="$1" key="$2" val="$3"
        if grep -qiE "^[[:space:]]*${key}[[:space:]]" "${file}"; then
            sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]].*|${key} ${val}|I" "${file}"
        else
            printf '%s %s\n' "${key}" "${val}" >> "${file}"
        fi
    }
    local target_files="${sshd_config}"
    if [[ -d "${sshd_dir}" ]]; then
        for f in "${sshd_dir}"/*.conf; do
            [[ -f "${f}" ]] || continue
            target_files="${target_files} ${f}"
        done
    fi
    local tf key val
    for tf in ${target_files}; do
        set_sshd_value "${tf}" "PasswordAuthentication" "no"
        set_sshd_value "${tf}" "KbdInteractiveAuthentication" "no"
        set_sshd_value "${tf}" "ChallengeResponseAuthentication" "no"
        set_sshd_value "${tf}" "PubkeyAuthentication" "yes"
        set_sshd_value "${tf}" "PermitRootLogin" "prohibit-password"
    done
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        if [[ "${XRAY_TEST_SSHD_RESTART:-ok}" != "ok" ]]; then
            log_error "sshd restart FAILED (test hook): the daemon was not confirmed running; password login may be closed. Not reporting success."
            _sshd_restore_all "${bak_main}" "${bak_list}" || log_error "restoring sshd backups also failed."
            _sshd_restart_best_effort
            return 1
        fi
        printf '测试模式：不碰真实 sshd，不重启。已模拟 sshd -t 通过、sshd -T 复核 password no。\n'
        printf '更改完成（测试模式）：密码已关闭（模拟），只留密钥登录。\n'
        printf '请先在新会话里测通密钥登录，不要关掉当前会话。\n'
        if ! auth_timer_start "${bak_main}" "${bak_list}"; then
            log_error "认证已改（密码已关闭），但自动回滚定时器没起来：请立刻在新会话里确认密钥能登录；登录失败就运行 DSH auth-rollback 手动恢复备份。"
            return 1
        fi
        return 0
    fi
    if ! command -v sshd >/dev/null 2>&1; then
        die "sshd 未安装，无法校验，正在恢复备份。"
        if _sshd_restore_all "${bak_main}" "${bak_list}"; then
            log_warn "sshd 未安装：配置已恢复，未重启 sshd。"
        else
            log_error "sshd 未安装，且恢复备份失败：sshd 配置可能仍是被改过的状态（备份: ${bak_main}）。"
        fi
        return 1
    fi
    if ! sshd -t 2>&1; then
        log_error "sshd -t 校验失败，正在恢复备份，不重启。"
        if _sshd_restore_all "${bak_main}" "${bak_list}"; then
            log_warn "sshd 配置文件已恢复（未重启 sshd）。"
        else
            log_error "恢复 sshd 备份失败：sshd 配置可能仍是坏的（备份: ${bak_main}）；请人工检查。"
        fi
        return 1
    fi
    # A restart that fails leaves the daemon down while the config on disk says
    # "password no": never report success without confirming the daemon runs.
    local restart_ok=1
    if command -v systemctl >/dev/null 2>&1; then
        if systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null; then
            if ! systemctl is-active --quiet ssh 2>/dev/null && ! systemctl is-active --quiet sshd 2>/dev/null; then
                restart_ok=0
            fi
        else
            restart_ok=0
        fi
    else
        service ssh restart 2>/dev/null || service sshd restart 2>/dev/null || restart_ok=0
    fi
    if [[ "${restart_ok}" -ne 1 ]]; then
        log_error "sshd restart FAILED / daemon not active: the config says password login is closed but the daemon was NOT confirmed running. Restoring backups; do not close this session."
        _sshd_restore_all "${bak_main}" "${bak_list}" || log_error "restoring sshd backups also failed; check /etc/ssh manually."
        _sshd_restart_best_effort
        return 1
    fi
    printf '重启后 sshd -T 复核：\n'
    sshd -T 2>/dev/null | grep -iE '^(passwordauthentication|pubkeyauthentication|permitrootlogin|kbdinteractiveauthentication) ' || true
    if sshd -T 2>/dev/null | grep -qiE '^passwordauthentication[[:space:]]+no'; then
        printf '更改完成：密码已关闭，只留密钥登录。\n'
        printf '请先在新会话里测通密钥登录，不要关掉当前会话。\n'
        if ! auth_timer_start "${bak_main}" "${bak_list}"; then
            log_error "认证已改（密码已关闭），但自动回滚定时器没起来：请立刻在新会话里确认密钥能登录；登录失败就运行 DSH auth-rollback 手动恢复备份。"
            return 1
        fi
        return 0
    else
        log_error "复核未见 password no，正在恢复备份并重启。"
        if _sshd_restore_all "${bak_main}" "${bak_list}"; then
            log_warn "ssh 配置已恢复，正在重启 ssh 服务。"
        else
            log_error "恢复 sshd 备份失败：sshd 配置可能仍是坏的（备份: ${bak_main}）；请人工检查。"
        fi
        if command -v systemctl >/dev/null 2>&1; then
            systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
        fi
        return 1
    fi
}

cmd_diag() {
    bash "${SCRIPT_DIR}/diagnose.sh" "$@"
}

cmd_logs() {
    if command -v journalctl >/dev/null 2>&1; then
        journalctl -u xray -n 100 --no-pager 2>&1 | tail -100
    elif [[ -f "${XRAY_LOG_DIR}/error.log" ]]; then
        tail -100 "${XRAY_LOG_DIR}/error.log"
    else
        # Log rotation may have moved the current file away; a rotated
        # file is still readable and is better than nothing.
        local rotated
        rotated="$(ls -t "${XRAY_LOG_DIR}"/error.log.1* 2>/dev/null | head -1 || true)"
        if [[ -n "${rotated}" ]]; then
            printf '(current error.log is rotated away; showing latest rotated file: %s)\n' "${rotated}"
            case "${rotated}" in
                *.gz) zcat "${rotated}" 2>/dev/null | tail -100 ;;
                *) tail -100 "${rotated}" ;;
            esac
        else
            die "no journalctl and no error log file found."
            return 1
        fi
    fi
    return 0
}

# _uninstall_rm_tree <path> <label>: remove a tree this tool owns, but never
# an obviously dangerous path (empty, /, or a system parent dir). Non-fatal.
_uninstall_rm_tree() {
    local p="$1" label="$2"
    case "${p}" in
        ""|/|/root|/root/|/etc|/etc/|/usr|/usr/|/usr/local|/usr/local/|\
        /usr/local/share|/usr/local/share/|/usr/local/bin|/usr/local/bin/|\
        /var|/var/|/var/log|/var/log/)
            log_warn "refusing to remove ${label}: unsafe path '${p}'"
            return 0
            ;;
    esac
    [[ -e "${p}" || -L "${p}" ]] || return 0
    if rm -rf -- "${p}"; then
        log_info "${label} removed: ${p}"
    else
        log_error "could not remove ${label}: ${p}"
        return 1
    fi
    return 0
}

# cmd_uninstall (menu 21): uninstall HY2 FIRST (it is an add-on and must not
# outlive the parent install), then the Xray core via the official installer.
# Then clean everything this tool installed: launchers, tool dir, daily-smoke
# timer, logrotate rule, BBR/UDP sysctl files. Snapshots (xray-backup-*,
# hy2-backup-*) and node.params are KEPT; only a triple-confirmed purge
# deletes the state dir.
# _validate_purge_state_dir: purge 删除前置校验。realpath 规范化后必须落在
# 本工具专属状态目录内；含 ..、符号链接或越界路径一律 fail-closed。
_validate_purge_state_dir() {
    local d="${DSH_STATE_DIR:-}" rp
    if [[ -z "${d}" ]]; then
        log_error "DSH_STATE_DIR 为空，拒绝 purge。"
        return 1
    fi
    case "${d}" in
        *..*) log_error "DSH_STATE_DIR 含 ..，拒绝 purge：${d}"; return 1 ;;
    esac
    if [[ -L "${d}" ]]; then
        log_error "DSH_STATE_DIR 是符号链接，拒绝 purge：${d}"
        return 1
    fi
    rp="$(realpath -m -- "${d}" 2>/dev/null)" || { log_error "无法规范化 DSH_STATE_DIR：${d}"; return 1; }
    rp="${rp%/}"
    case "${rp}" in
        /|/root|/etc|/usr|/var|/home|/bin|/sbin|/boot|/opt|/srv|/tmp|/lib|/lib64)
            log_error "拒绝 purge 危险目录：${rp}"; return 1 ;;
    esac
    case "${rp}" in
        /root/.dsh-deploy|/root/.dsh-deploy/*) return 0 ;;
    esac
    if [[ "${XRAY_TEST_MODE:-0}" == "1" ]]; then
        return 0
    fi
    log_error "状态目录不在 /root/.dsh-deploy 范围，拒绝 purge：${rp}"
    return 1
}

cmd_uninstall() {
    local purge=0 ans ans2 lrdir f link target assume_yes=0 rc=0
    # --yes/--purge make this usable from a non-interactive SSH session: without
    # them confirm() waits on stdin and a scripted call just hangs.
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --yes|-y) assume_yes=1 ;;
            --purge) purge=1; assume_yes=1 ;;
            *) die "uninstall: unknown option '$1' (supported: --yes --purge)"; return 1 ;;
        esac
        shift
    done
    if [[ "${assume_yes}" -eq 0 ]]; then
        confirm "Impact: HY2 is removed first (service, binary, config, certs), then Xray (binary, units, geodata) and everything this tool installed: launchers, tool dir, logrotate rule, BBR/UDP sysctl. Snapshots and node.params are KEPT. A snapshot backup is taken first." || { log_info "uninstall cancelled."; return 0; }
        printf 'Also delete the DSH state dir %s (node.params, BBR backups)? [y/N]: ' "${DSH_STATE_DIR}"
        read -r ans || ans=""
        case "${ans}" in
            y|Y|yes|YES)
                # Purge needs three affirmatives: this prompt, the confirm
                # below, and the re-typed "yes". Any decline keeps the state.
                if confirm "Impact: PURGE will delete ${DSH_STATE_DIR} (node.params, BBR backups) and the official installer will also remove ${XRAY_CONF_DIR}/config.json. Snapshots are still kept, but this state cannot be restored except from a snapshot."; then
                    printf 'Type "yes" again to confirm PURGE (delete state dir): '
                    read -r ans2 || ans2=""
                    if [[ "${ans2}" == "yes" ]]; then
                        purge=1
                    else
                        log_info "purge not confirmed; continuing with state kept."
                    fi
                else
                    log_info "purge declined; continuing with state kept."
                fi
                ;;
        esac
    fi
    # The confirmation above promises a snapshot. If it cannot be taken, the
    # uninstall would destroy the only recovery path: stop instead of going on.
    if ! snapshot_create >/dev/null; then
        log_error "pre-uninstall snapshot FAILED (disk full / not writable); aborting uninstall — nothing was removed."
        return 1
    fi

    # 1) HY2 first. --yes: menu 21 already confirmed the whole uninstall.
    # --keep-snapshots: menu 21 keeps every snapshot on purpose, and a
    # foreign/partial HY2 must never block the Xray uninstall (its marker
    # check refuses to delete a directory this tool does not own).
    if ! hy2_cmd_uninstall --yes --keep-snapshots; then
        log_error "HY2 未完全卸载（多半是 ${HY2_CONF_DIR} 没有本项目标记，已按设计拒绝删除）。"
        rc=1
    fi
    hy2_untune_udp || true

    # 2) Xray itself, through the official installer (never curl|bash).
    service_stop || true
    run_systemctl disable xray || true
    local tmpdir installer
    tmpdir="$(mktemp -d)" || { die "cannot create temp dir"; return 1; }
    # shellcheck disable=SC2064
    trap "rm -rf -- '${tmpdir}'; trap - RETURN" RETURN
    installer="$(fetch_installer "${tmpdir}/install-release.sh")" || return 1
    if [[ "${purge}" -eq 1 ]]; then
        bash "${installer}" remove --purge || { die "official uninstall (purge) failed."; return 1; }
    else
        bash "${installer}" remove || { die "official uninstall failed."; return 1; }
    fi

    # 3) Launchers: current DSH and the retired lisa alias; only when the
    # symlink really points at one of this tool's copies.
    for link in "${LAUNCHER_DIR}/${LAUNCHER_NAME}" "${LAUNCHER_DIR}/${LEGACY_LAUNCHER_NAME}"; do
        [[ -L "${link}" ]] || continue
        target="$(readlink "${link}" 2>/dev/null || printf '')"
        case "${target}" in
            "${SCRIPT_DIR}/manage.sh"|"${TOOL_INSTALL_DIR}/manage.sh"|"${LEGACY_TOOL_DIR}/manage.sh")
                rm -f -- "${link}" && log_info "launcher removed: ${link}"
                ;;
        esac
    done

    # 4) 每日体检定时器（它只属于本工具）。
    if [[ "${XRAY_TEST_MODE:-0}" != "1" ]]; then
        run_systemctl disable --now dsh-smoke.timer >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/dsh-smoke.timer /etc/systemd/system/dsh-smoke.service 2>/dev/null || true
        run_systemctl daemon-reload >/dev/null 2>&1 || true
    fi

    # 5) logrotate 规则；只删内容确实是本工具的那一份。
    lrdir="${LOGROTATE_DIR:-/etc/logrotate.d}"
    for f in "${lrdir}/dsh" "${lrdir}/xray-reality-manager"; do
        [[ -f "${f}" ]] || continue
        if grep -q '/var/log/xray/\*\.log' "${f}" 2>/dev/null; then
            if rm -f -- "${f}"; then
                log_info "logrotate rule removed: ${f}"
            else
                log_error "could not remove logrotate rule: ${f}"
                rc=1
            fi
        fi
    done

    # 6) sysctl：BBR 由 bbr 模块清理（含运行时回到 cubic/fq_codel），
    #    UDP 缓冲在 HY2 卸载里已经清过，这里兜底再跑一次（幂等）。
    _bbr_lib
    bbr_remove_persisted || { log_error "BBR sysctl 清理未完成，请检查 ${BBR_SYSCTL_FILE}。"; rc=1; }
    hy2_untune_udp || true

    # 7) 工具目录：当前目录和 1.0.x 的旧目录（只删确实是本工具的那份）。
    _uninstall_rm_tree "${TOOL_INSTALL_DIR}" "tool dir" || rc=1
    if [[ "${LEGACY_TOOL_DIR}" != "${TOOL_INSTALL_DIR}" && -f "${LEGACY_TOOL_DIR}/manage.sh" ]]; then
        _uninstall_rm_tree "${LEGACY_TOOL_DIR}" "legacy tool dir" || rc=1
    fi

    # 8) purge 只删状态目录（node.params、BBR 备份）；快照永远保留。
    if [[ "${purge}" -eq 1 ]]; then
        if ! _validate_purge_state_dir; then
            log_error "purge 已中止：状态目录校验失败，未删除任何东西。"
            rc=1
        elif _uninstall_rm_tree "${DSH_STATE_DIR}" "state dir"; then
            log_info "purge complete: state dir deleted (node.params and BBR backups are gone)."
        else
            log_error "purge incomplete: ${DSH_STATE_DIR} could not be fully removed."
            rc=1
        fi
    else
        log_info "state kept: ${DSH_STATE_DIR} (node.params, BBR backups)."
    fi
    if [[ "${rc}" -ne 0 ]]; then
        log_error "uninstall INCOMPLETE: some parts could not be removed (see the errors above); re-run or clean them up by hand."
        return 1
    fi
    log_info "uninstall complete. Snapshots kept: ${SNAPSHOT_PARENT}/xray-backup-*, ${HY2_SNAPSHOT_PARENT}/hy2-backup-*."
    return 0
}

# ------------------------------------------------------------ BBR cmds ----
# cmd_smoke: 一条命令体检（调用随工具一起安装的 smoke-remote.sh）。
cmd_smoke() {
    local f="${SCRIPT_DIR}/smoke-remote.sh"
    if [[ ! -f "${f}" ]]; then
        die "体检脚本缺失：${f}（重跑一次安装器即可补上）"
        return 1
    fi
    bash "${f}" "$@"
}

cmd_bbr() {
    _bbr_lib
    local sub="${1:-}"
    shift || true
    case "${sub}" in
        ""|menu) bbr_menu ;;
        enable) bbr_enable ;;
        version) bbr_version ;;
        status) bbr_status ;;
        clear) bbr_clear ;;
        bbr3) die "BBRv3 安装已移除；请用 'DSH bbr enable'（官方内核 BBR+FQ）。"; return 1 ;;
        *) die "bbr: unknown subcommand '${sub}' (enable|version|status|clear)."; return 1 ;;
    esac
}

bbr_menu() {
    local choice
    while true; do
        printf '  ── BBR+FQ（官方内核）──\n'
        printf '  只设置 congestion=bbr + qdisc=fq；不安装内核、不重启、不改 Xray。\n'
        printf '   1.  一键启用 BBR+FQ\n'
        printf '   2.  检查版本与状态\n'
        printf '   3.  清除 BBR 配置\n'
        printf '   0.  返回\n'
        printf '请选择 [0-3]: '
        read -r choice || return 0
        case "${choice}" in
            1) bbr_enable ;;
            2) bbr_version; bbr_status || true ;;
            3) bbr_clear ;;
            0) return 0 ;;
            *) printf '无效选择：%s\n' "${choice}" ;;
        esac
        printf '按回车返回 BBR 菜单 ... '
        read -r _dummy || true
    done
}

menu() {
    local choice ns badge hy2_badge
    local rule="${C_GRAY}┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄┄${C_RESET}"
    while true; do
        banner
        if chain_active 2>/dev/null; then badge="$(ui_ok '[已启用]')"; else badge="$(ui_off '[未启用]')"; fi
        if hy2_installed 2>/dev/null; then
            if [[ "$(hy2_service_state)" == "active" ]]; then hy2_badge="$(ui_ok '[运行中]')"; else hy2_badge="$(ui_bad '[已停止]')"; fi
        else
            hy2_badge="$(ui_off '[未安装]')"
        fi

        printf "  %s\n" "${rule}"
        printf '  %s系统%s\n' "${C_CYAN_B}" "${C_RESET}"
        printf "   %s%2s%s 认证方式     %s%2s%s 核心版本\n" "${C_YELLOW}" 1 "${C_RESET}" "${C_YELLOW}" 2 "${C_RESET}"
        printf "   %s%2s%s 检查更新     %s%2s%s 升级核心\n" "${C_YELLOW}" 3 "${C_RESET}" "${C_YELLOW}" 4 "${C_RESET}"
        printf "   %s%2s%s 回滚快照     %s%2s%s 备份快照\n" "${C_YELLOW}" 5 "${C_RESET}" "${C_YELLOW}" 6 "${C_RESET}"
        printf "   %s%2s%s 节点配置     %s%2s%s 通用链接\n" "${C_YELLOW}" 7 "${C_RESET}" "${C_YELLOW}" 8 "${C_RESET}"
        printf "  %s\n" "${rule}"
        printf '  %s运维%s\n' "${C_CYAN_B}" "${C_RESET}"
        printf "   %s%2s%s 状态检查     %s%2s%s 线路诊断\n" "${C_YELLOW}" 9 "${C_RESET}" "${C_YELLOW}" 10 "${C_RESET}"
        printf "   %s%2s%s 查看日志     %s%2s%s BBR+FQ\n" "${C_YELLOW}" 11 "${C_RESET}" "${C_YELLOW}" 12 "${C_RESET}"
        printf "   %s%2s%s 卸载整机     %s%2s%s 家宽代理 %s\n" "${C_YELLOW}" 21 "${C_RESET}" "${C_YELLOW}" 22 "${C_RESET}" "${badge}"
        printf "  %s\n" "${rule}"
        printf '  %sHysteria2%s %s附加协议%s  %s\n' "${C_CYAN_B}" "${C_RESET}" "${C_GRAY}" "${C_RESET}" "${hy2_badge}"
        printf "   %s%2s%s 安装/升级    %s%2s%s 卸载\n" "${C_YELLOW}" 13 "${C_RESET}" "${C_YELLOW}" 14 "${C_RESET}"
        printf "   %s%2s%s 查看链接     %s%2s%s 状态/重启\n" "${C_YELLOW}" 15 "${C_RESET}" "${C_YELLOW}" 16 "${C_RESET}"
        printf "   %s%2s%s 日志         %s%2s%s 轮换证书\n" "${C_YELLOW}" 17 "${C_RESET}" "${C_YELLOW}" 18 "${C_RESET}"
        printf "   %s%2s%s 一键体检     %s%2s%s 自定义伪装域名\n" "${C_YELLOW}" 19 "${C_RESET}" "${C_YELLOW}" 20 "${C_RESET}"
        printf "  %s\n" "${rule}"
        printf "   %s%2s%s %s退出%s\n" "${C_YELLOW}" 0 "${C_RESET}" "${C_GRAY}" "${C_RESET}"
        printf '  %s请选择%s [0-22]: ' "${C_CYAN}" "${C_RESET}"
        read -r choice || return 0
        case "${choice}" in
            1) cmd_auth ;;
            2) cmd_version ;;
            3) cmd_check_update ;;
            4) cmd_upgrade ;;
            5) cmd_rollback ;;
            6) cmd_backup ;;
            7)
                node_show
                printf '新 Reality SNI（会同时改 dest；直接输入域名，回车返回）: '
                read -r ns || ns=""
                case "${ns}" in
                    "") ;;
                    init|share|restore-main) cmd_node "${ns}" ;;
                    *) node_set_sni "${ns}" ;;
                esac
                ;;
            8) cmd_share ;;
            9)
                cmd_status
                printf '权限审计：\n'
                validate_permissions || true
                ;;
            10) cmd_diag ;;
            11) cmd_logs ;;
            12) cmd_bbr enable ;;
            13) hy2_cmd_install ;;
            14) hy2_cmd_uninstall ;;
            15) hy2_cmd_link ;;
            16) hy2_cmd_status ;;
            17) hy2_cmd_logs ;;
            18) hy2_cmd_rotate_cert ;;
            19) cmd_smoke ;;
            20) hy2_cmd_sni ;;
            21) cmd_uninstall ;;
            22) chain_menu ;;
            0) printf '再见。\n'; return 0 ;;
            *) printf '无效选择：%s\n' "${choice}" ;;
        esac
        printf '按回车返回菜单 ... '
        read -r _dummy || true
    done
}
main() {
    # One entry check for every subcommand (install.sh and lib/hy2.sh already
    # do this): a non-root run must be refused before it changes anything.
    require_root || return 1
    local cmd="${1:-menu}"
    shift || true
    case "${cmd}" in
        menu) menu ;;
        status) cmd_status ;;
        version) cmd_version ;;
        check-update) cmd_check_update ;;
        install) cmd_install "$@" ;;
        upgrade) cmd_upgrade "$@" ;;
        downgrade) cmd_downgrade "$@" ;;
        rollback) cmd_rollback "$@" ;;
        backup) cmd_backup ;;
        restore) cmd_rollback "$@" ;;
        node) cmd_node "$@" ;;
        share) cmd_share ;;
        diag) cmd_diag "$@" ;;
        auth) cmd_auth "$@" ;;
        auth-confirm) cmd_auth_confirm ;;
        auth-rollback) cmd_auth_rollback ;;
        logs) cmd_logs ;;
        uninstall) cmd_uninstall "$@" ;;
        bbr) cmd_bbr "$@" ;;
        hy2) hy2_cmd "$@" ;;
        chain) chain_cmd "$@" ;;
        smoke) cmd_smoke "$@" ;;
        help|--help|-h) usage ;;
        *) die "unknown command: ${cmd} (run with 'help' for usage)."; return 1 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
    exit $?
fi
