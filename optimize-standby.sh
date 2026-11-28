#!/usr/bin/env bash
# ==============================================================================
# Arch Linux Family Laptop Standby, Power & Disk Optimizer
# Modular CLI tool to diagnose and fix s2idle/S3 battery drain, spurious wakeups,
# PCIe ASPM, hibernation storage and disk space usage.
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=lib/core/common.sh
source "${SCRIPT_DIR}/lib/core/common.sh"
# shellcheck source=lib/core/system.sh
source "${SCRIPT_DIR}/lib/core/system.sh"
# shellcheck source=lib/core/auth.sh
source "${SCRIPT_DIR}/lib/core/auth.sh"
# shellcheck source=lib/disk/scanner.sh
source "${SCRIPT_DIR}/lib/disk/scanner.sh"
# shellcheck source=lib/disk/report.sh
source "${SCRIPT_DIR}/lib/disk/report.sh"
# shellcheck source=lib/disk/cleanup.sh
source "${SCRIPT_DIR}/lib/disk/cleanup.sh"
# shellcheck source=lib/power/telemetry.sh
source "${SCRIPT_DIR}/lib/power/telemetry.sh"
# shellcheck source=lib/power/udev_wakeup.sh
source "${SCRIPT_DIR}/lib/power/udev_wakeup.sh"
# shellcheck source=lib/power/systemd_sleep.sh
source "${SCRIPT_DIR}/lib/power/systemd_sleep.sh"
# shellcheck source=lib/boot/swap_hibernate.sh
source "${SCRIPT_DIR}/lib/boot/swap_hibernate.sh"
# shellcheck source=lib/boot/bootloader.sh
source "${SCRIPT_DIR}/lib/boot/bootloader.sh"

usage() {
    cat <<EOF
Usage: $(basename "$0") [ACTIONS] [OPTIONS]

Modular Arch Linux family (Arch, EndeavourOS, Manjaro, Garuda, CachyOS, ...)
laptop standby, power and disk space optimizer.

Actions:
  --analyze              Full read-only audit (hardware, sleep, wakeups, battery, swap, disk)
  --disk                 Deep disk analysis only (hotspots and reclaimable space)
  --all                  Full pipeline (analyze + clean + udev + swap + systemd + bootloader)
  --clean                Disk analysis followed by interactive cleanup selector
  --clean-dev            Like --clean, also includes Development caches/artifacts in auto mode
  --clean-cargo          Legacy alias for --clean-dev
  --udev                 Apply udev rules (disable spurious I2C/PCIe wakeups, enable Runtime PM)
  --swap                 Create & enable disk swap for hibernation (Btrfs @swap or ext4/XFS)
  --systemd              Configure systemd-logind & systemd-sleep (suspend-then-hibernate)
  --bootloader           Configure PCIe ASPM, sleep mode and resume kernel parameters
  --test-deep            Safe 15-second RTC alarm test of ACPI S3 (deep) sleep
  --setup-keyring        Save/update sudo password in desktop keyring (libsecret / KWallet)
  --clear-keyring        Remove saved sudo password from desktop keyring
  --revert               Revert all managed configurations, rules, drop-ins and swap storage

Options:
  --sleep-mode <mode>    Target sleep mode: s2idle | deep | auto (default: ${SLEEP_MODE_PREF})
  --hibernate-delay <t>  Time in suspend before hibernating to disk (default: ${HIBERNATE_DELAY})
  --swap-size <GB>       Swapfile size in GiB, or 'auto' for hibernation image + 4 GiB (default: ${SWAP_SIZE_GB})
  --dry-run              Preview all commands and file changes without modifying the system
  -y, --yes              Non-interactive mode (assume yes, safe cleanup selection)
  -h, --help             Show this help message

Examples:
  ./$(basename "$0") --setup-keyring
  ./$(basename "$0") --analyze
  ./$(basename "$0") --disk
  ./$(basename "$0") --all --dry-run
  ./$(basename "$0") --clean --clean-dev
  ./$(basename "$0") --all --sleep-mode deep --swap-size auto -y
  ./$(basename "$0") --test-deep
EOF
}

