#!/usr/bin/env bash
# Interactive cleanup selector and action executors for disk candidates.

cleanup_path_is_safe() {
    local path="$1" home
    home="$(get_target_home)"
    [[ -n "${path}" ]] || return 1
    case "${path}" in
        /|/home|/root|/usr|/etc|/var|/boot|"${home}")
            return 1
            ;;
    esac
    [[ "${path}" == *"/.."* ]] && return 1
    return 0
}

cleanup_empty_trash() {
    local trash
    trash="$(get_target_home)/.local/share/Trash"
    remove_path "${trash}/files"
    remove_path "${trash}/info"
    if [[ "${DRY_RUN}" != "1" ]]; then
        run_as_user mkdir -p "${trash}/files" "${trash}/info"
    fi
}

cleanup_item() {
    local i="$1"
    local action="${DISK_ITEM_ACTION[$i]}"
    local path="${DISK_ITEM_PATH[$i]}"
    local label="${DISK_ITEM_LABEL[$i]}"

    log_info "Cleaning: ${label}"

    case "${action}" in
        rm_rf)
            if ! cleanup_path_is_safe "${path}"; then
                log_warn "Refusing to delete unsafe path: ${path}"
                return 1
            fi
            remove_path "${path}"
            ;;
        trash)
            cleanup_empty_trash
            ;;
        paccache_old)
            run_priv paccache -rk1
            run_priv paccache -ruk0
            ;;
        paccache_purge)
            if command -v paccache >/dev/null 2>&1; then
                run_priv paccache -rk0
            else
                run_priv pacman -Sc --noconfirm
            fi
            ;;
        orphans)
            local -a orphans=()
            mapfile -t orphans < <(pacman -Qtdq 2>/dev/null || true)
            if (( ${#orphans[@]} == 0 )); then
                log_info "No orphan packages remain."
            else
                log_info "Removing ${#orphans[@]} orphan packages..."
                run_priv pacman -Rns --noconfirm "${orphans[@]}"
            fi
            ;;
        journal_vacuum)
            run_priv journalctl --vacuum-time=2weeks
            ;;
        coredumps)
            if [[ "${DRY_RUN}" == "1" ]]; then
                log_dry "sudo rm -rf /var/lib/systemd/coredump/*"
            else
                run_priv bash -c 'rm -rf /var/lib/systemd/coredump/*'
            fi
            ;;
        flatpak_unused)
            if [[ "${DRY_RUN}" == "1" ]]; then
                log_dry "flatpak uninstall --unused -y"
            else
                run_as_user flatpak uninstall --unused -y || log_warn "Flatpak cleanup failed or requires a different installation scope."
            fi
            ;;
        docker_prune)
            if [[ "${DRY_RUN}" == "1" ]]; then
                log_dry "docker system prune -af"
                log_dry "docker builder prune -af"
            elif docker system prune -af 2>/dev/null; then
                docker builder prune -af >/dev/null 2>&1 || true
            else
                run_priv docker system prune -af
                run_priv docker builder prune -af
            fi
            ;;
        podman_prune)
            if [[ "${DRY_RUN}" == "1" ]]; then
                log_dry "podman system prune -af"
                log_dry "podman builder prune -f"
            else
                run_as_user podman system prune -af || log_warn "Podman system prune failed."
                run_as_user podman builder prune -f || true
            fi
            ;;
        none)
            log_warn "This item is informational only; review it manually."
            return 1
            ;;
        *)
            log_warn "Unknown cleanup action: ${action}"
            return 1
            ;;
    esac
}

cleanup_add_index() {
    local idx="$1" max="$2"
    if [[ ! "${idx}" =~ ^[0-9]+$ ]] || (( idx < 1 || idx > max )); then
        log_warn "Invalid item number: ${idx}"
        return 1
    fi
    local i=$(( idx - 1 ))
    if [[ "${DISK_ITEM_RISK[$i]}" == "MANUAL" ]]; then
        log_warn "Item ${idx} is MANUAL review only and will be skipped."
        return 1
    fi
    CLEANUP_CHOSEN["${i}"]=1
}

