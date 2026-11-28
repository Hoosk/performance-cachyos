#!/usr/bin/env bash
# Core utilities: configuration, logging, formatting, privileged I/O and backups.

# Global configuration defaults
DRY_RUN="${DRY_RUN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
SWAP_SIZE_GB="${SWAP_SIZE_GB:-auto}"
HIBERNATE_DELAY="${HIBERNATE_DELAY:-2h}"
SLEEP_MODE_PREF="${SLEEP_MODE_PREF:-auto}" # auto | s2idle | deep
CLEAN_DEV="${CLEAN_DEV:-0}"
DISK_SCAN_DONE="${DISK_SCAN_DONE:-0}"
DISK_REPORT_SHOWN="${DISK_REPORT_SHOWN:-0}"

# Managed file paths
UDEV_RULE_FILE="/etc/udev/rules.d/99-standby-optimizer.rules"
SLEEP_DROPIN_DIR="/etc/systemd/sleep.conf.d"
SLEEP_DROPIN_FILE="${SLEEP_DROPIN_DIR}/99-standby-optimizer.conf"
LOGIND_DROPIN_DIR="/etc/systemd/logind.conf.d"
LOGIND_DROPIN_FILE="${LOGIND_DROPIN_DIR}/99-standby-optimizer.conf"
SWAP_MOUNT_DIR="/swap"
SWAP_FILE_PATH="${SWAP_MOUNT_DIR}/swapfile"
SWAP_MARKER="${SWAP_MOUNT_DIR}/.standby-optimizer"
BACKUP_DIR="/var/backups/standby-optimizer"

# Colors
if [[ -t 1 ]]; then
    C_RESET="\033[0m"
    C_BOLD="\033[1m"
    C_DIM="\033[2m"
    C_BLUE="\033[1;34m"
    C_GREEN="\033[1;32m"
    C_YELLOW="\033[1;33m"
    C_RED="\033[1;31m"
    C_CYAN="\033[1;36m"
    C_MAGENTA="\033[1;35m"
else
    C_RESET=""
    C_BOLD=""
    C_DIM=""
    C_BLUE=""
    C_GREEN=""
    C_YELLOW=""
    C_RED=""
    C_CYAN=""
    C_MAGENTA=""
fi

log_section() {
    printf "\n%b=== %s ===%b\n" "${C_BOLD}${C_BLUE}" "$1" "${C_RESET}"
}

log_subsection() {
    printf "\n%b-- %s --%b\n" "${C_BOLD}${C_CYAN}" "$1" "${C_RESET}"
}

log_info() {
    printf "%b[INFO]%b %s\n" "${C_CYAN}" "${C_RESET}" "$1"
}

log_ok() {
    printf "%b[ OK ]%b %s\n" "${C_GREEN}" "${C_RESET}" "$1"
}

log_warn() {
    printf "%b[WARN]%b %s\n" "${C_YELLOW}" "${C_RESET}" "$1"
}

log_err() {
    printf "%b[ERR ]%b %s\n" "${C_RED}" "${C_RESET}" "$1" >&2
}

log_dry() {
    printf "%b[DRY-RUN]%b %s\n" "${C_YELLOW}" "${C_RESET}" "$1"
}

log_kv() {
    printf "  %b%-22s%b %s\n" "${C_DIM}" "$1" "${C_RESET}" "$2"
}

print_rule() {
    printf "%b%s%b\n" "${C_DIM}" "------------------------------------------------------------" "${C_RESET}"
}

confirm_action() {
    local prompt="$1"
    if [[ "${ASSUME_YES}" == "1" || "${DRY_RUN}" == "1" ]]; then
        return 0
    fi
    local reply
    read -r -p "${prompt} [y/N]: " reply
    [[ "${reply}" =~ ^[Yy]$ ]]
}

# Convert a byte count into a human readable string (always base 1024).
fmt_bytes() {
    local bytes="${1:-0}"
    [[ "${bytes}" =~ ^-?[0-9]+$ ]] || bytes=0
    if (( bytes < 0 )); then
        printf "?"
        return 0
    fi
    LC_ALL=C awk -v b="${bytes}" 'BEGIN {
        split("B KiB MiB GiB TiB PiB", u, " ")
        i = 1
        while (b >= 1024 && i < 6) { b /= 1024; i++ }
        if (i == 1) printf "%d %s", b, u[i]
        else printf "%.1f %s", b, u[i]
    }'
}

# Parse human sizes such as "1.5G", "512 MB", "1,2 GiB" into bytes.
parse_human_size() {
    local raw="${1:-}" num unit mult
    raw="$(printf '%s' "${raw}" | sed -E 's/\(.*//; s/,/./g')"
    num="$(printf '%s' "${raw}" | grep -oE '[0-9]+(\.[0-9]+)?' | head -n1 || true)"
    unit="$(printf '%s' "${raw}" | grep -oE '[A-Za-z]+' | head -n1 | tr '[:lower:]' '[:upper:]' || true)"
    if [[ -z "${num}" ]]; then
        printf "0"
        return 0
    fi
    case "${unit}" in
        K|KB|KIB) mult=1024 ;;
        M|MB|MIB) mult=1048576 ;;
        G|GB|GIB) mult=1073741824 ;;
        T|TB|TIB) mult=1099511627776 ;;
        *) mult=1 ;;
    esac
    LC_ALL=C awk -v n="${num}" -v m="${mult}" 'BEGIN { printf "%.0f", n * m }'
}

