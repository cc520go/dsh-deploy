# shellcheck shell=bash
# shellcheck disable=SC2034
# lib/ui.sh — 终端色彩。只在交互终端启用；管道、日志、测试自动降级为纯文本。
#
# 规则（2026-12-04 新功能指令 §一）：[[ -t 1 ]] 且未设置 NO_COLOR，且 TERM!=dumb。
# 其它情况所有颜色变量为空串，printf 出来的字节与旧版无颜色时完全一致。

if [[ -t 1 ]] && [[ -z "${NO_COLOR:-}" ]] && [[ "${TERM:-}" != "dumb" ]]; then
    C_RESET=$'\033[0m'
    C_GRAY=$'\033[90m'
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_CYAN=$'\033[36m'
    C_CYAN_B=$'\033[1;36m'
else
    C_RESET=""
    C_GRAY=""
    C_RED=""
    C_GREEN=""
    C_YELLOW=""
    C_CYAN=""
    C_CYAN_B=""
fi

# ui_ok/ui_off/ui_warn/ui_bad: 状态徽章，文本固定，颜色随终端能力。
ui_ok()   { printf '%s%s%s' "${C_GREEN}" "$1" "${C_RESET}"; }
ui_off()  { printf '%s%s%s' "${C_GRAY}"  "$1" "${C_RESET}"; }
ui_warn() { printf '%s%s%s' "${C_YELLOW}" "$1" "${C_RESET}"; }
ui_bad()  { printf '%s%s%s' "${C_RED}"   "$1" "${C_RESET}"; }
