#!/usr/bin/env bash
#
# tests/run_tests.sh — test-environment validation for DSH.
#
# Runs entirely in a temp sandbox with a fake xray binary, fake installer
# stub, and test-mode service helpers. NEVER touches the live VPS, real
# system paths, or real credentials. All node parameters used here are
# obvious placeholders (PLACEHOLDER-*), never real secrets.
#
# Usage: bash tests/run_tests.sh
# Exit code: 0 when every test passes, 1 otherwise.

TESTS_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}" 2>/dev/null || echo "${BASH_SOURCE[0]}")")" && pwd)"
REPO_ROOT="$(dirname "${TESTS_DIR}")"

SANDBOX="$(mktemp -d)"
trap 'rm -rf -- "${SANDBOX}"' EXIT

# ---- hermetic environment (must be exported BEFORE sourcing libs) ----
export XRAY_TEST_MODE=1
export XRAY_TEST_AUTO_CONFIRM=1
export XRAY_TEST_SERVICE_STATE=inactive
export XRAY_TEST_SERVICE_ENABLED=disabled
export XRAY_TEST_LISTEN_PORTS=""
export XRAY_TEST_LOG="${SANDBOX}/systemctl.log"
export XRAY_BIN="${SANDBOX}/bin/xray"
export XRAY_CONF_DIR="${SANDBOX}/etc/xray"
export XRAY_CONF="${SANDBOX}/etc/xray/config.json"
export XRAY_SHARE_DIR="${SANDBOX}/share/xray"
export XRAY_LOG_DIR="${SANDBOX}/log/xray"
export XRAY_UNIT_DIR="${SANDBOX}/units"
export SNAPSHOT_PARENT="${SANDBOX}/backups"
export NODE_PARAMS_FILE="${SANDBOX}/node.params"
export LAUNCHER_DIR="${SANDBOX}/launchers"
export TOOL_INSTALL_DIR="${SANDBOX}/tool"
# Sandbox isolation for log rotation: every install-path test must
# write its logrotate config here, never to the real /etc/logrotate.d.
# This global default is the backstop; install-path tests also set it
# explicitly so a forgotten assignment cannot leak to the real system.
export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
mkdir -p "${SANDBOX}/bin" "${XRAY_CONF_DIR}" "${XRAY_SHARE_DIR}" \
    "${XRAY_LOG_DIR}" "${XRAY_UNIT_DIR}" "${SNAPSHOT_PARENT}" "${LAUNCHER_DIR}" \
    "${LOGROTATE_DIR}"
# Snapshot of the real logrotate file at suite start, for the
# isolation guard test at the end: if it was absent it must stay
# absent; if it was present its content must be unchanged. This
# distinguishes a test leak from a legitimate formal install, which
# happens only after the test suite has finished.
REAL_LOGROTATE_FILE="/etc/logrotate.d/dsh"
if [[ -f "${REAL_LOGROTATE_FILE}" ]]; then
    TEST_START_LOGROTATE_HASH="$(sha256sum "${REAL_LOGROTATE_FILE}" | cut -d' ' -f1)"
else
    TEST_START_LOGROTATE_HASH="absent"
fi

# ---- fake xray binary (version embedded in the script; the fake
# installer stub rewrites the FAKE_VERSION line, so snapshots restore the
# version correctly without any sidecar file) ----
cat > "${XRAY_BIN}" <<'FAKEEOF'
#!/usr/bin/env bash
FAKE_VERSION="26.3.27"
if [[ "$1" == "version" ]]; then
  echo "Xray ${FAKE_VERSION} (Xray, Penetrates Everything.) fake (go1.27.3 linux/amd64)"
  exit 0
fi
if [[ "$1" == "run" && "$2" == "-test" ]]; then
  cfg="${@: -1}"
  if [[ -f "${cfg}" ]] && grep -q '"inbounds"' "${cfg}"; then
    # Mimic Xray: Reality dest must be host:port (a bare domain fails).
    if grep -q '"dest":' "${cfg}"; then
      dval="$(sed -n 's/.*"dest": "\([^"]*\)".*/\1/p' "${cfg}" | head -1)"
      case "${dval}" in
        *:* ) ;;
        * ) echo "Configuration failed (dest must include a port)."; exit 1 ;;
      esac
    fi
    echo "Configuration OK."
    exit 0
  fi
  echo "Configuration failed."
  exit 1
fi
if [[ "$1" == "x25519" ]]; then
  echo "PrivateKey: TEST-PRIVATE-KEY-AAAA"
  echo "Password (PublicKey): TEST-PUBLIC-KEY-AAAA"
  echo "Hash32: TEST-HASH32-AAAA"
  exit 0
fi
echo "fake xray: unknown args: $*" >&2
exit 1
FAKEEOF
chmod 755 "${XRAY_BIN}"
cp -a "${XRAY_BIN}" "${SANDBOX}/fake-new-bin"
export FAKE_NEW_BIN="${SANDBOX}/fake-new-bin"

# ---- fake official installer stub ----
cat > "${SANDBOX}/fake-installer.sh" <<'STUBEOF'
#!/usr/bin/env bash
if [[ "$1" == "install" && "$2" == "--local" ]]; then
  sed "s/^FAKE_VERSION=.*/FAKE_VERSION=\"${FAKE_TARGET_VERSION}\"/" "${FAKE_NEW_BIN}" > "${XRAY_BIN}" || exit 1
  chmod 755 "${XRAY_BIN}"
  mkdir -p "${XRAY_UNIT_DIR}"
  echo "# fake xray.service" > "${XRAY_UNIT_DIR}/xray.service"
  echo "# fake xray@.service" > "${XRAY_UNIT_DIR}/xray@.service"
  exit 0
fi
exit 1
STUBEOF
chmod 755 "${SANDBOX}/fake-installer.sh"

# ---- Debian 12 env-check fixture (sandbox, before sourcing install.sh) ----
# env_check targets Debian 12 only, but the suite host itself may be
# Ubuntu, so the suite must not read the host's /etc/os-release here.
# Production behaviour is unchanged: ENV_OS_RELEASE defaults to
# /etc/os-release when this variable is not set.
export ENV_OS_RELEASE="${SANDBOX}/env-os-release"
printf 'ID=debian\nVERSION_ID="12"\n' > "${ENV_OS_RELEASE}"
export BBR_MODULE_VERSION_FILE="${SANDBOX}/tcp_bbr_version"
printf '3' > "${BBR_MODULE_VERSION_FILE}"

# ---- BBR test paths (sandbox, before sourcing lib/bbr.sh) ----
export BBR_SYSCTL_FILE="${SANDBOX}/99-dsh-bbr.conf"
export BBR_LEGACY_SYSCTL_FILE="${SANDBOX}/99-lisa-bbr.conf"
export BBR_BACKUP_DIR="${SANDBOX}/bbr-backups"
export BBR_LEGACY_ONESHOT_UNIT="${SANDBOX}/lisa-bbr3-oneshot.service"
export FAKE_SYSCTL_STATE="${SANDBOX}/fake-sysctl-state"
export FAKE_TC_STATE="${SANDBOX}/fake-tc-state"
mkdir -p "${SANDBOX}/bbr-fakes"
# Fake sysctl (state file: congestion= / qdisc= lines).
cat > "${SANDBOX}/bbr-fakes/sysctl" <<'FAKEEOF'
#!/usr/bin/env bash
state="${FAKE_SYSCTL_STATE:-/tmp/fake-sysctl-state}"
if [[ "$1" == "-n" ]]; then
  case "$2" in
    net.ipv4.tcp_congestion_control) grep '^congestion=' "${state}" 2>/dev/null | cut -d= -f2 ;;
    net.core.default_qdisc) grep '^qdisc=' "${state}" 2>/dev/null | cut -d= -f2 ;;
    net.ipv4.tcp_available_congestion_control)
      if [[ "${FAKE_BBR_AVAILABLE:-1}" == "0" && ! -f "${FAKE_BBR_LOADED:-/nonexistent}" ]]; then
        printf 'reno cubic\n'
      else
        printf 'reno cubic bbr\n'
      fi ;;
    *) exit 1 ;;
  esac
  exit 0
fi
if [[ "$1" == "-w" ]]; then
  case "$2" in
    net.ipv4.tcp_congestion_control=*) sed -i "s/^congestion=.*/congestion=${2#*=}/" "${state}" ;;
    net.core.default_qdisc=*) sed -i "s/^qdisc=.*/qdisc=${2#*=}/" "${state}" ;;
    *) exit 1 ;;
  esac
  exit 0
fi
if [[ "$1" == "--system" ]]; then
  if [[ -f "${BBR_SYSCTL_FILE:-}" ]]; then
    c="$(grep '^net.ipv4.tcp_congestion_control=' "${BBR_SYSCTL_FILE}" | cut -d= -f2)"
    q="$(grep '^net.core.default_qdisc=' "${BBR_SYSCTL_FILE}" | cut -d= -f2)"
    [[ -n "${c}" ]] && sed -i "s/^congestion=.*/congestion=${c}/" "${state}"
    [[ -n "${q}" ]] && sed -i "s/^qdisc=.*/qdisc=${q}/" "${state}"
  else
    sed -i "s/^congestion=.*/congestion=cubic/" "${state}"
    sed -i "s/^qdisc=.*/qdisc=fq_codel/" "${state}"
  fi
  exit 0
fi
exit 1
FAKEEOF
# Fake tc (state file holds the root qdisc name).
cat > "${SANDBOX}/bbr-fakes/tc" <<'FAKEEOF'
#!/usr/bin/env bash
state="${FAKE_TC_STATE:-/tmp/fake-tc-state}"
if [[ "$1" == "qdisc" && "$2" == "show" ]]; then
  printf 'qdisc %s 0: root refcnt 2\n' "$(cat "${state}" 2>/dev/null || printf 'fq_codel')"
  exit 0
fi
if [[ "$1" == "qdisc" && "$2" == "replace" ]]; then
  if [[ "${FAKE_TC_FAIL:-0}" == "1" ]]; then exit 1; fi
  printf '%s\n' "${@: -1}" > "${state}"
  exit 0
fi
exit 1
FAKEEOF
# Fake ip (default route only).
cat > "${SANDBOX}/bbr-fakes/ip" <<'FAKEEOF'
#!/usr/bin/env bash
if [[ "$1" == "route" ]]; then
  printf 'default via 203.0.113.1 dev eth0 proto static\n'
  exit 0
fi
exit 1
FAKEEOF
# Fake uname (-r / -m only; BBR code never calls it otherwise).
cat > "${SANDBOX}/bbr-fakes/uname" <<'FAKEEOF'
#!/usr/bin/env bash
if [[ "$1" == "-r" ]]; then printf '%s\n' "${FAKE_UNAME_R:-6.1.0-18-amd64}"; exit 0; fi
if [[ "$1" == "-m" ]]; then printf 'x86_64\n'; exit 0; fi
exit 1
FAKEEOF
# Fake modinfo (tcp_bbr version only).
cat > "${SANDBOX}/bbr-fakes/modinfo" <<'FAKEEOF'
#!/usr/bin/env bash
if [[ "${FAKE_MODINFO_FAIL:-0}" == "1" ]]; then exit 1; fi
printf 'version: %s\n' "${FAKE_BBR_VERSION:-1}"
exit 0
FAKEEOF
# Fake modprobe (records the call; flips FAKE_BBR_LOADED when asked).
cat > "${SANDBOX}/bbr-fakes/modprobe" <<'FAKEEOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "${FAKE_MODPROBE_LOG:-/tmp/fake-modprobe.log}"
if [[ -n "${FAKE_BBR_LOADED:-}" ]]; then : > "${FAKE_BBR_LOADED}"; fi
exit 0
FAKEEOF
chmod 755 "${SANDBOX}/bbr-fakes/"*
export PATH="${SANDBOX}/bbr-fakes:${PATH}"

# ---- source libs under test ----
# shellcheck disable=SC1091
source "${REPO_ROOT}/lib/common.sh"
# shellcheck disable=SC1091
source "${REPO_ROOT}/lib/download.sh"
# shellcheck disable=SC1091
source "${REPO_ROOT}/lib/backup.sh"
# shellcheck disable=SC1091
source "${REPO_ROOT}/lib/perm.sh"
# shellcheck disable=SC1091
source "${REPO_ROOT}/lib/node.sh"
# shellcheck disable=SC1091
source "${REPO_ROOT}/lib/service.sh"
# shellcheck disable=SC1091
source "${REPO_ROOT}/lib/bbr.sh"

PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

# run_test <name>: runs the test function in a subshell (env changes do
# not leak between tests) and counts the result. A test that returns
# 77 is a SKIP (tool genuinely missing, not a failure); skips are
# reported separately and are never counted as passes.
# strip_ansi: 去掉菜单输出里的 ANSI 颜色码，断言才能匹配纯文本。
strip_ansi() { sed 's/\x1b\[[0-9;]*m//g'; }

run_test() {
    local name="$1" rc
    ( "$name" ); rc=$?
    if [[ "${rc}" -eq 77 ]]; then
        SKIP_COUNT=$((SKIP_COUNT + 1))
        printf 'SKIP: %s\n' "${name}"
    elif [[ "${rc}" -eq 0 ]]; then
        PASS_COUNT=$((PASS_COUNT + 1))
        printf 'PASS: %s\n' "${name}"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        printf 'FAIL: %s\n' "${name}"
    fi
}