run_power_analysis() {
    analyze_hardware
    analyze_sleep
    analyze_wakeups
    analyze_pcie
    analyze_battery
    analyze_udev_state
    analyze_systemd_sleep
    analyze_swap_hibernate
    analyze_bootloader
}

run_full_analysis() {
    run_power_analysis
    disk_scan
    disk_print_report
}

run_disk_analysis() {
    disk_scan
    disk_print_report
}

run_revert_all() {
    log_section "Reverting Standby Optimizer Changes"
    revert_udev_wakeup
    revert_systemd_sleep
    revert_swap_hibernate
    revert_bootloader
    log_ok "All managed changes have been reverted."
}

interactive_menu() {
    while true; do
        printf "\n%b=============================================================%b\n" "${C_BOLD}${C_BLUE}" "${C_RESET}"
        printf "%b  Arch Linux Standby, Power & Disk Optimizer              %b\n" "${C_BOLD}" "${C_RESET}"
        printf "%b=============================================================%b\n" "${C_BOLD}${C_BLUE}" "${C_RESET}"
        printf "   1) Full system analysis (power + disk)\n"
        printf "   2) Deep disk analysis (hotspots & reclaimable space)\n"
        printf "   3) Disk cleanup (analysis + interactive selector)\n"
        printf "   4) Apply ALL optimizations (clean + udev + swap + systemd + bootloader)\n"
        printf "   5) Optimize standby wakeups & PCI Runtime PM (udev)\n"
        printf "   6) Setup disk swap for hibernation (@swap Btrfs / ext4 / XFS)\n"
        printf "   7) Configure systemd suspend-then-hibernate & sleep mode\n"
        printf "   8) Configure bootloader kernel parameters (GRUB / systemd-boot / Limine)\n"
        printf "   9) Test hardware S3 (deep) sleep for 15 seconds (rtcwake)\n"
        printf "  10) Revert all changes made by this tool\n"
        printf "  11) Setup / update desktop keyring integration (passwordless sudo)\n"
        printf "  12) Clear saved credentials from desktop keyring\n"
        printf "   0) Exit\n"
        printf -- "-------------------------------------------------------------\n"
        local choice=""
        read -r -p "Select an option [0-12]: " choice || exit 0
        case "${choice}" in
            1) run_full_analysis || log_warn "Analysis finished with warnings." ;;
            2) run_disk_analysis || log_warn "Disk analysis finished with warnings." ;;
            3) run_disk_cleanup || log_warn "Disk cleanup did not complete." ;;
            4)
                run_full_analysis || true
                if confirm_action "Proceed with full optimization pipeline?"; then
                    if run_disk_cleanup && apply_udev_wakeup && apply_swap_hibernate && apply_systemd_sleep && apply_bootloader; then
                        log_section "Optimization Complete!"
                        log_ok "All standby, power and disk optimizations have been applied."
                    else
                        log_warn "Optimization pipeline stopped due to an error."
                    fi
                fi
                ;;
            5) apply_udev_wakeup || log_warn "Udev power optimization did not complete." ;;
            6) apply_swap_hibernate || log_warn "Swapfile setup did not complete." ;;
            7) apply_systemd_sleep || log_warn "systemd configuration did not complete." ;;
            8) apply_bootloader || log_warn "Bootloader update did not complete." ;;
            9) run_test_deep_sleep || log_warn "S3 deep sleep test did not complete." ;;
            10)
                if confirm_action "Are you sure you want to revert all optimizer changes?"; then
                    run_revert_all || log_warn "Revert did not complete."
                fi
                ;;
            11) run_setup_keyring || log_warn "Keyring setup did not complete." ;;
            12) run_clear_keyring || log_warn "Keyring clear did not complete." ;;
            0|q|Q) exit 0 ;;
            *) log_warn "Invalid option: ${choice}" ;;
        esac
    done
}