# Draw a compact usage bar: make_bar <percent> [width]
make_bar() {
    local pct="${1:-0}" width="${2:-24}" filled empty color
    [[ "${pct}" =~ ^[0-9]+$ ]] || pct=0
    (( pct < 0 )) && pct=0
    (( pct > 100 )) && pct=100
    filled=$(( pct * width / 100 ))
    empty=$(( width - filled ))
    color="${C_GREEN}"
    (( pct >= 75 )) && color="${C_YELLOW}"
    (( pct >= 90 )) && color="${C_RED}"
    printf "%b" "${color}"
    printf '%*s' "${filled}" '' | tr ' ' '#'
    printf "%b" "${C_RESET}"
    printf '%*s' "${empty}" '' | tr ' ' '.'
}

dir_size_bytes() {
    local path="$1" out
    [[ -e "${path}" ]] || { printf "0"; return 0; }
    out="$(du -s --block-size=1 -- "${path}" 2>/dev/null | cut -f1 | head -n1 || true)"
    [[ "${out}" =~ ^[0-9]+$ ]] || out=0
    printf "%s" "${out}"
}

path_age_days() {
    local path="$1" mtime
    mtime="$(stat -c %Y -- "${path}" 2>/dev/null || printf "0")"
    [[ "${mtime}" == "0" ]] && { printf "?"; return 0; }
    printf "%d" $(( ( $(date +%s) - mtime ) / 86400 ))
}

is_under_home() {
    local path="$1" home
    home="$(get_target_home)"
    [[ -n "${home}" && "${path}" == "${home}"/* ]]
}

# Execute a command as the invoking (non-root) desktop user.
run_as_user() {
    if [[ "${EUID}" -eq 0 ]]; then
        local usr
        usr="$(get_target_user)"
        if [[ "${usr}" == "root" ]]; then
            "$@"
        else
            sudo -H -u "${usr}" "$@"
        fi
    else
        "$@"
    fi
}

# Execute a command as root (or print it in dry-run mode)
run_priv() {
    if [[ "${DRY_RUN}" == "1" ]]; then
        log_dry "sudo $*"
        return 0
    fi
    if [[ "${EUID}" -eq 0 ]]; then
        "$@"
    else
        ensure_priv_auth
        if sudo -n true 2>/dev/null; then
            sudo "$@"
        else
            sudo -A "$@"
        fi
    fi
}

# Write content via stdin to a root-owned file safely
write_priv_file() {
    local target="$1"
    local content="$2"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log_dry "Write file: ${target}"
        printf "%s\n" "${content}" | sed 's/^/  | /'
        return 0
    fi
    local parent
    parent="$(dirname "${target}")"
    run_priv mkdir -p "${parent}"
    if [[ "${EUID}" -eq 0 ]]; then
        printf "%s\n" "${content}" > "${target}"
    else
        ensure_priv_auth
        if sudo -n true 2>/dev/null; then
            printf "%s\n" "${content}" | sudo tee "${target}" > /dev/null
        else
            printf "%s\n" "${content}" | sudo -A tee "${target}" > /dev/null
        fi
    fi
}

# Append a line to a root-owned file safely without running ensure_priv_auth in a pipe subshell
append_priv_file() {
    local target="$1"
    local content="$2"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log_dry "Append to ${target}: ${content}"
        return 0
    fi
    if [[ "${EUID}" -eq 0 ]]; then
        printf "%s\n" "${content}" >> "${target}"
    else
        ensure_priv_auth
        if sudo -n true 2>/dev/null; then
            printf "%s\n" "${content}" | sudo tee -a "${target}" > /dev/null
        else
            printf "%s\n" "${content}" | sudo -A tee -a "${target}" > /dev/null
        fi
    fi
}

# Remove a path honoring dry-run and user ownership.
remove_path() {
    local path="$1"
    if [[ -z "${path}" ]]; then
        return 1
    fi
    if [[ "${DRY_RUN}" == "1" ]]; then
        log_dry "rm -rf -- ${path}"
        return 0
    fi
    [[ -e "${path}" ]] || return 0
    if [[ "${EUID}" -eq 0 ]]; then
        if is_under_home "${path}"; then
            run_as_user rm -rf -- "${path}"
        else
            rm -rf -- "${path}"
        fi
    else
        if [[ -w "$(dirname "${path}")" ]]; then
            rm -rf -- "${path}"
        else
            ensure_priv_auth
            if sudo -n true 2>/dev/null; then
                sudo rm -rf -- "${path}"
            else
                sudo -A rm -rf -- "${path}"
            fi
        fi
    fi
}

backup_file() {
    local target="$1"
    if [[ ! -f "${target}" ]]; then
        return 0
    fi
    local stamp bname
    stamp="$(date +%Y%m%d_%H%M%S)"
    bname="$(basename "${target}")"
    if [[ "${DRY_RUN}" == "1" ]]; then
        log_dry "Backup ${target} -> ${BACKUP_DIR}/${bname}.${stamp}.bak"
        return 0
    fi
    run_priv mkdir -p "${BACKUP_DIR}"
    run_priv cp -a "${target}" "${BACKUP_DIR}/${bname}.${stamp}.bak"
}