# expect_fail <command...>: succeeds only when the command FAILS.
expect_fail() {
    if "$@" >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

# ------------------------------------------------------------ tests ----
t_version() {
    [[ "$(normalize_version "v26.10.21")" == "26.10.21" ]] || return 1
    [[ "$(normalize_version "26.10.21")" == "26.10.21" ]] || return 1
    expect_fail normalize_version "26.10" || return 1
    expect_fail normalize_version "abc" || return 1
    [[ "$(version_cmp "26.10.21" "26.3.27")" == "1" ]] || return 1
    [[ "$(version_cmp "26.10.21" "26.10.21")" == "0" ]] || return 1
    [[ "$(version_cmp "26.3.27" "26.10.21")" == "-1" ]] || return 1
    return 0
}

t_dgst() {
    local d="${SANDBOX}/dgst"
    local f="${d}/file.bin"
    local dg="${d}/file.bin.dgst"
    mkdir -p "${d}"
    printf 'test-content-123' > "${f}"
    {
        printf 'MD5 = %s\n' "$(md5sum "${f}" | cut -d' ' -f1)"
        printf 'SHA1 = %s\n' "$(sha1sum "${f}" | cut -d' ' -f1)"
        printf 'SHA256 = %s\n' "$(sha256sum "${f}" | cut -d' ' -f1)"
        printf 'SHA512 = %s\n' "$(sha512sum "${f}" | cut -d' ' -f1)"
    } > "${dg}"
    verify_dgst "${f}" "${dg}" || return 1
    # Colon spelling is also accepted (official-format tolerance).
    sed 's/ = /: /g' "${dg}" > "${dg}.colon"
    verify_dgst "${f}" "${dg}.colon" || return 1
    # Current official format (real 26.10.21 asset): hyphenated labels
    # with "=" directly after the label ("SHA2-256= <hex>").
    {
        printf 'MD5= %s\n' "$(md5sum "${f}" | cut -d' ' -f1)"
        printf 'SHA1= %s\n' "$(sha1sum "${f}" | cut -d' ' -f1)"
        printf 'SHA2-256= %s\n' "$(sha256sum "${f}" | cut -d' ' -f1)"
        printf 'SHA2-512= %s\n' "$(sha512sum "${f}" | cut -d' ' -f1)"
    } > "${dg}.real"
    verify_dgst "${f}" "${dg}.real" || return 1
    # A missing SHA2-256 line must fail (the hyphenated label is really checked).
    grep -v '^SHA2-256' "${dg}.real" > "${dg}.real.nos256"
    expect_fail verify_dgst "${f}" "${dg}.real.nos256" || return 1
    # Tampered content must fail.
    printf 'tampered' > "${f}"
    expect_fail verify_dgst "${f}" "${dg}" || return 1
    printf 'test-content-123' > "${f}"
    # Missing digest line must fail.
    grep -v '^SHA512' "${dg}" > "${dg}.nol512"
    expect_fail verify_dgst "${f}" "${dg}.nol512" || return 1
    # Missing .dgst file must fail (never warn-and-continue).
    expect_fail verify_dgst "${f}" "${d}/missing.dgst" || return 1
    # Upstream dropped MD5/SHA1 from some .dgst files: their absence must
    # NOT break the install (SHA256/SHA512 stay mandatory).
    grep -vE '^(MD5|SHA1)' "${dg}" > "${dg}.noweak"
    verify_dgst "${f}" "${dg}.noweak" || return 1
    return 0
}

t_node_auto() {
    # --auto node setup asks nothing: with stdin closed, any prompt for
    # the host would fail, so success proves the non-interactive path.
    source "${REPO_ROOT}/install.sh"
    export XRAY_NODE_HOST="203.0.113.1"
    AUTO_INSTALL=1
    node_setup </dev/null || return 1
    grep -q '^host=203.0.113.1$' "${NODE_PARAMS_FILE}" || return 1
    grep -q '^port=443$' "${NODE_PARAMS_FILE}" || return 1
    grep -q '^sni=www.apple.com$' "${NODE_PARAMS_FILE}" || return 1
    grep -q '^dest=www.apple.com:443$' "${NODE_PARAMS_FILE}" || return 1
    grep -q '"dest": "www.apple.com:443"' "${XRAY_CONF}" || return 1
    grep -q '^flow=vision$' "${NODE_PARAMS_FILE}" || return 1
    grep -q '"inbounds"' "${XRAY_CONF}" || return 1
    return 0
}

t_node_sni() {
    # Setup: a node with an old SNI (placeholders only, never real keys).
    source "${REPO_ROOT}/manage.sh"
    local uuid="11111111-2222-4333-8444-555555555555" priv="TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" pub="TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" sid="aabbccdd"
    render_config "${uuid}" "${sid}" "${priv}" "old.example.com" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "${uuid}" "${priv}" "${pub}" "${sid}" "203.0.113.9" "443" "old.example.com" "www.apple.com:443" "vision" || return 1
    # Set to a new domain (auto-confirm in test mode).
    node_set_sni "new.example.com" || return 1
    [[ "$(read_node_param sni)" == "new.example.com" ]] || return 1
    grep -q '"new.example.com"' "${XRAY_CONF}" || return 1
    grep -q '"new.example.com:443"' "${XRAY_CONF}" || return 1
    grep -q '"old.example.com"' "${XRAY_CONF}" && return 1
    [[ "$(read_node_param uuid)" == "${uuid}" ]] || return 1
    [[ "$(read_node_param host)" == "203.0.113.9" ]] || return 1
    [[ "$(read_node_param dest)" == "new.example.com:443" ]] || return 1
    # IP SNI must fail and leave config + params unchanged.
    expect_fail node_set_sni "203.0.113.10" || return 1
    [[ "$(read_node_param sni)" == "new.example.com" ]] || return 1
    grep -q '"new.example.com"' "${XRAY_CONF}" || return 1
    # Empty input defaults to www.apple.com.
    printf '\n' | node_set_sni || return 1
    [[ "$(read_node_param sni)" == "www.apple.com" ]] || return 1
    grep -q '"www.apple.com"' "${XRAY_CONF}" || return 1
    return 0
}

t_archive_xray() {
    # Regression: the old `(^|/)xray$` pattern missed top-level entries
    # (unzip -l puts length/date/time columns before the name), so it
    # rejected real release zips. Official layout: top-level xray.
    # Tool-aware: the fixture is built with zip, but production
    # archive checking uses unzip -l only, so a missing zip is a
    # SKIP (test cannot build its fixture), never a production FAIL.
    if ! command -v zip >/dev/null 2>&1; then
        printf 't_archive_xray: zip not installed, skipping fixture build (production uses unzip -l)\n' >&2
        return 77
    fi
    local d="${SANDBOX}/zips"
    mkdir -p "${d}/top" "${d}/nested/bin" "${d}/none" "${d}/fake"
    printf 'x' > "${d}/top/xray"
    printf 'x' > "${d}/top/geosite.dat"
    printf 'x' > "${d}/top/geoip.dat"
    (cd "${d}/top" && zip -q "${d}/top.zip" xray geosite.dat geoip.dat) || return 1
    archive_has_xray "${d}/top.zip" || return 1
    printf 'x' > "${d}/nested/bin/xray"
    (cd "${d}/nested" && zip -q "${d}/nested.zip" bin/xray) || return 1
    archive_has_xray "${d}/nested.zip" || return 1
    printf 'x' > "${d}/none/geosite.dat"
    printf 'x' > "${d}/none/geoip.dat"
    (cd "${d}/none" && zip -q "${d}/none.zip" geosite.dat geoip.dat) || return 1
    expect_fail archive_has_xray "${d}/none.zip" || return 1
    printf 'x' > "${d}/fake/notxray"
    printf 'x' > "${d}/fake/xray2"
    (cd "${d}/fake" && zip -q "${d}/fake.zip" notxray xray2) || return 1
    expect_fail archive_has_xray "${d}/fake.zip" || return 1
    return 0
}

t_keypair_formats() {
    # gen_keypair must parse both the new format (PrivateKey /
    # Password (PublicKey), no spaces, verified on real 26.10.21) and
    # the old spaced format (Private key / Public key).
    local d="${SANDBOX}/keypairs" save_bin="${XRAY_BIN}" out
    mkdir -p "${d}"
    cat > "${d}/xray-new" <<'EOF'
#!/usr/bin/env bash
echo "PrivateKey: NEW-PRIV-AAAA"
echo "Password (PublicKey): NEW-PUB-AAAA"
echo "Hash32: NEW-HASH-AAAA"
EOF
    cat > "${d}/xray-old" <<'EOF'
#!/usr/bin/env bash
echo "Private key: OLD-PRIV-AAAA"
echo "Public key: OLD-PUB-AAAA"
EOF
    chmod 755 "${d}/xray-new" "${d}/xray-old"
    XRAY_BIN="${d}/xray-new"
    out="$(gen_keypair)" || return 1
    [[ "${out}" == "NEW-PRIV-AAAA NEW-PUB-AAAA" ]] || return 1
    XRAY_BIN="${d}/xray-old"
    out="$(gen_keypair)" || return 1
    [[ "${out}" == "OLD-PRIV-AAAA OLD-PUB-AAAA" ]] || return 1
    XRAY_BIN="${save_bin}"
    return 0
}

t_env_check_debian12() {
    # Debian 12 pre-check (2026-11-02, main-chat confirmed scope):
    # Debian 12 passes; Debian 11 / Ubuntu fail; 443 occupied by a
    # non-xray service fails, occupied by an active xray passes;
    # BBR is report-only (effective / not effective never fails the
    # check). Network check is skipped in test mode by design, and
    # apt is never run in test mode. State touched here is restored
    # at the end so later tests (notably t_install_completion, which
    # relies on the leftover active service state) are unaffected.
    source "${REPO_ROOT}/install.sh"
    local ok=1 out
    local save_os="${ENV_OS_RELEASE}" save_ports="${XRAY_TEST_LISTEN_PORTS:-}" save_state="${XRAY_TEST_SERVICE_STATE:-inactive}"
    local save_sysctl="" save_sysctl_exists=0 save_modver=""
    if [[ -f "${FAKE_SYSCTL_STATE}" ]]; then save_sysctl_exists=1; save_sysctl="$(cat "${FAKE_SYSCTL_STATE}")"; fi
    if [[ -f "${BBR_MODULE_VERSION_FILE}" ]]; then save_modver="$(cat "${BBR_MODULE_VERSION_FILE}")"; fi
    local test_os="${SANDBOX}/env-test-os-release"
    printf 'ID=debian\nVERSION_ID="12"\n' > "${test_os}"
    export ENV_OS_RELEASE="${test_os}"
    export XRAY_TEST_LISTEN_PORTS="" XRAY_TEST_SERVICE_STATE=inactive
    printf 'congestion=bbr\nqdisc=fq\n' > "${FAKE_SYSCTL_STATE}"
    printf '3' > "${BBR_MODULE_VERSION_FILE}"
    out="$(env_check 2>&1)" || ok=0
    printf '%s' "${out}" | grep -q "BBR+FQ effective" || ok=0
    printf '%s' "${out}" | grep -q "port 443 free" || ok=0
    export XRAY_TEST_LISTEN_PORTS="443"
    if env_check >/dev/null 2>&1; then ok=0; fi
    export XRAY_TEST_SERVICE_STATE=active
    out="$(env_check 2>&1)" || ok=0
    printf '%s' "${out}" | grep -q "reinstall/upgrade path" || ok=0
    export XRAY_TEST_SERVICE_STATE=inactive XRAY_TEST_LISTEN_PORTS=""
    printf 'congestion=cubic\nqdisc=fq_codel\n' > "${FAKE_SYSCTL_STATE}"
    printf '1' > "${BBR_MODULE_VERSION_FILE}"
    out="$(env_check 2>&1)" || ok=0
    printf '%s' "${out}" | grep -q "BBR+FQ not effective" || ok=0
    printf 'ID=debian\nVERSION_ID="11"\n' > "${test_os}"
    if env_check >/dev/null 2>&1; then ok=0; fi
    printf 'ID=ubuntu\nVERSION_ID="24.04"\n' > "${test_os}"
    if env_check >/dev/null 2>&1; then ok=0; fi
    # Restore.
    export ENV_OS_RELEASE="${save_os}" XRAY_TEST_LISTEN_PORTS="${save_ports}" XRAY_TEST_SERVICE_STATE="${save_state}"
    if [[ "${save_sysctl_exists}" -eq 1 ]]; then printf '%s' "${save_sysctl}" > "${FAKE_SYSCTL_STATE}"; else rm -f "${FAKE_SYSCTL_STATE}"; fi
    printf '%s' "${save_modver}" > "${BBR_MODULE_VERSION_FILE}"
    [[ "${ok}" -eq 1 ]]
}

t_install_completion() {
    # install.sh on an already-installed machine with the installer's
    # empty placeholder config ({}) must COMPLETE node setup, not
    # silently preserve the placeholder. Regression: the 26.10.21
    # partial install left a {} config and no node.
    # Sandbox isolation (explicit): this path calls main, which
    # installs the logrotate config; it must land in the sandbox.
    export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
    mkdir -p "${LOGROTATE_DIR}"
    source "${REPO_ROOT}/install.sh"
    export XRAY_NODE_HOST="203.0.113.2"
    printf '{}' > "${XRAY_CONF}"
    # Partial-install completion now verifies listening after restart;
    # simulate a listening service in test mode. The Debian 12
    # pre-check treats 443 + active xray as the reinstall/upgrade
    # path, so the service state must be active here, not just the
    # port list.
    export XRAY_TEST_LISTEN_PORTS="443" XRAY_TEST_SERVICE_STATE=active
    local out
    out="$(main --auto 2>&1)" || { printf '%s\n' "${out}"; return 1; }
    grep -q '"inbounds"' "${XRAY_CONF}" || return 1
    grep -q '^host=203.0.113.2$' "${NODE_PARAMS_FILE}" || return 1
    grep -q '^port=443$' "${NODE_PARAMS_FILE}" || return 1
    grep -q '安装已完成' <<< "${out}" || return 1
    grep -q 'vless://' <<< "${out}" || return 1
    return 0
}

t_urlencode() {
    [[ "$(url_encode "hello world")" == "hello%20world" ]] || return 1
    [[ "$(url_encode "中文")" == "%E4%B8%AD%E6%96%87" ]] || return 1
    [[ "$(url_encode "a/b?c=d&e")" == "a%2Fb%3Fc%3Dd%26e" ]] || return 1
    [[ "$(url_encode "abc-._~123")" == "abc-._~123" ]] || return 1
    # Locale-independence (regression for the en_US.UTF-8 bug, where
    # the old character-indexing version produced %E4B8AD): the same
    # input must encode identically in a byte locale and in UTF-8
    # locales. C.utf8 is used because it is a real multibyte UTF-8
    # locale even on machines without en_US.UTF-8 installed.
    [[ "$(LC_ALL=C url_encode "中文")" == "%E4%B8%AD%E6%96%87" ]] || return 1
    [[ "$(LC_ALL=C.utf8 url_encode "中文")" == "%E4%B8%AD%E6%96%87" ]] || return 1
    [[ "$(LC_ALL=C.utf8 url_encode "a b 中")" == "a%20b%20%E4%B8%AD" ]] || return 1
    if locale -a 2>/dev/null | grep -qx "en_US.UTF-8"; then
        [[ "$(LC_ALL=en_US.UTF-8 url_encode "中文")" == "%E4%B8%AD%E6%96%87" ]] || return 1
    fi
    return 0
}

t_config_render() {
    local d="${SANDBOX}/render"
    local v="${d}/vision.json"
    local n="${d}/novision.json"
    mkdir -p "${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${v}" || return 1
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "none" "www.apple.com:443" "${n}" || return 1
    grep -q 'xtls-rprx-vision' "${v}" || return 1
    grep -q '"port": 443' "${v}" || return 1
    grep -q '"security": "reality"' "${v}" || return 1
    if grep -q 'xtls-rprx-vision' "${n}"; then return 1; fi
    grep -q '"decryption": "none"' "${v}" || return 1
    # Multiline array extraction (the old single-line-grep bug).
    cat > "${d}/multi.json" <<'JSONEOF'
{
  "streamSettings": {
    "realitySettings": {
      "serverNames": [
        "sni-a.example",
        "sni-b.example"
      ],
      "shortIds": [
        "abcd1234",
        "ef567890"
      ],
      "empty": []
    }
  }
}
JSONEOF
    local names
    names="$(json_array_values "${d}/multi.json" "serverNames")"
    [[ "${names}" == $'sni-a.example\nsni-b.example' ]] || return 1
    local sids
    sids="$(json_array_values "${d}/multi.json" "shortIds")"
    [[ "${sids}" == $'abcd1234\nef567890' ]] || return 1
    [[ -z "$(json_array_values "${d}/multi.json" "empty")" ]] || return 1
    # Bare-domain dest must fail (Reality requires host:port).
    if render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com" "${d}/bad.json"; then return 1; fi
    return 0
}

t_share_link() {
    local link nov
    link="$(build_share_link "PLACEHOLDER-UUID" "example.com" "443" "vision" \
        "sni.example" "PLACEHOLDER-PUBLIC-KEY" "PLACEHOLDER-SID" "test-node")"
    case "${link}" in
        vless://PLACEHOLDER-UUID@example.com:443'?'*) ;;
        *) return 1 ;;
    esac
    case "${link}" in
        *'flow=xtls-rprx-vision'*'security=reality'*'sni=sni.example'*'type=tcp'*) ;;
        *) return 1 ;;
    esac
    case "${link}" in
        *'PLACEHOLDER-PRIVATE-KEY'*) return 1 ;;
    esac
    nov="$(build_share_link "PLACEHOLDER-UUID" "example.com" "443" "none" \
        "sni.example" "PLACEHOLDER-PUBLIC-KEY" "PLACEHOLDER-SID" "test-node")"
    case "${nov}" in
        *'flow='*) return 1 ;;
    esac
    return 0
}

t_backup() {
    local d="${SANDBOX}/backup-case"
    mkdir -p "${d}"
    local old_parent="${SNAPSHOT_PARENT}"
    SNAPSHOT_PARENT="${d}"
    # Fake installed state for the snapshot.
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    local snap
    snap="$(snapshot_create)" || return 1
    [[ -d "${snap}" ]] || return 1
    [[ -f "${snap}/xray.bin" && -f "${snap}/config.json" && -f "${snap}/meta.txt" ]] || return 1
    grep -q '^version=' "${snap}/meta.txt" || return 1
    grep -q '^created=' "${snap}/meta.txt" || return 1
    grep -q '^binary_sha256=' "${snap}/meta.txt" || return 1
    # Retain-3: create 4 more snapshots rapidly (collision suffixes keep
    # them distinct); only the newest 3 may remain.
    local i
    for i in 1 2 3 4; do
        snapshot_create >/dev/null || return 1
    done
    local count
    count="$(snapshot_list | wc -l)"
    [[ "${count}" -eq 3 ]] || return 1
    SNAPSHOT_PARENT="${old_parent}"
    return 0
}

t_launcher() {
    local src="${SANDBOX}/src"
    mkdir -p "${src}/lib"
    printf '#!/usr/bin/env bash\n# fake manage\n' > "${src}/manage.sh"
    printf '#!/usr/bin/env bash\n# fake lib\n' > "${src}/lib/common.sh"
    printf '#!/usr/bin/env bash\n# fake diag\n' > "${src}/diagnose.sh"
    printf '26.10.21\n' > "${src}/VERSION"
    local target="${src}/manage.sh"
    local link="${LAUNCHER_DIR}/DSH"
    local persist="${TOOL_INSTALL_DIR}/manage.sh"
    rm -f -- "${link}"
    install_launcher "${target}" || return 1
    # Persistent copy exists with matching content and is executable.
    [[ -f "${persist}" ]] || return 1
    [[ -x "${persist}" ]] || return 1
    [[ "$(cat "${persist}")" == "$(cat "${target}")" ]] || return 1
    [[ -f "${TOOL_INSTALL_DIR}/lib/common.sh" ]] || return 1
    [[ -f "${TOOL_INSTALL_DIR}/diagnose.sh" ]] || return 1
    [[ -f "${TOOL_INSTALL_DIR}/VERSION" ]] || return 1
    # Symlink points at the persistent copy, not the source.
    [[ -L "${link}" && "$(readlink "${link}")" == "${persist}" ]] || return 1
    # Idempotent, and refreshes the persistent copy from a newer source.
    printf '#!/usr/bin/env bash\n# fake manage v2\n' > "${target}"
    install_launcher "${target}" || return 1
    [[ "$(cat "${persist}")" == "$(cat "${target}")" ]] || return 1
    [[ "$(readlink "${link}")" == "${persist}" ]] || return 1
    # Repoint when the link points elsewhere (e.g. an old /tmp download).
    ln -sfn "/tmp/xrm/manage.sh" "${link}"
    install_launcher "${target}" || return 1
    [[ "$(readlink "${link}")" == "${persist}" ]] || return 1
    # Refuse to overwrite a regular file.
    rm -f -- "${link}"
    printf 'keep me\n' > "${link}"
    expect_fail install_launcher "${target}" || return 1
    [[ "$(cat "${link}")" == "keep me" ]] || return 1
    rm -f -- "${link}"
    return 0
}

t_menu_smoke() {
    local out rc
    out="$(printf '0\n' | bash "${REPO_ROOT}/manage.sh" menu 2>&1 | strip_ansi)"
    rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "D S H" || return 1
    printf '%s' "${out}" | grep -q "Reality · Hysteria2" || return 1
    printf '%s' "${out}" | grep -q "通用链接" || return 1
    # HY2 add-on (v5): six items live in the same menu.
    printf '%s' "${out}" | grep -q "13 安装/升级" || return 1
    printf '%s' "${out}" | grep -q "18 轮换证书" || return 1
    printf '%s' "${out}" | grep -q "19 一键体检" || return 1
    printf '%s' "${out}" | grep -q "20 自定义伪装域名" || return 1
    printf '%s' "${out}" | grep -q "回滚快照" || return 1
    printf '%s' "${out}" | grep -q "BBR+FQ" || return 1
    printf '%s' "${out}" | grep -q "请选择 \[0-22\]" || return 1
    # Menu 1 changed (2026-11-03, main-chat approved): 系统安全, not outbound test.
    printf '%s' "${out}" | grep -q "认证方式" || return 1
    printf '%s' "${out}" | grep -q "运维" || return 1
    printf '%s' "${out}" | grep -q "安装指定版本核心" && return 1 || true
    printf '%s' "${out}" | grep -q "家宽代理" || return 1
    printf '%s' "${out}" | grep -q "退出" || return 1
    bash "${REPO_ROOT}/manage.sh" help >/dev/null 2>&1 || return 1
    bash "${REPO_ROOT}/install.sh" --help >/dev/null 2>&1 || return 1
    return 0
}

t_diagnose_nocore() {
    local out rc
    export XRAY_BIN="/nonexistent/xray"
    export XRAY_CONF_DIR="/nonexistent/etc"
    export XRAY_CONF="/nonexistent/etc/config.json"
    out="$(bash "${REPO_ROOT}/diagnose.sh" 2>&1)"
    rc=$?
    [[ "${rc}" -eq 1 ]] || return 1
    printf '%s' "${out}" | grep -q "FAIL" || return 1
    printf '%s' "${out}" | grep -q "Summary:" || return 1
    return 0
}

t_diagnose_mocked() {
    export XRAY_TEST_SERVICE_STATE=active
    export XRAY_TEST_SERVICE_ENABLED=enabled
    export XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    migrate_permissions || return 1
    local out rc
    out="$(bash "${REPO_ROOT}/diagnose.sh" 2>&1)"
    rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "Result: OK" || return 1
    return 0
}

t_upgrade_rollback() {
    # Test-double: skip the real network download.
    download_core() {
        local destdir="$3" fakezip
        fakezip="${destdir}/Xray-linux-64.zip"
        printf 'fake-zip' > "${fakezip}"
        printf 'fake-dgst' > "${fakezip}.dgst"
        printf '%s' "${fakezip}"
    }
    export FAKE_TARGET_VERSION="26.10.21"
    # A real node has params (the port is needed to verify a rollback).
    export XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.9" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    [[ "$(current_version)" == "26.3.27" ]] || return 1
    local before
    before="$(snapshot_list | wc -l)"
    # Same-version install is a no-op and takes no snapshot.
    upgrade_core "26.3.27" "${SANDBOX}/fake-installer.sh" || return 1
    [[ "$(snapshot_list | wc -l)" -eq "${before}" ]] || return 1
    # Upgrade 26.3.27 -> 26.10.21.
    upgrade_core "26.10.21" "${SANDBOX}/fake-installer.sh" || return 1
    [[ "$(current_version)" == "26.10.21" ]] || return 1
    grep -q "stop" "${XRAY_TEST_LOG}" || return 1
    grep -q "restart" "${XRAY_TEST_LOG}" || return 1
    # Rollback to the upgrade snapshot.
    rollback_core || return 1
    [[ "$(current_version)" == "26.3.27" ]] || return 1
    # Post-rollback re-upgrade works.
    upgrade_core "26.10.21" "${SANDBOX}/fake-installer.sh" || return 1
    [[ "$(current_version)" == "26.10.21" ]] || return 1
    return 0
}

t_perm() {
    mkdir -p "${XRAY_CONF_DIR}" "${XRAY_LOG_DIR}"
    printf '{}' > "${XRAY_CONF}"
    chmod 755 "${XRAY_CONF_DIR}"
    chmod 666 "${XRAY_CONF}"
    chmod 755 "${XRAY_LOG_DIR}"
    printf 'stray' > "${XRAY_CONF_DIR}/stray.txt"
    chmod 644 "${XRAY_CONF_DIR}/stray.txt"
    # A log file with wrong mode (e.g. left by a root-run config test).
    printf 'log' > "${XRAY_LOG_DIR}/access.log"
    chmod 644 "${XRAY_LOG_DIR}/access.log"
    # Validation must fail while modes are wrong / stray file is readable.
    expect_fail validate_permissions || return 1
    migrate_permissions || return 1
    [[ "$(stat -c '%a' "${XRAY_CONF_DIR}")" == "750" ]] || return 1
    [[ "$(stat -c '%a' "${XRAY_CONF}")" == "640" ]] || return 1
    [[ "$(stat -c '%a' "${XRAY_LOG_DIR}")" == "700" ]] || return 1
    [[ "$(stat -c '%a' "${XRAY_LOG_DIR}/access.log")" == "600" ]] || return 1
    # Removing the stray readable file makes validation pass.
    rm -f "${XRAY_CONF_DIR}/stray.txt"
    validate_permissions >/dev/null || return 1
    return 0
}

t_service_display_state() {
    export XRAY_TEST_SERVICE_STATE=active
    export XRAY_TEST_LISTEN_PORTS="443"
    [[ "$(service_display_state 443)" == "active" ]] || return 1
    export XRAY_TEST_LISTEN_PORTS=""
    [[ "$(service_display_state 443)" == "active (no listener)" ]] || return 1
    export XRAY_TEST_SERVICE_STATE=inactive
    export XRAY_TEST_LISTEN_PORTS="443"
    [[ "$(service_display_state 443)" == "inactive" ]] || return 1
    export XRAY_TEST_SERVICE_STATE=active
    [[ "$(service_display_state)" == "active" ]] || return 1
    return 0
}