run_disk_cleanup() {
    disk_scan
    if [[ "${DISK_REPORT_SHOWN}" != "1" ]]; then
        disk_print_report
    fi

    local n="${#DISK_ITEM_LABEL[@]}"
    if (( n == 0 )); then
        return 0
    fi

    declare -gA CLEANUP_CHOSEN=()
    local selection="" token low high k i count total
    if [[ "${ASSUME_YES}" == "1" || "${DRY_RUN}" == "1" ]]; then
        if [[ "${CLEAN_DEV}" == "1" ]]; then
            selection="d"
            log_info "Automatic selection: SAFE + Development artifacts"
        else
            selection="s"
            log_info "Automatic selection: SAFE only"
        fi
    else
        printf "\n"
        printf "Select items to clean:\n"
        printf "  numbers/ranges (e.g. 1 3 5-7), %s = SAFE only, %s = SAFE + Development, %s = SAFE + REBUILD, %s = quit\n" \
            "${C_BOLD}s${C_RESET}" "${C_BOLD}d${C_RESET}" "${C_BOLD}a${C_RESET}" "${C_BOLD}q${C_RESET}"
        read -r -p "Your selection [s]: " selection || selection="s"
        [[ -z "${selection}" ]] && selection="s"
    fi

    selection="${selection//,/ }"
    for token in ${selection}; do
        case "${token}" in
            q|Q)
                log_info "Cleanup cancelled."
                return 0
                ;;
            s|S)
                for i in "${!DISK_ITEM_RISK[@]}"; do
                    [[ "${DISK_ITEM_RISK[$i]}" == "SAFE" ]] && CLEANUP_CHOSEN["${i}"]=1
                done
                ;;
            d|D)
                for i in "${!DISK_ITEM_RISK[@]}"; do
                    if [[ "${DISK_ITEM_RISK[$i]}" == "SAFE" ]] || \
                       [[ "${DISK_ITEM_RISK[$i]}" == "REBUILD" && "${DISK_ITEM_CAT[$i]}" == "Development" ]]; then
                        CLEANUP_CHOSEN["${i}"]=1
                    fi
                done
                ;;
            a|A)
                for i in "${!DISK_ITEM_RISK[@]}"; do
                    [[ "${DISK_ITEM_RISK[$i]}" == "SAFE" || "${DISK_ITEM_RISK[$i]}" == "REBUILD" ]] && CLEANUP_CHOSEN["${i}"]=1
                done
                ;;
            *-*)
                low="${token%%-*}"
                high="${token##*-}"
                if [[ "${low}" =~ ^[0-9]+$ && "${high}" =~ ^[0-9]+$ ]] && (( low <= high )); then
                    for (( k = low; k <= high; k++ )); do
                        cleanup_add_index "${k}" "${n}" || true
                    done
                else
                    log_warn "Invalid range: ${token}"
                fi
                ;;
            *)
                cleanup_add_index "${token}" "${n}" || true
                ;;
        esac
    done

    count=0
    total=0
    for i in "${!DISK_ITEM_LABEL[@]}"; do
        if [[ -n "${CLEANUP_CHOSEN[$i]:-}" ]]; then
            count=$(( count + 1 ))
            total=$(( total + DISK_ITEM_BYTES[$i] ))
        fi
    done

    if (( count == 0 )); then
        log_info "Nothing selected."
        return 0
    fi

    log_section "Cleanup Plan"
    for i in "${!DISK_ITEM_LABEL[@]}"; do
        [[ -n "${CLEANUP_CHOSEN[$i]:-}" ]] || continue
        printf "  %b[%3d]%b %9s  %s\n" "${C_BOLD}" "$(( i + 1 ))" "${C_RESET}" \
            "$(fmt_bytes "${DISK_ITEM_BYTES[$i]}")" "${DISK_ITEM_LABEL[$i]}"
    done
    log_kv "Selected items:" "${count}"
    log_kv "Estimated saving:" "$(fmt_bytes "${total}")"

    if ! confirm_action "Proceed with the selected cleanup actions?"; then
        log_info "Cleanup cancelled."
        return 0
    fi

    local avail_before avail_after
    avail_before="$(df -B1 --output=avail / 2>/dev/null | tail -n1 | tr -d ' ' || printf "0")"

    for i in "${!DISK_ITEM_LABEL[@]}"; do
        [[ -n "${CLEANUP_CHOSEN[$i]:-}" ]] || continue
        cleanup_item "${i}" || log_warn "Action failed or skipped: ${DISK_ITEM_LABEL[$i]}"
    done

    avail_after="$(df -B1 --output=avail / 2>/dev/null | tail -n1 | tr -d ' ' || printf "0")"
    if [[ "${DRY_RUN}" != "1" && "${avail_before}" =~ ^[0-9]+$ && "${avail_after}" =~ ^[0-9]+$ ]]; then
        local freed=$(( avail_after - avail_before ))
        (( freed < 0 )) && freed=0
        log_section "Cleanup Complete"
        log_ok "Freed approximately $(fmt_bytes "${freed}") on / (df delta)."
        df -h / | sed 's/^/  /'
    fi

    DISK_SCAN_DONE=0
    DISK_REPORT_SHOWN=0
}

run_cleanup() {
    run_disk_cleanup
}