main() {
    if [[ $# -eq 0 ]]; then
        interactive_menu
        exit 0
    fi

    local do_analyze=0
    local do_disk=0
    local do_clean=0
    local do_udev=0
    local do_swap=0
    local do_systemd=0
    local do_bootloader=0
    local do_test_deep=0
    local do_setup_keyring=0
    local do_clear_keyring=0
    local do_revert=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --analyze)
                do_analyze=1
                shift
                ;;
            --disk|--analyze-disk)
                do_disk=1
                shift
                ;;
            --all)
                do_analyze=1
                do_clean=1
                do_udev=1
                do_swap=1
                do_systemd=1
                do_bootloader=1
                shift
                ;;
            --clean)
                do_clean=1
                shift
                ;;
            --clean-dev|--clean-cargo)
                do_clean=1
                CLEAN_DEV=1
                shift
                ;;
            --udev)
                do_udev=1
                shift
                ;;
            --swap)
                do_swap=1
                shift
                ;;
            --systemd)
                do_systemd=1
                shift
                ;;
            --bootloader)
                do_bootloader=1
                shift
                ;;
            --test-deep)
                do_test_deep=1
                shift
                ;;
            --setup-keyring)
                do_setup_keyring=1
                shift
                ;;
            --clear-keyring)
                do_clear_keyring=1
                shift
                ;;
            --revert)
                do_revert=1
                shift
                ;;
            --sleep-mode)
                SLEEP_MODE_PREF="${2:-auto}"
                if [[ ! "${SLEEP_MODE_PREF}" =~ ^(auto|s2idle|deep)$ ]]; then
                    log_err "Invalid --sleep-mode '${SLEEP_MODE_PREF}'. Must be: auto | s2idle | deep"
                    exit 1
                fi
                shift 2
                ;;
            --hibernate-delay)
                HIBERNATE_DELAY="${2:-2h}"
                shift 2
                ;;
            --swap-size)
                SWAP_SIZE_GB="${2:-auto}"
                if [[ "${SWAP_SIZE_GB}" != "auto" ]] && ! [[ "${SWAP_SIZE_GB}" =~ ^[0-9]+$ && "${SWAP_SIZE_GB}" -gt 0 ]]; then
                    log_err "Invalid --swap-size '${SWAP_SIZE_GB}'. Use a positive integer (GiB) or 'auto'."
                    exit 1
                fi
                shift 2
                ;;
            --dry-run)
                DRY_RUN=1
                shift
                ;;
            -y|--yes)
                ASSUME_YES=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_err "Unknown argument: $1"
                usage
                exit 1
                ;;
        esac
    done

    if [[ "${do_clear_keyring}" -eq 1 ]]; then
        run_clear_keyring
        exit 0
    fi
    if [[ "${do_setup_keyring}" -eq 1 ]]; then
        run_setup_keyring
    fi
    if [[ "${do_revert}" -eq 1 ]]; then
        run_revert_all
        exit 0
    fi

    if [[ "${do_analyze}" -eq 1 ]]; then
        run_full_analysis
    elif [[ "${do_disk}" -eq 1 && "${do_clean}" -eq 0 ]]; then
        run_disk_analysis
    fi
    if [[ "${do_clean}" -eq 1 ]]; then
        run_disk_cleanup
    fi
    if [[ "${do_udev}" -eq 1 ]]; then
        apply_udev_wakeup
    fi
    if [[ "${do_swap}" -eq 1 ]]; then
        apply_swap_hibernate
    fi
    if [[ "${do_systemd}" -eq 1 ]]; then
        apply_systemd_sleep
    fi
    if [[ "${do_bootloader}" -eq 1 ]]; then
        apply_bootloader
    fi
    if [[ "${do_test_deep}" -eq 1 ]]; then
        run_test_deep_sleep
    fi
}

main "$@"