t_install_repair() {
    # Sandbox isolation (explicit): handle_already_installed installs
    # the logrotate config; it must land in the sandbox.
    export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
    mkdir -p "${LOGROTATE_DIR}"
    source "${REPO_ROOT}/install.sh"
    export AUTO_INSTALL=1
    export REPAIR_INSTALL=1
    export XRAY_TEST_LISTEN_PORTS="443"
    : > "${XRAY_TEST_LOG}"
    # Fake installed state: invalid config (bare dest) + complete params (bare dest).
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    sed -i 's/www.apple.com:443/www.apple.com/' "${XRAY_CONF}" || return 1
    grep -q '"dest": "www.apple.com"' "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" "203.0.113.1" "443" "www.apple.com" "www.apple.com" "vision" || return 1
    handle_already_installed || return 1
    grep -q '"dest": "www.apple.com:443"' "${XRAY_CONF}" || return 1
    grep -q '^dest=www.apple.com:443$' "${NODE_PARAMS_FILE}" || return 1
    [[ -L "${LAUNCHER_DIR}/DSH" ]] || return 1
    [[ "$(readlink "${LAUNCHER_DIR}/DSH")" == "${TOOL_INSTALL_DIR}/manage.sh" ]] || return 1
    grep -q "systemctl restart xray" "${XRAY_TEST_LOG}" || return 1
    # The pre-repair snapshot (bare dest) must still exist, and the
    # post-repair verified config must be the known-good snapshot.
    local snap pre="" known
    for snap in $(snapshot_list); do
        if grep -q '"dest": "www.apple.com"' "${snap}/config.json" 2>/dev/null; then
            pre="${snap}"
        fi
    done
    [[ -n "${pre}" ]] || return 1
    [[ -f "${pre}/node.params" ]] || return 1
    known="$(snapshot_known_good)" || return 1
    [[ -n "${known}" ]] || return 1
    grep -q '"dest": "www.apple.com:443"' "${known}/config.json" || return 1
    return 0
}

t_install_repair_fail() {
    # Sandbox isolation (explicit): handle_already_installed installs
    # the logrotate config before the repair fails; it must land in
    # the sandbox even on this failure path.
    export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
    mkdir -p "${LOGROTATE_DIR}"
    source "${REPO_ROOT}/install.sh"
    export AUTO_INSTALL=1
    export XRAY_TEST_LISTEN_PORTS="443"
    : > "${XRAY_TEST_LOG}"
    # Invalid config (bare dest) + INCOMPLETE params (empty private key):
    # repair cannot safely re-render, so it must fail without touching files,
    # but the launcher must still be installed.
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    sed -i 's/www.apple.com:443/www.apple.com/' "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "" "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" "203.0.113.1" "443" "www.apple.com" "www.apple.com" "vision" || return 1
    expect_fail handle_already_installed || return 1
    [[ -L "${LAUNCHER_DIR}/DSH" ]] || return 1
    grep -q '"dest": "www.apple.com"' "${XRAY_CONF}" || return 1
    return 0
}

t_install_auto_no_repair() {
    # --auto alone must NEVER repair: invalid config + AUTO_INSTALL=1
    # without REPAIR_INSTALL=1 must fail without touching the config.
    export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
    mkdir -p "${LOGROTATE_DIR}"
    source "${REPO_ROOT}/install.sh"
    export AUTO_INSTALL=1
    unset REPAIR_INSTALL
    export XRAY_TEST_LISTEN_PORTS="443"
    : > "${XRAY_TEST_LOG}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    sed -i 's/www.apple.com:443/www.apple.com/' "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" "203.0.113.1" "443" "www.apple.com" "www.apple.com" "vision" || return 1
    expect_fail handle_already_installed || return 1
    grep -q '"dest": "www.apple.com"' "${XRAY_CONF}" || return 1
    return 0
}


t_verify_listening() {
    export XRAY_TEST_LISTEN_PORTS="443"
    verify_listening 443 || return 1
    export XRAY_TEST_LISTEN_PORTS=""
    expect_fail verify_listening 443 || return 1
    export XRAY_TEST_LISTEN_PORTS="22 443"
    verify_listening 443 || return 1
    verify_listening "" || return 1
    expect_fail verify_listening 80 || return 1
    return 0
}

t_wait_for_listening() {
    export XRAY_TEST_LISTEN_PORTS="443"
    wait_for_listening 443 || return 1
    export XRAY_TEST_LISTEN_PORTS=""
    expect_fail wait_for_listening 443 || return 1
    wait_for_listening "" || return 1
    return 0
}

# ------------------------------------------------------------ BBR ----
# bbr_test_setup: reset the shared fake BBR state to stock Debian defaults
# (module v1, Cubic + fq_codel, no DSH sysctl file).
bbr_test_setup() {
    printf 'congestion=cubic\nqdisc=fq_codel\n' > "${FAKE_SYSCTL_STATE}"
    printf 'fq_codel\n' > "${FAKE_TC_STATE}"
    rm -f -- "${BBR_SYSCTL_FILE}" "${BBR_LEGACY_SYSCTL_FILE}" "${BBR_LEGACY_ONESHOT_UNIT}"
    rm -rf -- "${BBR_BACKUP_DIR}"
    mkdir -p "${BBR_BACKUP_DIR}"
    export FAKE_BBR_VERSION=1
    export FAKE_BBR_AVAILABLE=1
    export FAKE_UNAME_R="6.1.0-18-amd64"
    export FAKE_TC_FAIL=0
    export FAKE_MODINFO_FAIL=0
    export FAKE_MODPROBE_LOG="${SANDBOX}/fake-modprobe.log"
    rm -f -- "${FAKE_MODPROBE_LOG}" "${SANDBOX}/tcp_bbr.loaded"
    unset FAKE_BBR_LOADED
    return 0
}

t_bbr_module_version_blank() {
    local blank_dir="${SANDBOX}/blank-fakes" out
    mkdir -p "${blank_dir}" || return 1
    cat > "${blank_dir}/modinfo" <<'FAKEEOF'
#!/usr/bin/env bash
printf 'filename: /lib/modules/fake/tcp_bbr.ko\nlicense: GPL\n'
exit 0
FAKEEOF
    chmod 755 "${blank_dir}/modinfo" || return 1
    export PATH="${blank_dir}:${PATH}"
    [[ "$(bbr_module_version)" == "1" ]] || return 1
    out="$(bbr_version 2>&1)" || return 1
    printf '%s' "${out}" | grep -q "tcp_bbr version: 1" || return 1
    return 0
}

t_bbr_official_version_status() {
    local out
    bbr_test_setup || return 1
    out="$(bbr_version 2>&1)" || return 1
    printf '%s' "${out}" | grep -q "running kernel : 6.1.0-18-amd64" || return 1
    printf '%s' "${out}" | grep -q "tcp_bbr version: 1" || return 1
    printf '%s' "${out}" | grep -q "congestion     : cubic" || return 1
    printf '%s' "${out}" | grep -q "DSH sysctl     : (absent)" || return 1
    expect_fail bbr_status || return 1
    bbr_enable >/dev/null 2>&1 || return 1
    out="$(bbr_status 2>&1)" || return 1
    printf '%s' "${out}" | grep -q "effective" || return 1
    printf '%s' "${out}" | grep -q "official BBRv1" || return 1
    return 0
}

t_bbr_enable_status() {
    bbr_test_setup || return 1
    bbr_enable >/dev/null 2>&1 || return 1
    [[ -f "${BBR_SYSCTL_FILE}" ]] || return 1
    [[ "$(bbr_congestion)" == "bbr" ]] || return 1
    [[ "$(bbr_qdisc)" == "fq" ]] || return 1
    [[ "$(cat "${FAKE_TC_STATE}")" == "fq" ]] || return 1
    grep -q 'tcp_congestion_control=bbr' "${BBR_SYSCTL_FILE}" || return 1
    bbr_status >/dev/null 2>&1 || return 1
    # Idempotent: a second enable must not fail or duplicate work.
    bbr_enable >/dev/null 2>&1 || return 1
    return 0
}

t_bbr_rollback_on_tc_failure() {
    bbr_test_setup || return 1
    export FAKE_TC_FAIL=1
    expect_fail bbr_enable || return 1
    [[ ! -f "${BBR_SYSCTL_FILE}" ]] || return 1
    [[ "$(bbr_congestion)" == "cubic" ]] || return 1
    [[ "$(bbr_qdisc)" == "fq_codel" ]] || return 1
    [[ "$(cat "${FAKE_TC_STATE}")" == "fq_codel" ]] || return 1
    return 0
}

t_bbr_legacy_migration() {
    bbr_test_setup || return 1
    printf 'net.ipv4.tcp_congestion_control=bbr\nnet.core.default_qdisc=fq\n' > "${BBR_LEGACY_SYSCTL_FILE}"
    bbr_enable >/dev/null 2>&1 || return 1
    [[ -f "${BBR_SYSCTL_FILE}" ]] || return 1
    [[ ! -f "${BBR_LEGACY_SYSCTL_FILE}" ]] || return 1
    bbr_status >/dev/null 2>&1 || return 1
    return 0
}

t_bbr_clear_resets_runtime() {
    bbr_test_setup || return 1
    bbr_enable >/dev/null 2>&1 || return 1
    bbr_clear >/dev/null 2>&1 || return 1
    [[ ! -f "${BBR_SYSCTL_FILE}" ]] || return 1
    [[ ! -f "${BBR_LEGACY_SYSCTL_FILE}" ]] || return 1
    [[ "$(bbr_congestion)" == "cubic" ]] || return 1
    [[ "$(bbr_qdisc)" == "fq_codel" ]] || return 1
    [[ "$(cat "${FAKE_TC_STATE}")" == "fq_codel" ]] || return 1
    return 0
}

t_bbr_supported_fail_closed() {
    bbr_test_setup || return 1
    export FAKE_BBR_AVAILABLE=0
    expect_fail bbr_enable || return 1
    [[ ! -f "${BBR_SYSCTL_FILE}" ]] || return 1
    return 0
}

t_bbr_autoload_module() {
    bbr_test_setup || return 1
    # Fresh Debian: tcp_bbr exists as a module but is not loaded yet.
    export FAKE_BBR_AVAILABLE=0
    export FAKE_BBR_LOADED="${SANDBOX}/tcp_bbr.loaded"
    rm -f -- "${FAKE_BBR_LOADED}"
    bbr_enable >/dev/null 2>&1 || return 1
    [[ "$(cat "${FAKE_MODPROBE_LOG}" 2>/dev/null)" == "tcp_bbr" ]] || return 1
    [[ -f "${FAKE_BBR_LOADED}" ]] || return 1
    [[ "$(bbr_congestion)" == "bbr" ]] || return 1
    bbr_status >/dev/null 2>&1 || return 1
    return 0
}

t_bbr_menu_smoke() {
    local out
    bbr_test_setup || return 1
    out="$(printf '12\n\n0\n' | bash "${REPO_ROOT}/manage.sh" menu 2>&1 | strip_ansi)"
    printf '%s' "${out}" | grep -q "BBR+FQ" || return 1
    printf '%s' "${out}" | grep -q "自定义伪装域名" || return 1
    printf '%s' "${out}" | grep -q "BBR+FQ enabled" || return 1
    printf '%s' "${out}" | grep -q "请选择 \[0-22\]" || return 1
    bash "${REPO_ROOT}/manage.sh" bbr version >/dev/null 2>&1 || return 1
    bash "${REPO_ROOT}/manage.sh" bbr status >/dev/null 2>&1 || return 1
    expect_fail bash "${REPO_ROOT}/manage.sh" bbr bbr3 || return 1
    expect_fail bash "${REPO_ROOT}/manage.sh" bbr badcmd || return 1
    return 0
}

t_hy2_sni_validation() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/hy2.sh"
    hy2_validate_sni "www.apple.com" || return 1
    hy2_validate_sni "a-b.example.co" || return 1
    expect_fail hy2_validate_sni "http://www.apple.com" || return 1
    expect_fail hy2_validate_sni "www.apple.com:443" || return 1
    expect_fail hy2_validate_sni "192.168.1.10" || return 1
    expect_fail hy2_validate_sni "localhost" || return 1
    expect_fail hy2_validate_sni "a..b" || return 1
    return 0
}

t_hy2_masquerade_url() {
    local f="${SANDBOX}/hy2-masquerade.yaml" out
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/hy2.sh"
    [[ "${HY2_MASQUERADE_URL}" == "https://www.apple.com" ]] || return 1
    cat > "${f}" <<'EOF'
listen: :443
masquerade:
  type: proxy
  proxy:
    url: https://www.example.com/path
    rewriteHost: true
EOF
    export HY2_CONF="${f}"
    out="$(hy2_masquerade_url)" || return 1
    [[ "${out}" == "https://www.example.com/path" ]] || return 1
    hy2_validate_masquerade_url "${out}" || return 1
    hy2_validate_masquerade_url "https://www.apple.com" || return 1
    expect_fail hy2_validate_masquerade_url "http://example.com" || return 1
    expect_fail hy2_validate_masquerade_url "https://127.0.0.1/" || return 1
    expect_fail hy2_validate_masquerade_url "https://10.0.0.1/" || return 1
    expect_fail hy2_validate_masquerade_url "https://user:pass@example.com/" || return 1
    return 0
}


# ---- Phase 1-3 optimisation tests (original code, sandbox only) ----
# NOTE: workflow/CI file intentionally removed (2026-10-30, user decision):
# no .github/workflows/test.yml, no t_ci_workflow test. CI is not a core
# file; regressions are caught by running tests/run_tests.sh manually.

t_menu_install_upgrade() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    # Core is present (fake binary), so option 1 must refuse, not upgrade.
    expect_fail cmd_install || return 1
    # Half-installed hint: if the config is not built yet, re-running
    # the one-click install builds it; option 4 upgrade does not.
    local out
    out="$(cmd_install 2>&1)" || true
    printf '%s' "${out}" | grep -q "请重跑一键安装补建" || return 1
    # Menu wording: menu 1 changed (2026-11-03, main-chat approved name 更改认证方式);
    # direct `lisa install` command is kept as a fallback, menu must not show install as 1.
    grep -q "认证方式" "${REPO_ROOT}/manage.sh" || return 1
    grep -q "去程线路测试" "${REPO_ROOT}/manage.sh" && return 1 || true
    grep -q "cmd_outbound_test" "${REPO_ROOT}/manage.sh" && return 1 || true
    grep -q "安装指定版本核心（未装时用）" "${REPO_ROOT}/manage.sh" && return 1 || true
    grep -q "升级核心" "${REPO_ROOT}/manage.sh" || return 1
    grep -q "请选择" "${REPO_ROOT}/manage.sh" || return 1
    grep -q "0-22" "${REPO_ROOT}/manage.sh" || return 1
    grep -q "通用链接" "${REPO_ROOT}/manage.sh" || return 1
    grep -q "安装/升级" "${REPO_ROOT}/manage.sh" || return 1
    grep -q "BBR+FQ" "${REPO_ROOT}/manage.sh" || return 1
    grep -q "自定义伪装域名" "${REPO_ROOT}/manage.sh" || return 1
    return 0
}

t_banner_top_align() {
    local out
    out="$(printf '0
' | bash "${REPO_ROOT}/manage.sh" menu 2>&1 | strip_ansi)"
    printf '%s' "${out}" | grep -q 'Reality · Hysteria2' || return 1
    printf '%s' "${out}" | grep -q '▄' || return 1
    printf '%s' "${out}" | grep -qE '运行中|已停止' || return 1
}

t_menu_auth_test() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    local tmpdir auth_keys sshd_config sshd_dir out
    tmpdir="$(mktemp -d)" || return 1
    auth_keys="${tmpdir}/authorized_keys"
    sshd_config="${tmpdir}/sshd_config"
    sshd_dir="${tmpdir}/sshd_config.d"
    mkdir -p "${sshd_dir}"
    printf 'PasswordAuthentication yes\nPubkeyAuthentication yes\n' > "${sshd_config}"
    printf '# drop-in\nPasswordAuthentication yes\n' > "${sshd_dir}/00-test.conf"
    # Valid pubkey, auto-confirm, test mode: must append, set perms, close (simulated).
    out="$(XRAY_TEST_MODE=1 XRAY_TEST_AUTO_CONFIRM=1 XRAY_TEST_AUTH_KEYS="${auth_keys}" XRAY_TEST_SSHD_CONFIG="${sshd_config}" XRAY_TEST_SSHD_DIR="${sshd_dir}" cmd_auth "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test-comment" 2>&1)" || { rm -rf "${tmpdir}"; return 1; }
    printf '%s' "${out}" | grep -q "test-comment" || { rm -rf "${tmpdir}"; return 1; }
    printf '%s' "${out}" | grep -q "更改完成" || { rm -rf "${tmpdir}"; return 1; }
    grep -q "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" "${auth_keys}" || { rm -rf "${tmpdir}"; return 1; }
    # Key material must NOT be printed in output (only comment).
    printf '%s' "${out}" | grep -q "AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" && { rm -rf "${tmpdir}"; return 1; } || true
    # Private key must be rejected, nothing appended.
    out="$(XRAY_TEST_MODE=1 XRAY_TEST_AUTO_CONFIRM=1 XRAY_TEST_AUTH_KEYS="${auth_keys}" XRAY_TEST_SSHD_CONFIG="${sshd_config}" XRAY_TEST_SSHD_DIR="${sshd_dir}" cmd_auth "-----BEGIN OPENSSH PRIVATE KEY-----" 2>&1)" && { rm -rf "${tmpdir}"; return 1; } || true
    printf '%s' "${out}" | grep -q "私钥" || { rm -rf "${tmpdir}"; return 1; }
    # Empty must be rejected.
    out="$(XRAY_TEST_MODE=1 XRAY_TEST_AUTO_CONFIRM=1 XRAY_TEST_AUTH_KEYS="${auth_keys}" XRAY_TEST_SSHD_CONFIG="${sshd_config}" XRAY_TEST_SSHD_DIR="${sshd_dir}" cmd_auth "" 2>&1 < /dev/null)" && { rm -rf "${tmpdir}"; return 1; } || true
    rm -rf "${tmpdir}"
    return 0
}

t_firewall() {
    local out rc
    out="$(XRAY_TEST_FIREWALL=active-allow firewall_status)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "443/tcp ALLOW IN" || return 1
    printf '%s' "${out}" | grep -q "不覆盖 SSH" || return 1
    out="$(XRAY_TEST_FIREWALL=active-deny firewall_status)"; rc=$?
    [[ "${rc}" -eq 2 ]] || return 1
    printf '%s' "${out}" | grep -q "NOT allowed" || return 1
    printf '%s' "${out}" | grep -q "never opens" || return 1
    out="$(XRAY_TEST_FIREWALL=active-allow-out firewall_status)"; rc=$?
    [[ "${rc}" -eq 2 ]] || return 1
    printf '%s' "${out}" | grep -q "only ALLOW OUT" || return 1
    out="$(XRAY_TEST_FIREWALL=active-allow-source firewall_status)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "specific source" || return 1
    # ufw inactive is now WARN, not PASS: the tool cannot see the
    # cloud security group, so "inactive" must not read as "firewall OK".
    out="$(XRAY_TEST_FIREWALL=inactive firewall_status)"; rc=$?
    [[ "${rc}" -eq 2 ]] || return 1
    printf '%s' "${out}" | grep -q "云厂商安全组未查" || return 1
    printf '%s' "${out}" | grep -q "不覆盖 SSH" || return 1
    out="$(XRAY_TEST_FIREWALL=absent firewall_status)"; rc=$?
    [[ "${rc}" -eq 3 ]] || return 1
    printf '%s' "${out}" | grep -q "skip" || return 1
    printf '%s' "${out}" | grep -q "不覆盖 SSH" || return 1
    return 0
}

t_logrotate_and_rotated_log() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/diagnose.sh"
    local lrdir="${SANDBOX}/logrotate.d"
    mkdir -p "${lrdir}"
    LOGROTATE_DIR="${lrdir}" install_logrotate_config || return 1
    [[ -f "${lrdir}/dsh" ]] || return 1
    grep -q "copytruncate" "${lrdir}/dsh" || return 1
    grep -q "rotate 7" "${lrdir}/dsh" || return 1
    grep -q "/var/log/xray/\*.log" "${lrdir}/dsh" || return 1
    # Rotated-log helper: current file wins; rotated file is the fallback.
    local logd="${SANDBOX}/xray-logs"
    mkdir -p "${logd}"
    export XRAY_LOG_DIR="${logd}"
    printf 'rotated\n' > "${logd}/error.log.1.gz"
    [[ "$(latest_error_log_file)" == "${logd}/error.log.1.gz" ]] || return 1
    printf 'current\n' > "${logd}/error.log"
    [[ "$(latest_error_log_file)" == "${logd}/error.log" ]] || return 1
    return 0
}

t_loopback_optin() {
    export XRAY_TEST_SERVICE_STATE=active
    export XRAY_TEST_SERVICE_ENABLED=enabled
    export XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    migrate_permissions || return 1
    local out rc
    # Default: skipped, does not fail the run.
    out="$(bash "${REPO_ROOT}/diagnose.sh" 2>&1)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "loopback Reality test skipped" || return 1
    # Opt-in pass.
    out="$(XRAY_TEST_LOOPBACK_RESULT=pass bash "${REPO_ROOT}/diagnose.sh" --loopback 2>&1)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "loopback Reality test passed" || return 1
    # Opt-in fail must surface as a failure, not be swallowed.
    out="$(XRAY_TEST_LOOPBACK_RESULT=fail bash "${REPO_ROOT}/diagnose.sh" --loopback 2>&1)"; rc=$?
    [[ "${rc}" -eq 1 ]] || return 1
    printf '%s' "${out}" | grep -q "loopback Reality test FAILED" || return 1
    return 0
}

t_loopback_client_config_generation() {
    # Real config-generation coverage for the loopback probe: build the
    # actual client config (not a mocked probe result) and inspect it.
    # This is the regression test for the bug where flow=vision was
    # written verbatim as "vision" instead of "xtls-rprx-vision".
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/diagnose.sh"
    local d="${SANDBOX}/loopback-config"
    mkdir -p "${d}"
    local cfg_vision="${d}/vision.json" cfg_none="${d}/none.json" cfg_empty="${d}/empty.json"
    build_loopback_client_config "${cfg_vision}" "PLACEHOLDER-UUID" "sni.example" \
        "PLACEHOLDER-PUB" "PLACEHOLDER-SID" "vision" "23456" || return 1
    build_loopback_client_config "${cfg_none}" "PLACEHOLDER-UUID" "sni.example" \
        "PLACEHOLDER-PUB" "PLACEHOLDER-SID" "none" "23456" || return 1
    build_loopback_client_config "${cfg_empty}" "PLACEHOLDER-UUID" "sni.example" \
        "PLACEHOLDER-PUB" "PLACEHOLDER-SID" "" "23456" || return 1
    # vision maps to the only valid client flow value.
    grep -q '"flow": "xtls-rprx-vision"' "${cfg_vision}" || return 1
    grep -q '"flow": "vision"' "${cfg_vision}" && return 1
    # none and empty omit the flow field entirely (no "none", no "vision").
    grep -q '"flow"' "${cfg_none}" && return 1
    grep -q '"flow"' "${cfg_empty}" && return 1
    # Everything else in the generated config is intact, and files are 600.
    grep -q '"port": 23456' "${cfg_vision}" || return 1
    grep -q '"serverName": "sni.example"' "${cfg_vision}" || return 1
    grep -q '"publicKey": "PLACEHOLDER-PUB"' "${cfg_vision}" || return 1
    [[ "$(stat -c '%a' "${cfg_vision}")" == "600" ]] || return 1
    # The generated client config must be identical under C and
    # C.UTF-8 locales (config generation must not depend on locale,
    # same class of bug as the old url_encode issue).
    local cfg_c="${d}/c.json" cfg_utf8="${d}/c-utf8.json"
    LC_ALL=C build_loopback_client_config "${cfg_c}" "PLACEHOLDER-UUID" "sni.example" \
        "PLACEHOLDER-PUB" "PLACEHOLDER-SID" "vision" "23456" || return 1
    LC_ALL=C.UTF-8 build_loopback_client_config "${cfg_utf8}" "PLACEHOLDER-UUID" "sni.example" \
        "PLACEHOLDER-PUB" "PLACEHOLDER-SID" "vision" "23456" || return 1
    cmp -s "${cfg_c}" "${cfg_utf8}" || return 1
    cmp -s "${cfg_c}" "${cfg_vision}" || return 1
    # The mapping helper agrees with the share-link mapping in node.sh:
    # vision -> xtls-rprx-vision in the link, none -> no flow in the link.
    local link
    link="$(build_share_link "PLACEHOLDER-UUID" "example.com" "443" "vision" \
        "sni.example" "PLACEHOLDER-PUB" "PLACEHOLDER-SID" "test")" || return 1
    printf '%s' "${link}" | grep -q 'flow=xtls-rprx-vision' || return 1
    link="$(build_share_link "PLACEHOLDER-UUID" "example.com" "443" "none" \
        "sni.example" "PLACEHOLDER-PUB" "PLACEHOLDER-SID" "test")" || return 1
    printf '%s' "${link}" | grep -q 'flow=' && return 1
    return 0
}



t_status_enrichment() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    export XRAY_TEST_SERVICE_STATE=active
    export XRAY_TEST_SERVICE_ENABLED=enabled
    export XRAY_TEST_LISTEN_PORTS="443"
    export XRAY_TEST_SERVICE_UPTIME="2026-10-30 10:00:00"
    export XRAY_TEST_LAST_ERROR_TIME="2026-10-30 09:00:00"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    migrate_permissions || return 1
    local out
    out="$(cmd_status 2>&1)" || return 1
    # Labels are start time / log mtime, not duration / error time.
    printf '%s' "${out}" | grep -q "service start" || return 1
    printf '%s' "${out}" | grep -q "2026-10-30 10:00:00" || return 1
    printf '%s' "${out}" | grep -q "log last mod" || return 1
    printf '%s' "${out}" | grep -q "2026-10-30 09:00:00" || return 1
    printf '%s' "${out}" | grep -q "uptime" && return 1
    printf '%s' "${out}" | grep -q "last error" && return 1
    return 0
}

t_ip_display() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    # Auto branch with an explicit host must log the host it will use.
    local out
    out="$(AUTO_INSTALL=1 XRAY_NODE_HOST=203.0.113.10 node_setup 2>&1)" || return 1
    printf '%s' "${out}" | grep -q "using XRAY_NODE_HOST: 203.0.113.10" || return 1
    return 0
}

t_detect_public_ip() {
    # Fake curl by service: last argument is the URL. Three cases,
    # no network, no real IP values used (TEST-NET documentation IPs).
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    local ip
    curl() {
        local url="${@: -1}"
        case "${url}" in
            *ifconfig.me*) printf '203.0.113.10' ;;
            *ipify*) printf '203.0.113.10' ;;
            *icanhazip*) printf '203.0.113.20' ;;
        esac
    }
    detect_public_ip ip || return 1
    [[ "${ip}" == "203.0.113.10" && "${DETECT_IP_VERIFIED}" == "1" ]] || return 1
    curl() {
        local url="${@: -1}"
        case "${url}" in
            *ifconfig.me*) printf '203.0.113.10' ;;
            *ipify*) printf '203.0.113.20' ;;
            *icanhazip*) printf '203.0.113.30' ;;
        esac
    }
    detect_public_ip ip 2>/dev/null || return 1
    [[ "${ip}" == "203.0.113.10" && "${DETECT_IP_VERIFIED}" == "0" ]] || return 1
    curl() { printf ''; }
    if detect_public_ip ip 2>/dev/null; then return 1; fi

    # M6: octet range and private/reserved addresses must be rejected.
    curl() { printf '999.999.999.999'; }
    if detect_public_ip ip 2>/dev/null; then return 1; fi
    curl() { printf '192.168.1.5'; }
    if detect_public_ip ip 2>/dev/null; then return 1; fi
    curl() { printf '203.0.113.10'; }
    is_public_ipv4 "203.0.113.10" || return 1
    if is_public_ipv4 "10.0.0.1"; then return 1; fi
    return 0
}

t_release_identity() {
    local dv cv
    dv="$(tr -d '[:space:]' < "${REPO_ROOT}/DSH_VERSION")"
    cv="$(tr -d '[:space:]' < "${REPO_ROOT}/VERSION")"
    [[ -n "${dv}" && -n "${cv}" ]] || return 1
    # The user-facing version must match the files the runtime reads.
    grep -q "DSH ${dv}" "${REPO_ROOT}/README.md" || return 1
    grep -q "${cv}" "${REPO_ROOT}/README.md" || return 1
    grep -q "DSH_VERSION" "${REPO_ROOT}/docs/ARCHITECTURE.md" || return 1
    grep -q "${dv}" "${REPO_ROOT}/CHANGELOG.md" || return 1
    # Codename is part of the user-facing identity too.
    local codename
    codename="$(tr -d '[:space:]' < "${REPO_ROOT}/DSH_CODENAME")"
    grep -q "${codename}" "${REPO_ROOT}/README.md" || return 1
    # The banner must interpolate the release file, not hard-code a version.
    grep -q 'DSH %s' "${REPO_ROOT}/manage.sh" || return 1
    # The release tarball must carry CHANGELOG.md: the shipped suite checks
    # it, so a package without it fails on a real machine (1.4.3 finding).
    # tools/ only exists in a repo checkout; skip the build-script guard in a
    # released tarball, where the CHANGELOG check above is the real one.
    if [[ -f "${REPO_ROOT}/tools/build-release.sh" ]]; then
        grep -q 'CHANGELOG.md' "${REPO_ROOT}/tools/build-release.sh" || return 1
    fi
    # A stale hard-coded User-Agent shipped for three releases; catch it now.
    if grep -rn 'DSH/1\.[0-9]' "${REPO_ROOT}/lib" "${REPO_ROOT}/manage.sh" "${REPO_ROOT}/install.sh" 2>/dev/null; then
        return 1
    fi
    return 0
}

t_check_update_readme() {
    # VERSION stays pinned; README must say re-evaluation is manual-only.
    grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' "${REPO_ROOT}/VERSION" || return 1
    grep -q "手动评估" "${REPO_ROOT}/README.md" || return 1
    grep -q "不会自动" "${REPO_ROOT}/README.md" || return 1
    return 0
}

t_test_override_production() {
    # Test overrides must be inert outside test mode. Run each helper
    # in a subshell with XRAY_TEST_MODE unset: it must NOT return the
    # canned value, and must warn on stderr (stdout stays clean).
    local out rc err
    out="$(env -u XRAY_TEST_MODE XRAY_TEST_FIREWALL=active-allow bash -c 'source "'"${REPO_ROOT}"'/lib/common.sh"; firewall_status' 2>"${SANDBOX}/fw.err")"; rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q "test mode" && return 1
    grep -q "ignoring test override XRAY_TEST_FIREWALL" "${SANDBOX}/fw.err" || return 1
    out="$(env -u XRAY_TEST_MODE XRAY_TEST_SERVICE_UPTIME=2099-01-01 bash -c 'source "'"${REPO_ROOT}"'/lib/common.sh"; service_uptime' 2>"${SANDBOX}/up.err")"
    [[ "${out}" != "2099-01-01" ]] || return 1
    grep -q "ignoring test override XRAY_TEST_SERVICE_UPTIME" "${SANDBOX}/up.err" || return 1
    out="$(env -u XRAY_TEST_MODE XRAY_TEST_LAST_ERROR_TIME=2099-01-01 bash -c 'source "'"${REPO_ROOT}"'/lib/common.sh"; XRAY_LOG_DIR="'"${SANDBOX}"'/nolog"; last_error_log_time' 2>"${SANDBOX}/le.err")"
    [[ "${out}" != "2099-01-01" ]] || return 1
    grep -q "ignoring test override XRAY_TEST_LAST_ERROR_TIME" "${SANDBOX}/le.err" || return 1
    # Loopback: with test mode off, a set RESULT must not produce a
    # test-mode pass. Params are incomplete in this subshell, so the
    # real path must skip, not pass.
    out="$(env -u XRAY_TEST_MODE XRAY_TEST_LOOPBACK_RESULT=pass NODE_PARAMS_FILE="${SANDBOX}/no-such.params" bash -c 'source "'"${REPO_ROOT}"'/diagnose.sh"; loopback_reality_test' 2>"${SANDBOX}/lb.err")"; rc=$?
    [[ "${rc}" -eq 2 ]] || return 1
    printf '%s' "${out}" | grep -q "test mode" && return 1
    grep -q "ignoring test override XRAY_TEST_LOOPBACK_RESULT" "${SANDBOX}/lb.err" || return 1
    # In test mode the same overrides still work (regression guard).
    out="$(XRAY_TEST_FIREWALL=active-allow firewall_status)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "test mode" || return 1
    return 0
}

t_node_apply_rollback() {
    # Test-then-switch + auto-rollback for node param changes.
    source "${REPO_ROOT}/manage.sh"
    local uuid="11111111-2222-4333-8444-555555555555" priv="TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" pub="TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" sid="aabbccdd"
    render_config "${uuid}" "${sid}" "${priv}" "old.example.com" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "${uuid}" "${priv}" "${pub}" "${sid}" "203.0.113.9" "443" "old.example.com" "www.apple.com:443" "vision" || return 1
    # Success path: SNI change applies and params follow the live config.
    node_set_sni "new.example.com" >/dev/null 2>&1 || return 1
    [[ "$(read_node_param sni)" == "new.example.com" ]] || return 1
    grep -q '"new.example.com"' "${XRAY_CONF}" || return 1
    # Failure path: force service_restart to fail (mocked systemctl).
    # apply_node_config must restore the snapshot and leave the
    # previous config AND params untouched.
    export XRAY_TEST_SYSTEMCTL_FAIL="restart"
    expect_fail node_set_sni "fail.example.com" >/dev/null 2>&1 || { unset XRAY_TEST_SYSTEMCTL_FAIL; return 1; }
    unset XRAY_TEST_SYSTEMCTL_FAIL
    [[ "$(read_node_param sni)" == "new.example.com" ]] || return 1
    grep -q '"new.example.com"' "${XRAY_CONF}" || return 1
    grep -q '"fail.example.com"' "${XRAY_CONF}" && return 1
    # Slim restore-main re-renders Vision from params through
    # apply_node_config: first switch the live config to a no-flow
    # temp config via apply_node_config directly, then restore-main
    # must bring Vision back.
    local tmpconf
    tmpconf="${SANDBOX}/noflow-config.json"
    render_config "${uuid}" "${sid}" "${priv}" "new.example.com" "443" "none" "www.apple.com:443" "${tmpconf}" || return 1
    config_test "${tmpconf}" || return 1
    apply_node_config "${tmpconf}" "no-flow test switch" >/dev/null 2>&1 || return 1
    grep -q '"flow"' "${XRAY_CONF}" && return 1
    node_restore_main >/dev/null 2>&1 || return 1
    grep -q '"flow": "xtls-rprx-vision"' "${XRAY_CONF}" || return 1
    return 0
}


t_snapshot_latest_order() {
    local d="${SANDBOX}/latest-order"
    mkdir -p "${d}"
    SNAPSHOT_PARENT="${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    local snap1 snap2
    snap1="$(snapshot_create)" || return 1
    snap2="$(snapshot_create)" || return 1
    # Same-second snapshots get a numeric suffix; the later one must win,
    # even though a plain "ls -d .../" name sort would put the no-suffix
    # name first ("/" sorts above "-").
    [[ "$(latest_snapshot)" == "${snap2}/" ]] || return 1
    # mtime wins over name: make the older-named snapshot newer.
    touch -d "2030-01-01 00:00:00" "${snap1}" || return 1
    [[ "$(latest_snapshot)" == "${snap1}/" ]] || return 1
    touch -d "2031-01-01 00:00:00" "${snap2}" || return 1
    [[ "$(latest_snapshot)" == "${snap2}/" ]] || return 1
    return 0
}

t_snapshot_known_good_prune() {
    local d="${SANDBOX}/known-good"
    mkdir -p "${d}"
    SNAPSHOT_PARENT="${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    # snapshot_create prunes to SNAPSHOT_KEEP on every call, so keep 5
    # during creation, then restore 3 for the prune under test.
    local s1 s2 s3 s4 s5
    SNAPSHOT_KEEP=5
    s1="$(snapshot_create)" || return 1
    sleep 1
    s2="$(snapshot_create)" || return 1
    sleep 1
    s3="$(snapshot_create)" || return 1
    sleep 1
    s4="$(snapshot_create)" || return 1
    sleep 1
    s5="$(snapshot_create)" || return 1
    SNAPSHOT_KEEP=3
    # Mark the oldest as known-good (post-change verified, per main-chat decision).
    snapshot_mark_known_good "${s1}" || return 1
    [[ "$(snapshot_known_good)" == "${s1}" ]] || return 1
    snapshot_prune || return 1
    # Newest 3 + marked oldest survive; the 4th (s2) is pruned.
    [[ -d "${s1}" ]] || return 1
    [[ -d "${s3}" ]] || return 1
    [[ -d "${s4}" ]] || return 1
    [[ -d "${s5}" ]] || return 1
    [[ ! -d "${s2}" ]] || return 1
    return 0
}

t_migrate_legacy_state() {
    local old="${SANDBOX}/legacy-state" new="${SANDBOX}/new-state" before
    local save_new="${DSH_STATE_DIR}" save_old="${LEGACY_STATE_DIR}"
    rm -rf -- "${old}" "${new}"
    mkdir -p "${old}/bbr-backups" || return 1
    printf 'host=203.0.113.1\n' > "${old}/node.params" || return 1
    printf 'backup\n' > "${old}/bbr-backups/one" || return 1
    before="$(sha256sum "${old}/node.params" | cut -d' ' -f1)"
    DSH_STATE_DIR="${new}"
    LEGACY_STATE_DIR="${old}"
    migrate_legacy_state || return 1
    [[ -f "${new}/node.params" ]] || return 1
    [[ ! -e "${old}" && ! -L "${old}" ]] || return 1
    [[ "$(sha256sum "${new}/node.params" | cut -d' ' -f1)" == "${before}" ]] || return 1
    [[ -f "${new}/bbr-backups/one" ]] || return 1
    # Idempotent: a second run must be a no-op.
    migrate_legacy_state || return 1
    DSH_STATE_DIR="${save_new}"
    LEGACY_STATE_DIR="${save_old}"
    return 0
}

t_migrate_removes_symlink() {
    local old="${SANDBOX}/legacy-symlink" new="${SANDBOX}/new-symlink-state"
    local save_new="${DSH_STATE_DIR}" save_old="${LEGACY_STATE_DIR}"
    rm -rf -- "${old}" "${new}"
    mkdir -p "${new}" || return 1
    ln -s "${new}" "${old}" || return 1
    DSH_STATE_DIR="${new}"
    LEGACY_STATE_DIR="${old}"
    migrate_legacy_state || return 1
    [[ ! -e "${old}" && ! -L "${old}" ]] || return 1
    DSH_STATE_DIR="${save_new}"
    LEGACY_STATE_DIR="${save_old}"
    return 0
}

t_retire_legacy_tool_dir() {
    local old="${SANDBOX}/legacy-tool" new="${SANDBOX}/new-tool" bak="${SANDBOX}/legacy-bak"
    local save_tool="${TOOL_INSTALL_DIR}" save_old="${LEGACY_TOOL_DIR}" save_bak="${LEGACY_TOOL_BACKUP_DIR}"
    rm -rf -- "${old}" "${new}" "${bak}"
    mkdir -p "${old}" "${new}" "${bak}" || return 1
    printf 'old\n' > "${old}/manage.sh"
    printf 'new\n' > "${new}/manage.sh"
    TOOL_INSTALL_DIR="${new}"
    LEGACY_TOOL_DIR="${old}"
    LEGACY_TOOL_BACKUP_DIR="${bak}"
    retire_legacy_tool_dir || return 1
    [[ ! -e "${old}" ]] || return 1
    compgen -G "${bak}/dsh-legacy-tool-*.tar.gz" >/dev/null || return 1
    TOOL_INSTALL_DIR="${save_tool}"
    LEGACY_TOOL_DIR="${save_old}"
    LEGACY_TOOL_BACKUP_DIR="${save_bak}"
    return 0
}

t_snapshot_binary_reuse() {
    local d="${SANDBOX}/snapshot-reuse" snap1 snap2 before
    mkdir -p "${d}"
    SNAPSHOT_PARENT="${d}"
    # Keep the shared fake binary intact for the tests that follow.
    cp -a "${XRAY_BIN}" "${d}/xray.saved" || return 1
    printf 'OLD-BINARY\n' > "${XRAY_BIN}" || return 1
    chmod 755 "${XRAY_BIN}" || return 1
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    snap1="$(snapshot_create)" || return 1
    snap2="$(snapshot_create)" || return 1
    # The second snapshot reuses the first one's binary, never the live file.
    [[ "${snap1}/xray.bin" -ef "${snap2}/xray.bin" ]] || return 1
    [[ ! "${snap1}/xray.bin" -ef "${XRAY_BIN}" ]] || return 1
    before="$(sha256sum "${snap1}/xray.bin" | cut -d' ' -f1)"
    # A legacy in-place writer must not be able to corrupt a snapshot.
    printf 'NEW-BINARY\n' > "${XRAY_BIN}" || return 1
    [[ "$(sha256sum "${snap1}/xray.bin" | cut -d' ' -f1)" == "${before}" ]] || return 1
    [[ "$(cat "${snap2}/xray.bin")" == "OLD-BINARY" ]] || return 1
    # Restore unlinks the live path first, so the snapshot stays intact.
    snapshot_restore "${snap2}" binary >/dev/null 2>&1 || return 1
    [[ "$(cat "${XRAY_BIN}")" == "OLD-BINARY" ]] || return 1
    [[ "$(cat "${snap2}/xray.bin")" == "OLD-BINARY" ]] || return 1
    cp -a --remove-destination "${d}/xray.saved" "${XRAY_BIN}" || return 1
    return 0
}

t_diag_restore_offer() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/diagnose.sh"
    # Setup: a valid config + params + one snapshot.
    export XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.9" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    local snap out
    snap="$(snapshot_create)" || return 1
    # No-snapshot case: prints the fact, does not restore anything.
    local empty_parent="${SANDBOX}/no-snaps"
    mkdir -p "${empty_parent}"
    SNAPSHOT_PARENT="${empty_parent}" diagnose_restore_offer >/dev/null 2>&1 || true
    out="$(SNAPSHOT_PARENT="${empty_parent}" diagnose_restore_offer 2>&1)" || true
    printf '%s' "${out}" | grep -q "no snapshot available" || return 1
    # With a snapshot and the test flag, restore is exercised and the
    # config test after restore is reported OK.
    out="$(XRAY_TEST_DIAG_RESTORE=1 diagnose_restore_offer 2>&1)" || return 1
    printf '%s' "${out}" | grep -q "${snap}" || return 1
    printf '%s' "${out}" | grep -q "config test OK after restore" || return 1
    # Non-interactive main run must NOT auto-restore: break the config,
    # run diagnose with stdin closed, and assert the config is still
    # broken but the restore option was printed.
    printf 'not json' > "${XRAY_CONF}"
    out="$(bash "${REPO_ROOT}/diagnose.sh" </dev/null 2>&1)" || true
    printf '%s' "${out}" | grep -q "Restore option:" || return 1
    printf '%s' "${out}" | grep -q "latest snapshot:" || return 1
    grep -q "not json" "${XRAY_CONF}" || return 1
    return 0
}

t_sni_precheck() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/node.sh"
    local fakebin="${SANDBOX}/sni-fakebin"
    mkdir -p "${fakebin}"
    cat > "${fakebin}/getent" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "hosts" ]]; then
    printf '%s %s\n' "${FAKE_DNS_IP:-93.184.216.34}" "$2"
    exit 0
fi
exit 1
EOF
    cat > "${fakebin}/curl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod 755 "${fakebin}/getent" "${fakebin}/curl"
    local out rc
    # Camouflage: DNS to this machine is NOT required, SNI != dest is
    # a note, and the precheck never hard-blocks.
    out="$(PATH="${fakebin}:${PATH}" sni_precheck "sni.example" "www.apple.com:443" "camouflage" "" 2>&1)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "not required to resolve to this VPS" || return 1
    printf '%s' "${out}" | grep -q "differs from dest host" || return 1
    # Own domain, resolves to this machine: pass note.
    out="$(PATH="${fakebin}:${PATH}" FAKE_DNS_IP=203.0.113.99 sni_precheck "own.example" "www.apple.com:443" "own" "203.0.113.99" 2>&1)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "resolves to this machine" || return 1
    # Own domain, resolves elsewhere: WARN only, still returns 0
    # (warn-only contract: the caller asks the user, it does not block).
    out="$(PATH="${fakebin}:${PATH}" FAKE_DNS_IP=198.51.100.7 sni_precheck "own.example" "www.apple.com:443" "own" "203.0.113.99" 2>&1)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "does not resolve to this machine" || return 1
    # IP SNI: warned, still warn-only.
    out="$(PATH="${fakebin}:${PATH}" sni_precheck "203.0.113.10" "www.apple.com:443" "camouflage" "" 2>&1)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    printf '%s' "${out}" | grep -q "looks like an IP" || return 1
    return 0
}

t_logrotate_smart_install_present() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    local d="${SANDBOX}/logrotate-smart-present"
    mkdir -p "${d}/bin" "${d}/lr"
    printf '#!/usr/bin/env bash\nexit 0\n' > "${d}/bin/logrotate"
    chmod +x "${d}/bin/logrotate"
    export PATH="${d}/bin:${PATH}"
    export LOGROTATE_DIR="${d}/lr"
    unset LOGROTATE_TEST_APT_CMD
    install_logrotate_config || return 1
    [[ -f "${d}/lr/dsh" ]] || return 1
    grep -q "copytruncate" "${d}/lr/dsh" || return 1
    grep -q "rotate 7" "${d}/lr/dsh" || return 1
    return 0
}

t_logrotate_smart_install_apt_success() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    local d="${SANDBOX}/logrotate-smart-apt-ok"
    mkdir -p "${d}/bin" "${d}/lr"
    export LOGROTATE_FAKE_BIN="${d}/bin"
    export LOGROTATE_FAKE_APT_LOG="${d}/apt.log"
    printf '#!/usr/bin/env bash\nprintf "apt-invoked\\n" >> "${LOGROTATE_FAKE_APT_LOG}"\nprintf "#!/usr/bin/env bash\\nexit 0\\n" > "${LOGROTATE_FAKE_BIN}/logrotate"\nchmod +x "${LOGROTATE_FAKE_BIN}/logrotate"\nexit 0\n' > "${d}/fake-apt"
    chmod +x "${d}/fake-apt"
    export PATH="${d}/bin:${PATH}"
    export LOGROTATE_DIR="${d}/lr"
    export LOGROTATE_TEST_APT_CMD="${d}/fake-apt"
    export LOGROTATE_TEST_FORCE_MISSING=1   # 测试机可能自带 logrotate，强制走“缺失”分支
    local out
    out="$(install_logrotate_config 2>&1)" || return 1
    printf '%s' "${out}" | grep -q "机器上没有 logrotate，现在帮你装一个" || return 1
    [[ -f "${d}/apt.log" ]] || return 1
    [[ -f "${d}/lr/dsh" ]] || return 1
    grep -q "copytruncate" "${d}/lr/dsh" || return 1
    return 0
}

t_logrotate_smart_install_apt_failure() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    local d="${SANDBOX}/logrotate-smart-apt-fail"
    mkdir -p "${d}/bin" "${d}/lr"
    export LOGROTATE_FAKE_APT_LOG="${d}/apt.log"
    printf '#!/usr/bin/env bash\nprintf "apt-invoked\\n" >> "${LOGROTATE_FAKE_APT_LOG}"\nexit 1\n' > "${d}/fake-apt"
    chmod +x "${d}/fake-apt"
    export PATH="${d}/bin:${PATH}"
    export LOGROTATE_DIR="${d}/lr"
    export LOGROTATE_TEST_APT_CMD="${d}/fake-apt"
    export LOGROTATE_TEST_FORCE_MISSING=1   # 同上
    local out rc
    out="$(install_logrotate_config 2>&1)"; rc=$?
    [[ "${rc}" -eq 0 ]] || return 1
    [[ -f "${d}/apt.log" ]] || return 1
    [[ ! -f "${d}/lr/dsh" ]] || return 1
    printf '%s' "${out}" | grep -q "install failed" || return 1
    return 0
}

t_logrotate_test_mode_no_real_apt() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    local d="${SANDBOX}/logrotate-smart-no-apt"
    mkdir -p "${d}/bin" "${d}/lr"
    export LOGROTATE_FAKE_APT_LOG="${d}/apt.log"
    printf '#!/usr/bin/env bash\nprintf "apt-invoked\\n" >> "${LOGROTATE_FAKE_APT_LOG}"\nexit 0\n' > "${d}/bin/apt-get"
    chmod +x "${d}/bin/apt-get"
    export PATH="${d}/bin:${PATH}"
    export LOGROTATE_DIR="${d}/lr"
    unset LOGROTATE_TEST_APT_CMD
    # XRAY_TEST_MODE=1 is already exported by the suite: the function
    # must never invoke apt-get (real or fake) in this mode without
    # an explicit test-apt injection.
    install_logrotate_config || return 1
    [[ ! -f "${d}/apt.log" ]] || return 1
    return 0
}

t_test_sandbox_isolation() {
    # Guard, run last: no test may have written to the real system
    # logrotate dir. Install-path tests must have written to the
    # sandbox instead, and the real file (if any) must be exactly
    # as it was when the suite started. A formal install after the
    # suite is a separate, expected step and is not covered here.
    [[ "${LOGROTATE_DIR}" == "${SANDBOX}"/* ]] || return 1
    [[ -f "${SANDBOX}/logrotate.d/dsh" ]] || return 1
    if [[ "${TEST_START_LOGROTATE_HASH}" == "absent" ]]; then
        [[ ! -f "${REAL_LOGROTATE_FILE}" ]] || return 1
    else
        [[ -f "${REAL_LOGROTATE_FILE}" ]] || return 1
        [[ "$(sha256sum "${REAL_LOGROTATE_FILE}" | cut -d' ' -f1)" == "${TEST_START_LOGROTATE_HASH}" ]] || return 1
    fi
    return 0
}


t_hy2_link_and_guard() {
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    local tmp link out d
    tmp="$(mktemp -d)"
    export HY2_BIN="${tmp}/bin/hysteria"
    export HY2_CONF_DIR="${tmp}/etc/hysteria"
    export HY2_CONF="${HY2_CONF_DIR}/config.yaml"
    export HY2_UNIT_DIR="${tmp}/units"
    export HY2_UNIT="${HY2_UNIT_DIR}/hysteria-server.service"
    export HY2_MARKER="${HY2_CONF_DIR}/.managed-by-hy2addon"
    export HY2_SNAPSHOT_PARENT="${tmp}/snapshots"
    export HY2_PORT=443
    export HY2_SNI=www.bing.com

    # Link shape for V2rayNG: hysteria2://<pw>@<ip>:<port>/?sni=..&pinSHA256=<hex>
    link="$(hy2_build_link 'pa+ss/word' '203.0.113.10' 'abc123')"
    printf '%s' "${link}" | grep -q '^hysteria2://' || return 1
    printf '%s' "${link}" | grep -q '@203.0.113.10:443/' || return 1
    printf '%s' "${link}" | grep -q 'sni=www.bing.com' || return 1
    printf '%s' "${link}" | grep -q 'pinSHA256=abc123' || return 1
    printf '%s' "${link}" | grep -q 'pa%2Bss%2Fword' || return 1

    # A foreign /etc/hysteria (no marker) must be refused, never overwritten.
    mkdir -p "${HY2_CONF_DIR}"
    out="$(hy2_preflight 2>&1)" && return 1
    printf '%s' "${out}" | grep -q '拒绝覆盖' || return 1

    # With our marker the same dir is ours and preflight passes.
    : > "${HY2_MARKER}"
    hy2_preflight >/dev/null 2>&1 || return 1

    # HY2 snapshots live in their own namespace, never with xray ones.
    mkdir -p "${HY2_SNAPSHOT_PARENT}"
    d="$(hy2_snapshot_create 2>/dev/null)"
    printf '%s' "${d}" | grep -q '/hy2-backup-' || return 1
    [[ -d "${d}" ]] || return 1
    hy2_snapshot_list | grep -q 'hy2-backup-' || return 1

    unset HY2_BIN HY2_CONF_DIR HY2_CONF HY2_UNIT_DIR HY2_UNIT HY2_MARKER HY2_SNAPSHOT_PARENT
    rm -rf -- "${tmp}"
    return 0
}

t_hy2_obfs_config_and_link() {
    (
        local tmp link
        tmp="$(mktemp -d)"
        export HY2_CONF_DIR="${tmp}/etc/hysteria"
        export HY2_CONF="${HY2_CONF_DIR}/config.yaml"
        export HY2_USER="$(id -un)"
        export HY2_CERT="${HY2_CONF_DIR}/cert.pem"
        export HY2_KEY="${HY2_CONF_DIR}/key.pem"
        export HY2_PORT=12345
        export HY2_SNI=www.apple.com
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        mkdir -p "${HY2_CONF_DIR}"
        : > "${HY2_CERT}"
        : > "${HY2_KEY}"

        # Default: no obfs block, no obfs params in the link.
        HY2_OBFS=off hy2_write_config secret 203.0.113.10 >/dev/null 2>&1 || exit 1
        grep -q '^obfs:' "${HY2_CONF}" && exit 1
        link="$(hy2_build_link secret 203.0.113.10 abc)" || exit 1
        printf '%s' "${link}" | grep -q 'obfs=' && exit 1
        printf '%s' "${link}" | grep -q ':12345/' || exit 1

        # Enabled: config carries the password, link carries both params.
        HY2_OBFS=salamander HY2_OBFS_PASSWORD=obfspw hy2_write_config secret 203.0.113.10 >/dev/null 2>&1 || exit 1
        grep -q 'type: salamander' "${HY2_CONF}" || exit 1
        grep -q 'password: obfspw' "${HY2_CONF}" || exit 1
        unset HY2_PORT
        link="$(hy2_build_link secret 203.0.113.10 abc)" || exit 1
        printf '%s' "${link}" | grep -q 'obfs=salamander' || exit 1
        printf '%s' "${link}" | grep -q 'obfs-password=obfspw' || exit 1
        # Port comes from config.yaml even without HY2_PORT in the environment.
        printf '%s' "${link}" | grep -q ':12345/' || exit 1

        # Bandwidth direction: server up = client download, so up 250 / down 50.
        grep -q '^  up: 250 mbps$' "${HY2_CONF}" || exit 1
        grep -q '^  down: 50 mbps$' "${HY2_CONF}" || exit 1

        rm -rf -- "${tmp}"
    )
}

t_chain_parse_uri() {
    (
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        local -a f
        mapfile -t f < <(chain_parse_uri 'socks5://dummy_user:dummy_pass@203.0.113.10:1080') || exit 1
        [[ "${#f[@]}" -eq 5 ]] || exit 1
        [[ "${f[0]}" == "socks5" && "${f[1]}" == "203.0.113.10" && "${f[2]}" == "1080" ]] || exit 1
        [[ "${f[3]}" == "dummy_user" && "${f[4]}" == "dummy_pass" ]] || exit 1

        # 未编码 # 必须干净失败（不打印 Python 异常栈）
        local err rc
        err="$(chain_parse_uri 'socks5://u:p#ss@h.example:1080' 2>&1)" && rc=0 || rc=$?
        [[ "${rc}" -ne 0 ]] || exit 1
        printf '%s' "${err}" | grep -q 'Traceback' && exit 1
        printf '%s' "${err}" | grep -q '%23' || exit 1

        # 百分号编码的 # 与空格、未编码的引号与冒号
        mapfile -t f < <(chain_parse_uri 'socks5://u:p%23ss%20w@h.example:1080') || exit 1
        [[ "${f[4]}" == 'p#ss w' ]] || exit 1
        mapfile -t f < <(chain_parse_uri 'http://u:p"x:y@h.example:8080') || exit 1
        [[ "${f[4]}" == 'p"x:y' ]] || exit 1
        mapfile -t f < <(chain_parse_uri 'socks5h://h.example') || exit 1
        [[ "${f[2]}" == "1080" && "${f[3]}" == "" && "${f[4]}" == "" ]] || exit 1
        if chain_parse_uri 'ftp://x' >/dev/null 2>&1; then exit 1; fi
        exit 0
    )
}

t_chain_json_special_chars() {
    (
        local tmp
        tmp="$(mktemp -d)"
        export XRAY_CONF="${tmp}/config.json"
        export DSH_STATE_DIR="${tmp}/state"
        export XRAY_GROUP
        XRAY_GROUP="$(id -gn)"
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        mkdir -p "${DSH_STATE_DIR}"
        printf '%s\n' '{"inbounds":[{"port":443,"protocol":"vless","tag":"in"}],"outbounds":[{"protocol":"freedom","tag":"direct"}]}' > "${XRAY_CONF}"
        CHAIN_TYPE=socks5; CHAIN_HOST=h.example; CHAIN_PORT=1080
        CHAIN_USER='u"x'; CHAIN_PASS='p"w\z#1'
        chain_render "${XRAY_CONF}" "${tmp}/out.json" || exit 1
        python3 - "${tmp}/out.json" <<'PY2' || exit 1
import json, sys
cfg = json.load(open(sys.argv[1]))
srv = cfg["outbounds"][0]["settings"]["servers"][0]
assert srv["users"][0]["user"] == 'u"x', srv
assert srv["users"][0]["pass"] == 'p"w\\z#1', srv
PY2
        rm -rf -- "${tmp}"
    )
}

t_chain_timer_and_rollback() {
    (
        local tmp
        tmp="$(mktemp -d)"
        export XRAY_CONF="${tmp}/config.json"
        export DSH_STATE_DIR="${tmp}/state"
        export CHAIN_ORIG="${DSH_STATE_DIR}/chain-orig.json"
        export CHAIN_STATE="${DSH_STATE_DIR}/chain.conf"
        export CHAIN_TIMER_STATE="${DSH_STATE_DIR}/chain.timer"
        export CHAIN_ROLLBACK_SCRIPT="${DSH_STATE_DIR}/chain-rollback.sh"
        export CHAIN_TEST_TIMER_LOG="${tmp}/timer.log"
        export XRAY_TEST_MODE=1
        export XRAY_GROUP
        XRAY_GROUP="$(id -gn)"
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        mkdir -p "${DSH_STATE_DIR}"
        printf '{"inbounds":[],"outbounds":[{"protocol":"freedom","tag":"direct"}]}' > "${CHAIN_ORIG}"
        printf '{"inbounds":[],"outbounds":[{"protocol":"socks","tag":"dsh-chain"}]}' > "${XRAY_CONF}"
        printf 'type=socks5\nhost=h\nport=1080\nuser=u\npass=p\n' > "${CHAIN_STATE}"

        chain_start_timer || exit 1
        [[ -f "${CHAIN_TIMER_STATE}" ]] || exit 1
        grep -q 'timer-start' "${CHAIN_TEST_TIMER_LOG}" || exit 1

        # confirm 拆弹：取消定时器并清状态
        chain_cmd_confirm >/dev/null || exit 1
        [[ ! -f "${CHAIN_TIMER_STATE}" ]] || exit 1
        grep -q 'timer-cancel' "${CHAIN_TEST_TIMER_LOG}" || exit 1

        # 关链必须立即取消旧 timer（180 秒内关链重开不能被误杀）
        chain_start_timer >/dev/null 2>&1 || exit 1
        service_restart() { return 0; }
        chain_disable >/dev/null 2>&1 || exit 1
        grep -q 'timer-cancel' "${CHAIN_TEST_TIMER_LOG}" || exit 1
        [[ ! -f "${CHAIN_TIMER_STATE}" ]] || exit 1

        # 回滚失败：CHAIN_ORIG / CHAIN_STATE 必须保留
        printf '{"inbounds":[],"outbounds":[{"protocol":"freedom","tag":"direct"}]}' > "${CHAIN_ORIG}"
        printf 'type=socks5\nhost=h\nport=1080\nuser=u\npass=p\n' > "${CHAIN_STATE}"
        service_restart() { return 1; }
        wait_for_listening() { return 0; }
        read_node_param() { printf '443'; }
        if chain_emergency_rollback >/dev/null 2>&1; then exit 1; fi
        [[ -f "${CHAIN_ORIG}" && -f "${CHAIN_STATE}" ]] || exit 1

        # 回滚成功：全部清理
        service_restart() { return 0; }
        chain_emergency_rollback >/dev/null 2>&1 || exit 1
        [[ ! -f "${CHAIN_ORIG}" && ! -f "${CHAIN_STATE}" && ! -f "${CHAIN_TIMER_STATE}" ]] || exit 1
        rm -rf -- "${tmp}"
    )
}

t_chain_render_and_failclosed() {
    (
        local tmp before after
        tmp="$(mktemp -d)"
        export XRAY_CONF="${tmp}/config.json"
        export DSH_STATE_DIR="${tmp}/state"
        export XRAY_GROUP
        XRAY_GROUP="$(id -gn)"
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        mkdir -p "${DSH_STATE_DIR}"
        printf '%s\n' '{"inbounds":[{"port":443,"protocol":"vless","tag":"in"}],"outbounds":[{"protocol":"freedom","tag":"direct"},{"protocol":"blackhole","tag":"blocked"}]}' > "${XRAY_CONF}"

        CHAIN_TYPE=socks5; CHAIN_HOST=10.0.0.9; CHAIN_PORT=1080
        CHAIN_USER=u; CHAIN_PASS=p
        chain_render "${XRAY_CONF}" "${tmp}/out.json" || exit 1
        python3 - "${tmp}/out.json" <<'PY2' || exit 1
import json, sys
cfg = json.load(open(sys.argv[1]))
outs = cfg["outbounds"]
assert outs[0]["tag"] == "dsh-chain", outs
assert outs[0]["protocol"] == "socks", outs
assert outs[0]["settings"]["servers"][0]["users"][0]["user"] == "u"
assert cfg["inbounds"][0]["tag"] == "in", cfg["inbounds"]
rules = cfg.get("routing", {}).get("rules", [])
assert rules and rules[0] == {"type": "field", "network": "udp", "outboundTag": "direct"}, rules
PY2

        chain_save socks5 10.0.0.9 1080 u p || exit 1
        [[ "$(stat -c %a "${DSH_STATE_DIR}/chain.conf")" == "600" ]] || exit 1
        chain_load || exit 1
        [[ "$(chain_proxy_url)" == "socks5://u:p@10.0.0.9:1080" ]] || exit 1
        [[ "$(chain_mask_user)" == "u" ]] || exit 1

        # 测通失败必须一个字节都不改。
        before="$(sha256sum "${XRAY_CONF}" | cut -d' ' -f1)"
        curl() { return 7; }
        service_restart() { return 0; }
        snapshot_create() { printf '%s' "${tmp}/snap"; }
        if chain_apply >/dev/null 2>&1; then exit 1; fi
        after="$(sha256sum "${XRAY_CONF}" | cut -d' ' -f1)"
        [[ "${before}" == "${after}" ]] || exit 1

        # xray -test 失败也必须不改现网。
        curl() { printf '203.0.113.9'; }
        printf '#!/bin/sh\nexit 1\n' > "${tmp}/xray"
        chmod +x "${tmp}/xray"
        XRAY_BIN="${tmp}/xray"
        if chain_apply >/dev/null 2>&1; then exit 1; fi
        after="$(sha256sum "${XRAY_CONF}" | cut -d' ' -f1)"
        [[ "${before}" == "${after}" ]] || exit 1

        # chain off → on 不能丢 UDP 直出规则，也不能重复堆积。
        chain_render "${tmp}/out.json" "${tmp}/out2.json" || exit 1
        python3 - "${tmp}/out2.json" <<'PY3' || exit 1
import json, sys
rules = json.load(open(sys.argv[1])).get("routing", {}).get("rules", [])
mine = [r for r in rules if r.get("network") == "udp" and r.get("outboundTag") == "direct"]
assert len(mine) == 1, rules
PY3

        rm -rf -- "${tmp}"
    )
}

# menu 21 uninstall: HY2 first, then Xray; tool dir / logrotate / BBR+UDP
# sysctl cleaned; snapshots + node.params kept; only purge deletes the state
# dir. Runs in a subshell so the per-case path exports never leak into the
# later tests (the sandbox-isolation guard runs right after this one).
t_uninstall_menu21() {
    (
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        local case_name b stub
        for case_name in keep purge; do
            b="${SANDBOX}/uninstall-${case_name}"
            rm -rf -- "${b}"
            mkdir -p "${b}/bin" "${b}/etc/xray" "${b}/units" "${b}/share/dsh" \
                "${b}/launchers" "${b}/logrotate.d" "${b}/sysctl.d" \
                "${b}/dsh-state" "${b}/hy2/bin" "${b}/hy2/etc" "${b}/hy2/units" \
                "${b}/hy2/client" "${b}/mirror/xray" "${b}/snapshots"

            # --- fake installed state -----------------------------------
            cp -a "${SANDBOX}/bin/xray" "${b}/bin/xray"
            chmod 755 "${b}/bin/xray"
            printf '{"inbounds":[]}\n' > "${b}/etc/xray/config.json"
            printf '# fake xray.service\n' > "${b}/units/xray.service"
            printf 'PLACEHOLDER-node-params\n' > "${b}/dsh-state/node.params"
            printf '# yaml\n' > "${b}/hy2/etc/config.yaml"
            : > "${b}/hy2/etc/.managed-by-hy2addon"
            printf '# fake hysteria unit\n' > "${b}/hy2/units/hysteria-server.service"
            printf '#!/usr/bin/env bash\n' > "${b}/hy2/bin/hysteria"
            chmod 755 "${b}/hy2/bin/hysteria"
            mkdir -p "${b}/snapshots/hy2-backup-old-2.13.0"
            printf 'old hy2 snapshot\n' > "${b}/snapshots/hy2-backup-old-2.13.0/hysteria.bin"
            mkdir -p "${b}/snapshots/xray-backup-old-1.0.0"
            printf 'old xray snapshot\n' > "${b}/snapshots/xray-backup-old-1.0.0/xray.bin"

            # --- files this tool owns -----------------------------------
            printf '#!/usr/bin/env bash\n' > "${b}/share/dsh/manage.sh"
            ln -s "${b}/share/dsh/manage.sh" "${b}/launchers/DSH"
            printf '/var/log/xray/*.log {\n    daily\n}\n' > "${b}/logrotate.d/dsh"
            printf 'net.ipv4.tcp_congestion_control=bbr\nnet.core.default_qdisc=fq\n' \
                > "${b}/sysctl.d/99-dsh-bbr.conf"
            printf '# DSH UDP tuning (HY2/QUIC needs bigger socket buffers)\nnet.core.rmem_max = 16777216\n' \
                > "${b}/sysctl.d/99-dsh-udp.conf"

            # --- fake official installer --------------------------------
            # fetch_installer applies its pinned-hash check to mirror
            # downloads too; XRAY_INSTALLER_SHA256 is its test override.
            stub="${b}/mirror/xray/install-release.sh"
            {
                printf '#!/usr/bin/env bash\n'
                printf 'log="${UNINSTALL_INSTALLER_LOG:?}"\n'
                printf 'printf "args=%%s\\n" "$*" >> "$log"\n'
                printf 'if [[ -e "${HY2_BIN:-/nonexistent}" ]]; then printf "hy2_present=1\\n" >> "$log"; else printf "hy2_present=0\\n" >> "$log"; fi\n'
                printf 'if [[ "$1" == "remove" ]]; then\n'
                printf '  rm -f -- "${XRAY_BIN}"\n'
                printf '  if [[ "$2" == "--purge" ]]; then rm -rf -- "${XRAY_CONF_DIR}"; printf "mode=purge\\n" >> "$log"; else printf "mode=keep\\n" >> "$log"; fi\n'
                printf '  exit 0\n'
                printf 'fi\n'
                printf 'exit 1\n'
                # fetch_installer's sanity floor is 5000 bytes; these
                # harmless xray/install comment lines clear it.
                local i
                for i in $(seq 1 200); do
                    printf '# xray install uninstall test padding line %03d -- keep the stub above 5000 bytes\n' "${i}"
                done
            } > "${stub}"
            chmod 755 "${stub}"

            # --- redirect every path this tool touches -------------------
            export XRAY_BIN="${b}/bin/xray"
            export XRAY_CONF_DIR="${b}/etc/xray"
            export XRAY_CONF="${b}/etc/xray/config.json"
            export XRAY_UNIT_DIR="${b}/units"
            export XRAY_SHARE_DIR="${b}/share/xray"
            export XRAY_LOG_DIR="${b}/log/xray"
            export SNAPSHOT_PARENT="${b}/snapshots"
            export DSH_STATE_DIR="${b}/dsh-state"
            export NODE_PARAMS_FILE="${b}/dsh-state/node.params"
            export LAUNCHER_DIR="${b}/launchers"
            export TOOL_INSTALL_DIR="${b}/share/dsh"
            export LEGACY_TOOL_DIR="${b}/share/legacy-dsh"
            export LOGROTATE_DIR="${b}/logrotate.d"
            export BBR_SYSCTL_FILE="${b}/sysctl.d/99-dsh-bbr.conf"
            export BBR_LEGACY_SYSCTL_FILE="${b}/sysctl.d/99-lisa-bbr.conf"
            export BBR_BACKUP_DIR="${b}/dsh-state/bbr-backups"
            export BBR_LEGACY_ONESHOT_UNIT="${b}/units/lisa-bbr3-oneshot.service"
            export HY2_BIN="${b}/hy2/bin/hysteria"
            export HY2_CONF_DIR="${b}/hy2/etc"
            export HY2_CONF="${b}/hy2/etc/config.yaml"
            export HY2_UNIT_DIR="${b}/hy2/units"
            export HY2_UNIT="${b}/hy2/units/hysteria-server.service"
            export HY2_MARKER="${b}/hy2/etc/.managed-by-hy2addon"
            export HY2_CLIENT_DIR="${b}/hy2/client"
            export HY2_SNAPSHOT_PARENT="${b}/snapshots"
            export HY2_UDP_SYSCTL_FILE="${b}/sysctl.d/99-dsh-udp.conf"
            export HY2_USER="dsh-ittest"
            export DSH_MIRROR_BASE="file://${b}/mirror"
            export XRAY_INSTALLER_SHA256
            XRAY_INSTALLER_SHA256="$(sha256sum "${stub}" | cut -d' ' -f1)"
            export UNINSTALL_INSTALLER_LOG="${b}/installer.log"

            if [[ "${case_name}" == "purge" ]]; then
                printf 'y\nyes\n' | cmd_uninstall >/dev/null 2>&1 || exit 1
            else
                printf 'n\n' | cmd_uninstall >/dev/null 2>&1 || exit 1
            fi

            # --- HY2 went first, Xray existed when the installer ran ----
            grep -qx 'hy2_present=0' "${UNINSTALL_INSTALLER_LOG}" || exit 1
            # --- HY2 is gone, its snapshot is kept ----------------------
            [[ ! -e "${HY2_BIN}" && ! -d "${HY2_CONF_DIR}" ]] || exit 1
            [[ ! -e "${HY2_UNIT}" ]] || exit 1
            [[ -d "${b}/snapshots/hy2-backup-old-2.13.0" ]] || exit 1
            # --- core removed, snapshots kept ---------------------------
            [[ ! -e "${XRAY_BIN}" ]] || exit 1
            [[ -d "${b}/snapshots/xray-backup-old-1.0.0" ]] || exit 1
            ls -d "${b}/snapshots"/xray-backup-* >/dev/null 2>&1 || exit 1
            # --- tool dir / launcher / logrotate / sysctl cleaned --------
            [[ ! -e "${TOOL_INSTALL_DIR}" ]] || exit 1
            [[ ! -L "${LAUNCHER_DIR}/DSH" ]] || exit 1
            [[ ! -f "${LOGROTATE_DIR}/dsh" ]] || exit 1
            [[ ! -f "${BBR_SYSCTL_FILE}" ]] || exit 1
            [[ ! -f "${HY2_UDP_SYSCTL_FILE}" ]] || exit 1

            if [[ "${case_name}" == "purge" ]]; then
                grep -qx 'mode=purge' "${UNINSTALL_INSTALLER_LOG}" || exit 1
                [[ ! -e "${DSH_STATE_DIR}" ]] || exit 1
                [[ ! -e "${NODE_PARAMS_FILE}" ]] || exit 1
                [[ ! -e "${XRAY_CONF_DIR}" ]] || exit 1
            else
                grep -qx 'mode=keep' "${UNINSTALL_INSTALLER_LOG}" || exit 1
                [[ -f "${NODE_PARAMS_FILE}" ]] || exit 1
                grep -qx 'PLACEHOLDER-node-params' "${NODE_PARAMS_FILE}" || exit 1
                [[ -d "${DSH_STATE_DIR}" ]] || exit 1
                [[ -f "${XRAY_CONF_DIR}/config.json" ]] || exit 1
            fi
        done
        exit 0
    ) || return 1
    return 0
}

t_snapshot_restore_sha_mismatch() {
    # A snapshot whose payload no longer matches meta.txt is not a
    # trustworthy rollback target. snapshot_restore must refuse before
    # touching the live binary/config, and must also refuse a snapshot
    # with no meta.txt at all.
    local d="${SANDBOX}/snap-sha" snap live_bin live_conf bin_before conf_before
    local old_parent="${SNAPSHOT_PARENT}"
    mkdir -p "${d}"
    SNAPSHOT_PARENT="${d}"
    live_bin="${d}/live-xray.bin"
    live_conf="${d}/live-config.json"
    cp -a "${XRAY_BIN}" "${live_bin}" || return 1
    cp -a "${XRAY_CONF}" "${live_conf}" 2>/dev/null || true
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    snap="$(snapshot_create)" || return 1
    bin_before="$(sha256sum "${XRAY_BIN}" | cut -d' ' -f1)"
    conf_before="$(sha256sum "${XRAY_CONF}" | cut -d' ' -f1)"
    # Corrupt the snapshot config after meta.txt was written.
    printf '\n/* tampered */\n' >> "${snap}/config.json" || return 1
    expect_fail snapshot_restore "${snap}" full || return 1
    [[ "$(sha256sum "${XRAY_BIN}" | cut -d' ' -f1)" == "${bin_before}" ]] || return 1
    [[ "$(sha256sum "${XRAY_CONF}" | cut -d' ' -f1)" == "${conf_before}" ]] || return 1
    # Missing meta.txt is also fail-closed.
    rm -f "${snap}/meta.txt"
    expect_fail snapshot_restore "${snap}" full || return 1
    [[ "$(sha256sum "${XRAY_CONF}" | cut -d' ' -f1)" == "${conf_before}" ]] || return 1
    # Restore the harness state.
    cp -a --remove-destination "${live_bin}" "${XRAY_BIN}" || return 1
    if [[ -f "${live_conf}" ]]; then
        cp -a --remove-destination "${live_conf}" "${XRAY_CONF}" || return 1
    fi
    SNAPSHOT_PARENT="${old_parent}"
    return 0
}

t_rollback_honest_failure() {
    # rollback_node_config / repair_rollback must return non-zero and
    # say the node may still be faulty when the snapshot cannot be
    # verified; they must never print "restored and verified" in that case.
    source "${REPO_ROOT}/manage.sh"
    source "${REPO_ROOT}/install.sh"
    local d="${SANDBOX}/rollback-honest" snap out rc
    local old_parent="${SNAPSHOT_PARENT}"
    mkdir -p "${d}"
    SNAPSHOT_PARENT="${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" "203.0.113.9" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    snap="$(snapshot_create)" || return 1
    cp -a "${NODE_PARAMS_FILE}" "${snap}/node.params" || return 1
    printf '\n/* tampered */\n' >> "${snap}/config.json" || return 1
    out="$(rollback_node_config "${snap}" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q "rollback failed" || return 1
    printf '%s' "${out}" | grep -q "may still be faulty" || return 1
    printf '%s' "${out}" | grep -q "previous config restored and verified: ${snap}" && return 1
    out="$(repair_rollback "${snap}" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q "repair rollback failed" || return 1
    printf '%s' "${out}" | grep -q "may still be faulty" || return 1
    printf '%s' "${out}" | grep -q "repair rollback restored and verified: ${snap}" && return 1
    SNAPSHOT_PARENT="${old_parent}"
    return 0
}

t_upgrade_rollback_honest_failure() {
    # When snapshot_restore itself fails during an upgrade abort,
    # upgrade_core must report ROLLBACK FAILED / may still be faulty,
    # not "previous state restored".
    source "${REPO_ROOT}/lib/service.sh"
    local d="${SANDBOX}/upgrade-honest" target out rc saved
    mkdir -p "${d}"
    download_core() {
        local destdir="$3" fakezip
        fakezip="${destdir}/Xray-linux-64.zip"
        printf 'fake-zip' > "${fakezip}"
        printf 'fake-dgst' > "${fakezip}.dgst"
        printf '%s' "${fakezip}"
    }
    printf '#!/usr/bin/env bash\nexit 1\n' > "${d}/fail-installer.sh"
    chmod 755 "${d}/fail-installer.sh"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    target="26.10.21"
    [[ "$(current_version)" == "${target}" ]] && target="26.3.27"
    saved="$(declare -f snapshot_restore)"
    snapshot_restore() { return 1; }
    out="$(upgrade_core "${target}" "${d}/fail-installer.sh" 2>&1)" && rc=0 || rc=$?
    eval "${saved}"
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q "ROLLBACK FAILED" || return 1
    printf '%s' "${out}" | grep -q "may still be faulty" || return 1
    printf '%s' "${out}" | grep -q "previous state restored" && return 1
    return 0
}

t_mirror_protocol() {
    source "${REPO_ROOT}/lib/common.sh"
    validate_mirror_base "https://mirror.example/dsh" || return 1
    validate_mirror_base "file:///srv/dsh" || return 1
    validate_mirror_base "" || return 1
    expect_fail validate_mirror_base "http://mirror.example/dsh" || return 1
    DSH_ALLOW_INSECURE_MIRROR=1 validate_mirror_base "http://mirror.example/dsh" || return 1
    unset DSH_ALLOW_INSECURE_MIRROR
    expect_fail validate_mirror_base "ftp://mirror.example/dsh" || return 1
    return 0
}

t_hy2_temp_perms() {
    # Static guard: the HY2 config test writes a copy containing the
    # password. It must not be world-readable (regression: 755/644/666).
    local f="${REPO_ROOT}/lib/hy2.sh"
    grep -q 'chmod 750 "${work}"' "${f}" || return 1
    grep -q 'chmod 640 "${tmp}"' "${f}" || return 1
    grep -q 'chmod 600 "${logf}"' "${f}" || return 1
    grep -q 'chmod 755 "${work}"' "${f}" && return 1
    grep -q 'chmod 644 "${tmp}"' "${f}" && return 1
    grep -q 'chmod 666 "${logf}"' "${f}" && return 1
    return 0
}

t_hy2_obfs_random() {
    (
        local tmp1 tmp2 pw1 pw2 link
        tmp1="$(mktemp -d)"; tmp2="$(mktemp -d)"
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        export HY2_USER="$(id -un)"
        HY2_CONF_DIR="${tmp1}" HY2_CONF="${tmp1}/config.yaml" HY2_CERT="${tmp1}/c.pem" HY2_KEY="${tmp1}/k.pem" \
            HY2_PORT=12345 HY2_OBFS=salamander hy2_write_config secret 203.0.113.10 >/dev/null 2>&1 || exit 1
        HY2_CONF_DIR="${tmp2}" HY2_CONF="${tmp2}/config.yaml" HY2_CERT="${tmp2}/c.pem" HY2_KEY="${tmp2}/k.pem" \
            HY2_PORT=12345 HY2_OBFS=salamander hy2_write_config secret 203.0.113.10 >/dev/null 2>&1 || exit 1
        pw1="$(awk '/^    password:/{print $2; exit}' "${tmp1}/config.yaml")"
        pw2="$(awk '/^    password:/{print $2; exit}' "${tmp2}/config.yaml")"
        [[ -n "${pw1}" && -n "${pw2}" && "${pw1}" != "${pw2}" ]] || exit 1
        [[ "${#pw1}" -eq 40 ]] || exit 1
        # 链接与配置必须一致
        HY2_CONF="${tmp1}/config.yaml" HY2_PORT=12345 HY2_SNI=www.apple.com \
            link="$(hy2_build_link secret 203.0.113.10 abc)" || exit 1
        printf '%s' "${link}" | grep -q "obfs-password=${pw1}" || exit 1
        rm -rf -- "${tmp1}" "${tmp2}"
    )
}

t_hy2_listening_uses_config_port() {
    (
        local tmp
        tmp="$(mktemp -d)"
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        printf 'listen: :12345\ntls: {}\n' > "${tmp}/config.yaml"
        export HY2_CONF="${tmp}/config.yaml"
        unset HY2_PORT
        [[ "$(hy2_conf_port)" == "12345" ]] || exit 1
        grep -q 'port="$(hy2_conf_port' "${REPO_ROOT}/lib/hy2.sh" || exit 1
        rm -rf -- "${tmp}"
    )
}

t_purge_path_guard() {
    (
        # shellcheck disable=SC1091
        source "${REPO_ROOT}/manage.sh" || exit 1
        export XRAY_TEST_MODE=1
        DSH_STATE_DIR="/root/../etc" expect_fail _validate_purge_state_dir || exit 1
        local tmp; tmp="$(mktemp -d)"
        ln -s "${tmp}" "${tmp}/link"
        DSH_STATE_DIR="${tmp}/link" expect_fail _validate_purge_state_dir || exit 1
        DSH_STATE_DIR="${tmp}/state" _validate_purge_state_dir || exit 1
        rm -rf -- "${tmp}"
        exit 0
    )
}

t_gpg_signer_fingerprint() {
    command -v gpg >/dev/null 2>&1 || return 77
    (
        local d fpr
        d="$(mktemp -d)"
        export GNUPGHOME="${d}/gh"; mkdir -p "${GNUPGHOME}"; chmod 700 "${GNUPGHOME}"
        gpg --batch --pinentry-mode loopback --passphrase '' --quick-gen-key 'Test Signer <t@example>' ed25519 sign 1d >/dev/null 2>&1 || exit 77
        printf 'x\n' > "${d}/f"
        gpg --batch --yes --armor --detach-sign "${d}/f" >/dev/null 2>&1 || exit 77
        fpr="$(gpg --with-colons --list-keys 2>/dev/null | awk -F: '/^fpr/{print $10; exit}')"
        # 钉死不匹配时必须失败
        if gpg --status-fd 1 --verify "${d}/f.asc" "${d}/f" 2>/dev/null | grep -q 'VALIDSIG 8E25C6FC8FA01719137FAAE6BC9AF5236E467872'; then
            false
        fi
        # 实际指纹必须能匹配
        gpg --status-fd 1 --verify "${d}/f.asc" "${d}/f" 2>/dev/null | grep -q "VALIDSIG ${fpr}" || false
        # 两个入口都必须做 VALIDSIG 校验
        grep -q 'VALIDSIG' "${REPO_ROOT}/tools/dsh-bootstrap.sh" || false
        grep -q 'VALIDSIG' "${REPO_ROOT}/.github/workflows/ci.yml" || false
        rm -rf -- "${d}"
    )
}

# ---- 1.4.3 regression tests -------------------------------------------
# The three "claims success without verifying" paths fixed in 1.4.3:
# HY2 snapshot restore, sshd auth rollback, and the 10-minute auth timer.
# They are written against the failure modes the review found, so a
# regression re-opens them.

t_hy2_snapshot_restore_verified() {
    # HY2 restore must verify meta.txt before touching live files, and must
    # only report success when the service actually comes back. Before 1.4.3
    # it copied blindly and printed "已从快照恢复" after `start || true`.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    local tmp snap out rc live_before
    tmp="$(mktemp -d)" || return 1
    export HY2_BIN="${tmp}/bin/hysteria"
    export HY2_CONF_DIR="${tmp}/etc/hysteria"
    export HY2_CONF="${HY2_CONF_DIR}/config.yaml"
    export HY2_CERT="${HY2_CONF_DIR}/cert.pem"
    export HY2_KEY="${HY2_CONF_DIR}/key.pem"
    export HY2_UNIT_DIR="${tmp}/units"
    export HY2_UNIT="${HY2_UNIT_DIR}/hysteria-server.service"
    export HY2_MARKER="${HY2_CONF_DIR}/.managed-by-hy2addon"
    export HY2_SNAPSHOT_PARENT="${tmp}/snapshots"
    export HY2_USER=root
    mkdir -p "${HY2_CONF_DIR}" "${HY2_UNIT_DIR}" "${HY2_SNAPSHOT_PARENT}" "${tmp}/bin"
    printf '#!/usr/bin/env bash\necho v2.0.0\n' > "${HY2_BIN}"
    chmod 755 "${HY2_BIN}"
    printf 'listen: :443\npassword: PLACEHOLDER-HY2-PASSWORD\n' > "${HY2_CONF}"
    : > "${HY2_MARKER}"

    export XRAY_TEST_HY2_SERVICE_STATE=active
    snap="$(hy2_snapshot_create 2>/dev/null)" || return 1
    [[ -f "${snap}/meta.txt" ]] || return 1
    grep -q '^binary_sha256=[0-9a-f]' "${snap}/meta.txt" || return 1
    grep -q '^config_sha256=[0-9a-f]' "${snap}/meta.txt" || return 1

    # 1) Payload no longer matches meta.txt: refuse, live files untouched.
    printf '# tampered\n' >> "${snap}/config.yaml"
    live_before="$(sha256sum "${HY2_CONF}" | cut -d' ' -f1)"
    out="$(hy2_snapshot_restore "${snap}" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'SHA256 不符' || return 1
    [[ "$(sha256sum "${HY2_CONF}" | cut -d' ' -f1)" == "${live_before}" ]] || return 1

    # 2) No meta.txt at all: also refused.
    rm -f "${snap}/meta.txt"
    expect_fail hy2_snapshot_restore "${snap}" || return 1

    # 3) A good snapshot restores, and the service is verified active.
    snap="$(hy2_snapshot_create 2>/dev/null)" || return 1
    printf 'listen: :443\npassword: CHANGED-BY-HAND\n' > "${HY2_CONF}"
    hy2_snapshot_restore "${snap}" >/dev/null 2>&1 || return 1
    grep -q 'PLACEHOLDER-HY2-PASSWORD' "${HY2_CONF}" || return 1

    # 3b) Service active but the UDP port never binds: not verified either.
    export XRAY_TEST_HY2_SERVICE_STATE=active XRAY_TEST_HY2_LISTENING=0
    out="$(hy2_snapshot_restore "${snap}" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q '未监听' || return 1
    export XRAY_TEST_HY2_LISTENING=1

    # 3c) cert/key/unit are covered too: a tampered cert must be refused.
    echo cert > "${HY2_CERT}"
    echo key > "${HY2_KEY}"
    echo "# unit" > "${HY2_UNIT}"
    snap="$(hy2_snapshot_create 2>/dev/null)" || return 1
    grep -qE '^cert_sha256=[0-9a-f]{64}$' "${snap}/meta.txt" || return 1
    grep -qE '^key_sha256=[0-9a-f]{64}$' "${snap}/meta.txt" || return 1
    grep -qE '^unit_sha256=[0-9a-f]{64}$' "${snap}/meta.txt" || return 1
    echo tampered >> "${snap}/cert.pem"
    expect_fail hy2_snapshot_restore "${snap}" || return 1
    snap="$(hy2_snapshot_create 2>/dev/null)" || return 1
    echo tampered >> "${snap}/${HY2_SERVICE}.service"
    expect_fail hy2_snapshot_restore "${snap}" || return 1

    # Fresh, intact snapshot for the remaining checks.
    snap="$(hy2_snapshot_create 2>/dev/null)" || return 1

    # 4) Service does not come back: the restore must fail, not claim success.
    printf 'listen: :443\npassword: CHANGED-AGAIN\n' > "${HY2_CONF}"
    export XRAY_TEST_HY2_SERVICE_STATE=inactive
    out="$(hy2_snapshot_restore "${snap}" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q '服务未启动' || return 1
    printf '%s' "${out}" | grep -q '已从快照恢复并验证' && return 1
    export XRAY_TEST_HY2_SERVICE_STATE=active

    rm -rf -- "${tmp}"
    return 0
}

t_hy2_rollback_honest_failure() {
    # A failed HY2 change must say ROLLBACK FAILED when the restore cannot be
    # verified, never "已回滚".
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    local tmp snap out rc
    tmp="$(mktemp -d)" || return 1
    export HY2_BIN="${tmp}/bin/hysteria"
    export HY2_CONF_DIR="${tmp}/etc/hysteria"
    export HY2_CONF="${HY2_CONF_DIR}/config.yaml"
    export HY2_CERT="${HY2_CONF_DIR}/cert.pem"
    export HY2_KEY="${HY2_CONF_DIR}/key.pem"
    export HY2_UNIT_DIR="${tmp}/units"
    export HY2_UNIT="${HY2_UNIT_DIR}/hysteria-server.service"
    export HY2_MARKER="${HY2_CONF_DIR}/.managed-by-hy2addon"
    export HY2_SNAPSHOT_PARENT="${tmp}/snapshots"
    export HY2_USER=root
    mkdir -p "${HY2_CONF_DIR}" "${HY2_UNIT_DIR}" "${HY2_SNAPSHOT_PARENT}" "${tmp}/bin"
    printf '#!/usr/bin/env bash\necho v2.0.0\n' > "${HY2_BIN}"
    chmod 755 "${HY2_BIN}"
    printf 'listen: :443\n' > "${HY2_CONF}"

    export XRAY_TEST_HY2_SERVICE_STATE=inactive
    snap="$(hy2_snapshot_create 2>/dev/null)" || return 1
    out="$(hy2_rollback_after_failure "${snap}" "测试失败" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'ROLLBACK FAILED' || return 1
    printf '%s' "${out}" | grep -q '已回滚' && return 1

    # No snapshot at all: say so instead of silently doing nothing.
    out="$(hy2_rollback_after_failure "" "测试失败" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q '无法自动回滚' || return 1

    rm -rf -- "${tmp}"
    return 0
}

t_snapshot_params_roundtrip() {
    # A snapshot must carry node.params and restore it with the config; the
    # 1.4.2 menu rollback restored config.json but left the params behind,
    # so the share link and the live node disagreed afterwards.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/backup.sh"
    local d="${SANDBOX}/params-roundtrip" snap saved_parent
    saved_parent="${SNAPSHOT_PARENT}"
    mkdir -p "${d}"
    SNAPSHOT_PARENT="${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.9" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    snap="$(snapshot_create)" || return 1
    [[ -f "${snap}/node.params" ]] || return 1
    grep -q '^params_sha256=[0-9a-f]' "${snap}/meta.txt" || return 1

    # Diverge the live state, then roll back: both payloads must return.
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.77" "8443" "other.example" "other.example:443" "vision" || return 1
    snapshot_restore "${snap}" full || return 1
    grep -q '^host=203.0.113.9$' "${NODE_PARAMS_FILE}" || return 1
    [[ "$(stat -c %a "${NODE_PARAMS_FILE}")" == "600" ]] || return 1

    # A tampered params file is refused like a tampered config.
    printf 'host=198.51.100.1\n' >> "${snap}/node.params"
    expect_fail snapshot_restore "${snap}" full || return 1
    SNAPSHOT_PARENT="${saved_parent}"
    return 0
}

t_snapshot_legacy_meta() {
    # Snapshots written before 1.4.3 have no params_sha256 and no
    # node.params: they stay restorable (legacy), but a snapshot that HAS
    # node.params without the matching hash line is refused.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/backup.sh"
    local d="${SANDBOX}/legacy-meta" snap saved_parent out
    saved_parent="${SNAPSHOT_PARENT}"
    mkdir -p "${d}"
    SNAPSHOT_PARENT="${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    snap="$(snapshot_create)" || return 1
    rm -f "${snap}/node.params"
    grep -v '^params_sha256=' "${snap}/meta.txt" > "${snap}/meta.txt.new"
    mv "${snap}/meta.txt.new" "${snap}/meta.txt"
    out="$(snapshot_restore "${snap}" full 2>&1)" || return 1
    printf '%s' "${out}" | grep -q 'predates params capture' || return 1

    # params file present but unrecorded -> fail closed.
    printf 'host=203.0.113.9\n' > "${snap}/node.params"
    expect_fail snapshot_restore "${snap}" full || return 1
    SNAPSHOT_PARENT="${saved_parent}"
    return 0
}

t_auth_rollback_honest_failure() {
    # cmd_auth_rollback used `cp ... || true` and always printed success.
    # A missing backup or a failed copy must return non-zero and say so.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    local tmp out rc
    tmp="$(mktemp -d)" || return 1
    export XRAY_TEST_AUTH_STATE="${tmp}/auth.state"

    printf 'pending\nbak_main=%s\nbak_list=\n' "${tmp}/sshd_config.bak-20260101-000000" > "${XRAY_TEST_AUTH_STATE}"
    out="$(cmd_auth_rollback 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q '恢复 sshd 备份失败' || return 1
    grep -q '^rolled_back_failed' "${XRAY_TEST_AUTH_STATE}" || return 1

    # Happy path: the original file is restored and the state says rolled_back.
    printf 'PasswordAuthentication yes\n' > "${tmp}/sshd_config.bak-20260101-000001"
    printf 'PasswordAuthentication no\n' > "${tmp}/sshd_config"
    printf 'pending\nbak_main=%s\nbak_list=\n' "${tmp}/sshd_config.bak-20260101-000001" > "${XRAY_TEST_AUTH_STATE}"
    cmd_auth_rollback >/dev/null 2>&1 || return 1
    grep -q '^PasswordAuthentication yes$' "${tmp}/sshd_config" || return 1
    grep -q '^rolled_back$' "${XRAY_TEST_AUTH_STATE}" || return 1

    rm -rf -- "${tmp}"
    return 0
}

t_auth_timer_fail_closed() {
    # If the 10-minute rollback timer cannot be created, the safety net is
    # gone: auth_timer_start must fail loudly and leave no "pending" state
    # that would make the next menu 1 look protected.
    command -v systemd-run >/dev/null 2>&1 && return 77
    local tmp out rc
    tmp="$(mktemp -d)" || return 1
    out="$(env -u XRAY_TEST_MODE DSH_STATE_DIR="${tmp}" \
        bash -c 'source "'"${REPO_ROOT}"'/manage.sh"; auth_timer_start /tmp/none.bak-20260101-000000 /tmp/none2.bak-20260101-000000' 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'no automatic rollback' || return 1
    [[ -f "${tmp}/auth-rollback.state" ]] && return 1
    rm -rf -- "${tmp}"
    return 0
}


t_build_reproducible_flags() {
    # A verifier building the same tag under a different umask must get the
    # published hash: sorted names, fixed mtime/owner and NORMALIZED MODES.
    # tools/ exists only in a repo checkout; in the released tarball there is
    # no build script to inspect, so this check simply does not apply.
    local f="${REPO_ROOT}/tools/build-release.sh"
    [[ -f "${f}" ]] || return 0
    grep -q -- '--sort=name' "${f}" || return 1
    grep -q -- '--mtime=' "${f}" || return 1
    grep -q -- '--owner=0' "${f}" || return 1
    grep -q -- '--numeric-owner' "${f}" || return 1
    grep -q -- "--mode='u+rwX,go+rX,go-w'" "${f}" || return 1
    grep -q 'gzip -n' "${f}" || return 1
    return 0
}

t_smoke_reality_only() {
    # A Reality-only machine is a supported install. HY2 checks must be
    # SKIPPED there (users read FAIL as "my install is broken"), while a
    # HY2 install that is present but broken must still FAIL.
    local d="${SANDBOX}/smoke-ro" out smoke
    # In a repo checkout the script lives in tools/; a released tarball ships
    # it at the top level.
    smoke="${REPO_ROOT}/tools/smoke-remote.sh"
    [[ -f "${smoke}" ]] || smoke="${REPO_ROOT}/smoke-remote.sh"
    [[ -f "${smoke}" ]] || return 77
    mkdir -p "${d}/bin" "${d}/tool"
    cat > "${d}/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *is-active*--quiet*xray*) exit 0 ;;
  *is-active*--quiet*hysteria*) exit 1 ;;
  *) exit 1 ;;
esac
STUB
    cat > "${d}/bin/ss" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  -tln) printf 'LISTEN 0 128 *:443 *:*\n' ;;
  *) : ;;
esac
STUB
    chmod 755 "${d}/bin/systemctl" "${d}/bin/ss"
    printf '#!/usr/bin/env bash\n' > "${d}/launcher"
    chmod 755 "${d}/launcher"

    out="$(PATH="${d}/bin:${PATH}" LAUNCHER="${d}/launcher" TOOL_DIR="${d}/tool" \
        HY2_BIN="${d}/none/hysteria" HY2_CONF="${d}/none/c.yaml" \
        HY2_CONF_DIR="${d}/none" HY2_MARKER="${d}/none/marker" \
        HY2_UNIT_FILE="${d}/none/unit" \
        bash "${smoke}" 2>&1)"
    printf '%s' "${out}" | grep -q 'HY2 未安装' || return 1
    printf '%s' "${out}" | grep -qE '^FAIL  .*hy2' && return 1
    printf '%s' "${out}" | grep -q '^FAIL  UDP 443' && return 1

    # Same machine, but this time the add-on IS installed yet unhealthy.
    : > "${d}/marker"
    out="$(PATH="${d}/bin:${PATH}" LAUNCHER="${d}/launcher" TOOL_DIR="${d}/tool" \
        HY2_BIN="${d}/none/hysteria" HY2_CONF="${d}/none/c.yaml" \
        HY2_CONF_DIR="${d}/none" HY2_MARKER="${d}/marker" \
        HY2_UNIT_FILE="${d}/none/unit" \
        bash "${smoke}" 2>&1)"
    printf '%s' "${out}" | grep -qE '^FAIL  hy2 服务' || return 1
    return 0
}

t_snapshot_units_geodata() {
    # Units and geodata are part of the rollback payload: a tampered unit or
    # geodata file must be refused like a tampered config (1.4.5).
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/backup.sh"
    local d="${SANDBOX}/units-geo" snap saved_parent out
    saved_parent="${SNAPSHOT_PARENT}"
    mkdir -p "${d}" "${XRAY_UNIT_DIR}" "${XRAY_SHARE_DIR}"
    SNAPSHOT_PARENT="${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    printf '# unit\n' > "${XRAY_UNIT_DIR}/xray.service"
    printf '# template\n' > "${XRAY_UNIT_DIR}/xray@.service"
    printf 'geoip-placeholder\n' > "${XRAY_SHARE_DIR}/geoip.dat"

    snap="$(snapshot_create)" || return 1
    grep -qE '^units_sha256=[0-9a-f]{64}$' "${snap}/meta.txt" || return 1
    grep -qE '^geodata_sha256=[0-9a-f]{64}$' "${snap}/meta.txt" || return 1

    # Tampered unit -> refuse before touching anything.
    printf '# tampered\n' >> "${snap}/xray.service"
    expect_fail snapshot_restore "${snap}" full || return 1

    # Tampered geodata -> refuse too.
    snap="$(snapshot_create)" || return 1
    printf 'tampered\n' >> "${snap}/share-xray/geoip.dat"
    expect_fail snapshot_restore "${snap}" full || return 1

    # Removing only ONE digest line must not disable the OTHER check.
    snap="$(snapshot_create)" || return 1
    printf '# tampered\n' >> "${snap}/xray.service"
    grep -vE '^geodata_sha256=' "${snap}/meta.txt" > "${snap}/meta.new"
    mv "${snap}/meta.new" "${snap}/meta.txt"
    expect_fail snapshot_restore "${snap}" full || return 1

    # Legacy snapshots (no digest lines at all) stay restorable, with warnings.
    snap="$(snapshot_create)" || return 1
    grep -vE '^(units|geodata)_sha256=' "${snap}/meta.txt" > "${snap}/meta.new"
    mv "${snap}/meta.new" "${snap}/meta.txt"
    out="$(snapshot_restore "${snap}" full 2>&1)" || return 1
    printf '%s' "${out}" | grep -q 'no units_sha256' || return 1
    printf '%s' "${out}" | grep -q 'no geodata_sha256' || return 1

    # A full restore of a snapshot without a binary must fail, not warn.
    snap="$(snapshot_create)" || return 1
    rm -f "${snap}/xray.bin"
    printf 'binary_sha256=none\n' >> "${snap}/meta.txt"
    expect_fail snapshot_restore "${snap}" full || return 1
    SNAPSHOT_PARENT="${saved_parent}"
    return 0
}

t_bbr_status_semantics() {
    # Runtime bbr/fq that DSH never persisted used to print "NOT effective"
    # directly under "congestion: bbr / qdisc: fq". The two states are now
    # reported separately and neither contradicts the other.
    local out rc
    bbr_test_setup || return 1
    printf 'congestion=bbr\nqdisc=fq\n' > "${FAKE_SYSCTL_STATE}"
    out="$(bbr_status 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'runtime        : ACTIVE' || return 1
    printf '%s' "${out}" | grep -q 'persist        : ABSENT' || return 1
    printf '%s' "${out}" | grep -q 'NOT persisted by DSH' || return 1
    printf '%s' "${out}" | grep -qi 'not effective' && return 1

    bbr_enable >/dev/null 2>&1 || return 1
    out="$(bbr_status 2>&1)" || return 1
    printf '%s' "${out}" | grep -q 'runtime        : ACTIVE' || return 1
    printf '%s' "${out}" | grep -q 'persist        : PRESENT' || return 1
    printf '%s' "${out}" | grep -q 'effective and persisted' || return 1
    return 0
}


t_render_config_perms() {
    # The config holds the Reality private key: it must be 0600 from the
    # moment it hits disk (not only after a later migrate_permissions), and a
    # failed write must fail instead of leaving a truncated config.
    source "${REPO_ROOT}/lib/node.sh"
    local d="${SANDBOX}/render-perms"
    mkdir -p "${d}"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${d}/config.json" || return 1
    [[ "$(stat -c '%a' "${d}/config.json")" == "600" ]] || return 1
    grep -q '"inbounds"' "${d}/config.json" || return 1
    # Unwritable target: must fail, and must not leave a temp file behind.
    expect_fail render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${d}/missing/config.json" || return 1
    local leftovers
    leftovers="$(find "${d}" -name '*.tmp.*' | wc -l)"
    [[ "${leftovers}" -eq 0 ]] || return 1
    return 0
}

t_installer_pin_gate() {
    # XRAY_INSTALLER_SHA256 is a TEST override: in production the pinned hash
    # must win, or an env var could disable the installer hash check.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/download.sh"
    local saved out
    saved="$(installer_pinned_hash)"
    [[ "${saved}" == "${INSTALLER_PINNED_SHA256}" ]] || return 1
    out="$(XRAY_INSTALLER_SHA256=deadbeef installer_pinned_hash)"
    [[ "${out}" == "deadbeef" ]] || return 1
    out="$(env -u XRAY_TEST_MODE XRAY_INSTALLER_SHA256=deadbeef bash -c "source '${REPO_ROOT}/lib/download.sh'; installer_pinned_hash" 2>/dev/null)"
    [[ "${out}" == "${INSTALLER_PINNED_SHA256}" ]] || return 1
    return 0
}

t_perm_binary_audit() {
    # The header promises "binary 755 root:root"; the audit now really checks
    # it, and migrate repairs it.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/lib/perm.sh"
    chmod 644 "${XRAY_BIN}"
    expect_fail validate_permissions || return 1
    migrate_permissions >/dev/null 2>&1 || return 1
    [[ "$(stat -c '%a' "${XRAY_BIN}")" == "755" ]] || return 1
    validate_permissions >/dev/null 2>&1 || return 1
    return 0
}

t_diagnose_uses_node_port() {
    # A node on a non-default port must be diagnosed on THAT port: the
    # loopback client config used to hard-code 443 and report a healthy node
    # as FAILED.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/diagnose.sh"
    local cfg="${SANDBOX}/loopback-8443.json"
    build_loopback_client_config "${cfg}" "PLACEHOLDER-UUID" "sni.example" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" "vision" 20001 8443 || return 1
    grep -q '"port": 8443' "${cfg}" || return 1
    grep -q '"port": 443' "${cfg}" && return 1
    # The source must not hard-code the node port anywhere.
    grep -q '"port": 443, "users"' "${REPO_ROOT}/diagnose.sh" && return 1
    # The message must interpolate the port, not print "${node_port}".
    grep -qF '127.0.0.1:${node_port}' "${REPO_ROOT}/diagnose.sh" && return 1
    return 0
}

t_upgrade_requires_listening() {
    # systemctl restart returns 0 for a Type=simple unit even if the process
    # dies immediately: an upgrade must not claim success unless the node port
    # actually listens.
    source "${REPO_ROOT}/lib/service.sh"
    download_core() {
        local destdir="$3" fakezip
        fakezip="${destdir}/Xray-linux-64.zip"
        printf 'fake-zip' > "${fakezip}"
        printf 'fake-dgst' > "${fakezip}.dgst"
        printf '%s' "${fakezip}"
    }
    local target="26.10.21"
    # Earlier tests may have left the fake core on this version already.
    [[ "$(current_version)" == "${target}" ]] && target="26.3.27"
    export FAKE_TARGET_VERSION="${target}" XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.9" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    export XRAY_TEST_LISTEN_PORTS=""
    local out rc
    out="$(upgrade_core "${target}" "${SANDBOX}/fake-installer.sh" 2>&1)" && rc=0 || rc=$?
    export XRAY_TEST_LISTEN_PORTS="443"
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'not listening' || return 1
    if printf '%s' "${out}" | grep -q 'upgrade complete'; then return 1; fi
    return 0
}

t_uninstall_args() {
    # --yes/--purge exist so a scripted SSH call does not hang on confirm().
    source "${REPO_ROOT}/manage.sh"
    expect_fail cmd_uninstall --bogus || return 1
    return 0
}


t_params_file_mode() {
    # node.params holds the Reality private key: 0600 from creation, even
    # under a 022 umask.
    source "${REPO_ROOT}/lib/node.sh"
    local old_umask
    old_umask="$(umask)"
    umask 022
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.9" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    umask "${old_umask}"
    [[ "$(stat -c '%a' "${NODE_PARAMS_FILE}")" == "600" ]] || return 1
    return 0
}

t_install_preserve_requires_params() {
    # A leftover valid config with no node.params used to end with
    # "install state OK" even though no share link could be produced:
    # verify_listening("") treats an empty port as "nothing to check".
    export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
    mkdir -p "${LOGROTATE_DIR}"
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    export XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    rm -f "${NODE_PARAMS_FILE}"
    local out rc
    out="$(handle_already_installed 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'node.params is missing' || return 1
    printf '%s' "${out}" | grep -q 'install state OK' && return 1
    return 0
}


t_prompt_with_default() {
    # The prompt must go to stderr: callers capture the value with $(...).
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    local out
    out="$(printf '8443\n' | prompt_with_default "Port" "443" 2>/dev/null)"
    [[ "${out}" == "8443" ]] || return 1
    out="$(printf '\n' | prompt_with_default "Port" "443" 2>/dev/null)"
    [[ "${out}" == "443" ]] || return 1
    return 0
}

t_install_version_requires_upgrade() {
    # An installed machine must not accept a different version and report OK.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/install.sh"
    export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
    mkdir -p "${LOGROTATE_DIR}"
    export AUTO_INSTALL=1 XRAY_TEST_LISTEN_PORTS=""
    local cur out rc
    cur="$(current_version)"
    [[ -n "${cur}" ]] || return 1
    out="$(main "26.99.99" 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'does not upgrade' || return 1
    printf '%s' "${out}" | grep -q 'install state OK' && return 1
    return 0
}

t_auth_requires_sshd_restart() {
    # A failed restart must not be reported as "完成": the daemon may be down.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    local d="${SANDBOX}/auth-restart"
    mkdir -p "${d}/sshd_config.d"
    printf 'PasswordAuthentication yes\n' > "${d}/sshd_config"
    printf 'PasswordAuthentication yes\n' > "${d}/sshd_config.d/10-x.conf"
    : > "${d}/authorized_keys"
    export XRAY_TEST_SSHD_CONFIG="${d}/sshd_config" \
           XRAY_TEST_SSHD_DIR="${d}/sshd_config.d" \
           XRAY_TEST_AUTH_KEYS="${d}/authorized_keys" \
           XRAY_TEST_AUTH_STATE="${d}/auth.state"
    local key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILZv0SN+k8sS2P0tc/+vyt3FYh8wQefXeDavOG/hOtXh test@example"
    local out rc
    out="$(printf '%s\nyes\n' "${key}" | XRAY_TEST_SSHD_RESTART=fail cmd_auth 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'restart FAILED' || return 1
    printf '%s' "${out}" | grep -q '更改完成' && return 1
    # The success path must still work with the default hook.
    out="$(printf '%s\nyes\n' "${key}" | cmd_auth 2>&1)" || return 1
    printf '%s' "${out}" | grep -q '更改完成' || return 1
    return 0
}

t_auth_restart_failure_recovers_daemon() {
    # 1.4.10 H2 gap: when the restart fails, restoring the backups is not
    # enough — the daemon may be left stopped, so the operator closes the
    # session and is locked out. After a failed restart the code must make a
    # best-effort restart attempt (never reporting success). The attempt is
    # recorded through the test hook instead of touching the real daemon.
    # shellcheck disable=SC1091
    source "${REPO_ROOT}/manage.sh"
    local d="${SANDBOX}/auth-restart-recover"
    mkdir -p "${d}/sshd_config.d"
    printf 'PasswordAuthentication yes\n' > "${d}/sshd_config"
    printf 'PasswordAuthentication yes\n' > "${d}/sshd_config.d/10-x.conf"
    : > "${d}/authorized_keys"
    export XRAY_TEST_SSHD_CONFIG="${d}/sshd_config" \
           XRAY_TEST_SSHD_DIR="${d}/sshd_config.d" \
           XRAY_TEST_AUTH_KEYS="${d}/authorized_keys" \
           XRAY_TEST_AUTH_STATE="${d}/auth.state" \
           XRAY_TEST_SSHD_RESTART_LOG="${d}/restart.attempt"
    local key="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILZv0SN+k8sS2P0tc/+vyt3FYh8wQefXeDavOG/hOtXh test@example"
    local out rc
    out="$(printf '%s\nyes\n' "${key}" | XRAY_TEST_SSHD_RESTART=fail cmd_auth 2>&1)" && rc=0 || rc=$?
    # ① failure is reported as failure
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q '重启' || return 1
    # ② the previous auth state is really back (main file and drop-in)
    grep -qx 'PasswordAuthentication yes' "${d}/sshd_config" || return 1
    grep -qx 'PasswordAuthentication yes' "${d}/sshd_config.d/10-x.conf" || return 1
    # ③ no rollback timer was started for a change that never happened
    [[ ! -f "${d}/auth.state" ]] || return 1
    # ④ a best-effort restart was attempted, so the daemon is not left down
    [[ -s "${d}/restart.attempt" ]] || return 1
    return 0
}

t_manage_requires_root() {
    # Any manage.sh subcommand must be refused at the entry when not root.
    local d="${SANDBOX}/mroot"
    mkdir -p "${d}"
    cp -a "${REPO_ROOT}/manage.sh" "${d}/manage.sh"
    cp -a "${REPO_ROOT}/lib" "${d}/lib"
    cp -a "${REPO_ROOT}/DSH_VERSION" "${REPO_ROOT}/VERSION" "${REPO_ROOT}/DSH_CODENAME" "${d}/" 2>/dev/null || true
    chmod -R a+rX "${d}"
    local run=""
    if command -v setpriv >/dev/null 2>&1; then
        run="setpriv --reuid=65534 --regid=65534 --clear-groups"
    elif command -v su >/dev/null 2>&1 && id nobody >/dev/null 2>&1; then
        run="su -s /bin/sh nobody -c"
    else
        return 77
    fi
    local out rc
    if [[ "${run}" == "su -s /bin/sh nobody -c" ]]; then
        out="$(su -s /bin/sh nobody -c "bash '${d}/manage.sh' help" 2>&1)" && rc=0 || rc=$?
    else
        out="$(${run} bash "${d}/manage.sh" help 2>&1)" && rc=0 || rc=$?
    fi
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -qi 'root' || return 1
    return 0
}


t_rollback_protects_target() {
    # Taking the pre-rollback snapshot must not prune the snapshot we are
    # about to restore (1.4.8 self-destruct on older snapshots).
    source "${REPO_ROOT}/lib/service.sh"
    export XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.9" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    local i
    for i in 1 2 3 4; do
        snapshot_create >/dev/null 2>&1 || return 1
        sleep 1
    done
    local target
    target="$(snapshot_list | tail -1)"
    [[ -n "${target}" && -d "${target}" ]] || return 1
    rollback_core "${target}" >/dev/null 2>&1 || return 1
    [[ -d "${target}" ]] || return 1
    # CLI users pass the path WITHOUT a trailing slash: that form must be
    # protected too (snapshot_list emits slashes; comparison must normalize).
    local i2
    for i2 in 1 2 3 4; do
        snapshot_create >/dev/null 2>&1 || return 1
        sleep 1
    done
    local target2
    target2="$(snapshot_list | tail -1)"
    target2="${target2%/}"
    rollback_core "${target2}" >/dev/null 2>&1 || return 1
    [[ -d "${target2}" ]] || return 1
    return 0
}

t_restore_dropin() {
    # Drop-ins must be restored as CONTENTS (no nested dir) and stale live
    # drop-ins absent from the snapshot must be removed.
    source "${REPO_ROOT}/lib/backup.sh"
    mkdir -p "${XRAY_UNIT_DIR}/xray.service.d"
    printf '# A\n' > "${XRAY_UNIT_DIR}/xray.service.d/10-a.conf"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "sni.example" "443" "vision" "www.apple.com:443" "${XRAY_CONF}" || return 1
    local snap
    snap="$(snapshot_create)" || return 1
    rm -f "${XRAY_UNIT_DIR}/xray.service.d/10-a.conf"
    printf '# B\n' > "${XRAY_UNIT_DIR}/xray.service.d/99-stale.conf"
    snapshot_restore "${snap}" full >/dev/null 2>&1 || return 1
    [[ -f "${XRAY_UNIT_DIR}/xray.service.d/10-a.conf" ]] || return 1
    [[ -f "${XRAY_UNIT_DIR}/xray.service.d/99-stale.conf" ]] && return 1
    [[ -d "${XRAY_UNIT_DIR}/xray.service.d/xray.service.d" ]] && return 1
    # A snapshot with no drop-ins restores to "no drop-ins".
    rm -rf "${XRAY_UNIT_DIR}/xray.service.d"
    snap="$(snapshot_create)" || return 1
    mkdir -p "${XRAY_UNIT_DIR}/xray.service.d"
    printf '# C\n' > "${XRAY_UNIT_DIR}/xray.service.d/50-c.conf"
    snapshot_restore "${snap}" full >/dev/null 2>&1 || return 1
    [[ -f "${XRAY_UNIT_DIR}/xray.service.d/50-c.conf" ]] && return 1
    return 0
}

t_host_validation() {
    # All three host sources must be validated before a link is printed.
    source "${REPO_ROOT}/install.sh"
    export LOGROTATE_DIR="${SANDBOX}/logrotate.d"
    mkdir -p "${LOGROTATE_DIR}"
    validate_host "203.0.113.7" || return 1
    validate_host "example.com" || return 1
    validate_host "sub.example.co" || return 1
    expect_fail validate_host "bad host with spaces" || return 1
    expect_fail validate_host "300.1.1.1" || return 1
    expect_fail validate_host "no-dot-host" || return 1
    expect_fail validate_host "-bad.example.com" || return 1

    export XRAY_TEST_LISTEN_PORTS=""
    # 1) env override
    AUTO_INSTALL=1 XRAY_NODE_HOST="bad host" expect_fail node_setup || return 1
    # 2) preserved params
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "bad host" "443" "sni.example" "www.apple.com:443" "vision" || return 1
    AUTO_INSTALL=1 expect_fail node_setup || return 1
    # 3) interactive
    expect_fail bash -c "printf 'bad host\\n\\n\\n\\n\\n' | bash -c 'source \"${REPO_ROOT}/install.sh\"; AUTO_INSTALL=0; node_setup'" || return 1
    # 4) a good host still passes
    AUTO_INSTALL=1 XRAY_NODE_HOST="203.0.113.7" node_setup >/dev/null 2>&1 || return 1
    return 0
}

t_sni_params_atomic() {
    # If params cannot be written, the live config must not stay switched.
    source "${REPO_ROOT}/manage.sh"
    export XRAY_TEST_LISTEN_PORTS="443"
    render_config "PLACEHOLDER-UUID" "PLACEHOLDER-SID" "PLACEHOLDER-PRIVATE-KEY" \
        "old.example" "443" "vision" "old.example:443" "${XRAY_CONF}" || return 1
    write_node_params "PLACEHOLDER-UUID" "TESTPRIVKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" \
        "TESTPUBKEYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" "aabbccdd" \
        "203.0.113.9" "443" "old.example" "old.example:443" "vision" || return 1
    local out rc
    out="$(printf 'yes\n' | XRAY_TEST_PARAMS_RENAME_FAIL=1 cmd_node sni new.example 2>&1)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'node.params' || return 1
    grep -q '"dest": "old.example:443"' "${XRAY_CONF}" || return 1
    grep -q '^sni=old.example$' "${NODE_PARAMS_FILE}" || return 1
    return 0
}

t_uninstall_aborts_without_snapshot() {
    # A failed pre-uninstall snapshot must stop the uninstall, not silently
    # destroy the only recovery path.
    source "${REPO_ROOT}/manage.sh"
    mkdir -p "${TOOL_INSTALL_DIR}"
    : > "${TOOL_INSTALL_DIR}/marker"
    local out rc
    out="$(SNAPSHOT_PARENT=/proc/dsh-impossible cmd_uninstall --yes 2>&1 </dev/null)" && rc=0 || rc=$?
    [[ "${rc}" -ne 0 ]] || return 1
    printf '%s' "${out}" | grep -q 'snapshot FAILED' || return 1
    [[ -f "${TOOL_INSTALL_DIR}/marker" ]] || return 1
    return 0
}

t_hy2_preflight_own_port() {
    # An upgrade runs while HY2 owns UDP 443: that must pass; another owner
    # must still be refused.
    source "${REPO_ROOT}/manage.sh"
    local d="${SANDBOX}/hy2-preflight"
    mkdir -p "${d}"
    export HY2_CONF_DIR="${d}" HY2_MARKER="${d}/.managed-by-hy2addon"
    : > "${HY2_MARKER}"
    # The production detector must not parse a fixed ss column (it differed
    # across ss versions and silently missed an occupied port).
    if grep -q "ss -lun 2>/dev/null | awk" "${REPO_ROOT}/lib/hy2.sh"; then return 1; fi
    grep -q 'ss -ulpn 2>/dev/null | grep -qE' "${REPO_ROOT}/lib/hy2.sh" || return 1
    XRAY_TEST_HY2_PORT_OWNER=self hy2_preflight >/dev/null 2>&1 || return 1
    expect_fail env XRAY_TEST_HY2_PORT_OWNER=other hy2_preflight || return 1
    XRAY_TEST_HY2_PORT_OWNER=none hy2_preflight >/dev/null 2>&1 || return 1
    return 0
}


run_test t_version
run_test t_dgst
run_test t_urlencode
run_test t_config_render
run_test t_share_link
run_test t_backup
run_test t_launcher
run_test t_menu_smoke
run_test t_hy2_link_and_guard
run_test t_hy2_obfs_config_and_link
run_test t_chain_render_and_failclosed
run_test t_chain_parse_uri
run_test t_chain_json_special_chars
run_test t_chain_timer_and_rollback
run_test t_hy2_obfs_random
run_test t_hy2_listening_uses_config_port
run_test t_purge_path_guard
run_test t_gpg_signer_fingerprint
run_test t_banner_top_align
run_test t_diagnose_nocore
run_test t_diagnose_mocked
run_test t_upgrade_rollback
run_test t_upgrade_rollback_honest_failure
run_test t_perm
run_test t_node_auto
run_test t_node_sni
run_test t_archive_xray
run_test t_keypair_formats
# 下面这几组需要一台真实的 Debian 12 + systemd（CI 容器里没有 systemd，
# 也没有真正的 apt 行为）。默认照样跑，只有显式 SKIP_ENV_TESTS=1 才跳过，
# 供 CI 使用；真实机器的验收靠 tools/smoke-remote.sh。
if [[ "${SKIP_ENV_TESTS:-0}" == "1" ]]; then
    printf 'SKIP: 环境类测试（需真实 Debian 12 + systemd）：t_env_check_debian12 t_install_completion t_logrotate_smart_install_apt_*\n'
else
run_test t_env_check_debian12
run_test t_install_completion
fi
run_test t_service_display_state
run_test t_install_repair
run_test t_menu_install_upgrade
run_test t_menu_auth_test
run_test t_firewall
run_test t_logrotate_and_rotated_log
run_test t_loopback_optin
run_test t_loopback_client_config_generation
run_test t_status_enrichment
run_test t_ip_display
run_test t_detect_public_ip
run_test t_release_identity
run_test t_check_update_readme
run_test t_install_repair_fail
run_test t_install_auto_no_repair
run_test t_verify_listening
run_test t_wait_for_listening
run_test t_bbr_module_version_blank
run_test t_bbr_official_version_status
run_test t_bbr_enable_status
run_test t_bbr_rollback_on_tc_failure
run_test t_bbr_legacy_migration
run_test t_bbr_clear_resets_runtime
run_test t_bbr_supported_fail_closed
run_test t_bbr_autoload_module
run_test t_bbr_menu_smoke
run_test t_hy2_sni_validation
run_test t_hy2_masquerade_url
run_test t_test_override_production
run_test t_mirror_protocol
run_test t_hy2_temp_perms
run_test t_build_reproducible_flags
run_test t_smoke_reality_only
run_test t_snapshot_units_geodata
run_test t_bbr_status_semantics
run_test t_render_config_perms
run_test t_installer_pin_gate
run_test t_perm_binary_audit
run_test t_diagnose_uses_node_port
run_test t_upgrade_requires_listening
run_test t_uninstall_args
run_test t_params_file_mode
run_test t_install_preserve_requires_params
run_test t_prompt_with_default
run_test t_install_version_requires_upgrade
run_test t_auth_requires_sshd_restart
run_test t_auth_restart_failure_recovers_daemon
run_test t_manage_requires_root
run_test t_rollback_protects_target
run_test t_restore_dropin
run_test t_host_validation
run_test t_sni_params_atomic
run_test t_uninstall_aborts_without_snapshot
run_test t_hy2_preflight_own_port
run_test t_hy2_snapshot_restore_verified
run_test t_hy2_rollback_honest_failure
run_test t_snapshot_params_roundtrip
run_test t_snapshot_legacy_meta
run_test t_auth_rollback_honest_failure
run_test t_auth_timer_fail_closed
run_test t_node_apply_rollback
run_test t_snapshot_restore_sha_mismatch
run_test t_rollback_honest_failure
run_test t_snapshot_latest_order
run_test t_snapshot_known_good_prune
run_test t_migrate_legacy_state
run_test t_migrate_removes_symlink
run_test t_retire_legacy_tool_dir
run_test t_snapshot_binary_reuse
run_test t_diag_restore_offer
run_test t_sni_precheck
run_test t_logrotate_smart_install_present
if [[ "${SKIP_ENV_TESTS:-0}" != "1" ]]; then
run_test t_logrotate_smart_install_apt_success
run_test t_logrotate_smart_install_apt_failure
fi
run_test t_logrotate_test_mode_no_real_apt
run_test t_uninstall_menu21
run_test t_test_sandbox_isolation

printf '================================\n'
printf 'Tests: %s passed, %s failed, %s skipped\n' "${PASS_COUNT}" "${FAIL_COUNT}" "${SKIP_COUNT}"
if [[ "${FAIL_COUNT}" -gt 0 ]]; then
    exit 1
fi
exit 0
