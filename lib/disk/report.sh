#!/usr/bin/env bash
# Disk report rendering: filesystem overview, category summary and item table.

disk_print_overview() {
    log_section "Disk Overview"
    local mnt source fstype size used avail pcent pct bar line seen="|"
    for mnt in / /home /boot; do
        [[ -d "${mnt}" ]] || continue
        line="$(df -B1 --output=source,size,used,avail,pcent "${mnt}" 2>/dev/null | tail -n1 || true)"
        [[ -n "${line}" ]] || continue
        read -r source size used avail pcent <<< "${line}"
        if [[ "${seen}" == *"|${source}|"* ]]; then
            continue
        fi
        seen+="${source}|"
        fstype="$(findmnt -n -o FSTYPE --target "${mnt}" 2>/dev/null || printf "?")"
        pct="${pcent//%/}"
        bar="$(make_bar "${pct}" 20)"
        printf "  %b%-6s%b %-10s %s %3s%%  %s / %s used (%s free)\n" \
            "${C_BOLD}" "${mnt}" "${C_RESET}" "[${fstype}]" "${bar}" "${pct}" \
            "$(fmt_bytes "${used}")" "$(fmt_bytes "${size}")" "$(fmt_bytes "${avail}")"
    done

    if [[ "$(detect_root_fstype)" == "btrfs" ]] && command -v btrfs >/dev/null 2>&1; then
        local btrfs_out
        btrfs_out="$(btrfs filesystem usage / 2>/dev/null | grep -E 'Device size|Device allocated|Used:|Free \\(estimated\\)' || true)"
        if [[ -n "${btrfs_out}" ]]; then
            log_info "Btrfs allocation:"
            printf "%s\n" "${btrfs_out}" | sed 's/^/    /'
        fi
        local snap_count
        snap_count="$(detect_btrfs_snapshots)"
        if (( snap_count > 0 )); then
            log_info "Snapper snapshots detected: ${snap_count} (listed as manual review items)."
        fi
    fi
}

disk_print_category_summary() {
    local i sum cat max pct line
    local -A sums=()
    local -a sorted=()
    if (( ${#DISK_ITEM_CAT[@]} == 0 )); then
        return 0
    fi
    for i in "${!DISK_ITEM_CAT[@]}"; do
        cat="${DISK_ITEM_CAT[$i]}"
        sums["${cat}"]=$(( ${sums["${cat}"]:-0} + DISK_ITEM_BYTES[$i] ))
    done

    mapfile -t sorted < <(
        for cat in "${!sums[@]}"; do
            printf '%s\t%s\n' "${sums[${cat}]}" "${cat}"
        done | sort -t $'\t' -k1,1nr
    )
    max="${sorted[0]%%$'\t'*}"
    (( max > 0 )) || max=1

    log_subsection "Reclaimable Space by Category"
    for line in "${sorted[@]}"; do
        sum="${line%%$'\t'*}"
        cat="${line#*$'\t'}"
        pct=$(( sum * 100 / max ))
        printf "  %-20s %10s  %s\n" "${cat}" "$(fmt_bytes "${sum}")" "$(make_bar "${pct}" 18)"
    done
}

disk_print_items() {
    local risk i size_str id=0 printed
    if (( ${#DISK_ITEM_LABEL[@]} == 0 )); then
        log_ok "No significant reclaimable space candidates were found."
        return 0
    fi

    for risk in SAFE REBUILD MANUAL; do
        printed=0
        for i in "${!DISK_ITEM_LABEL[@]}"; do
            [[ "${DISK_ITEM_RISK[$i]}" == "${risk}" ]] || continue
            if (( printed == 0 )); then
                case "${risk}" in
                    SAFE) log_subsection "SAFE - regenerable data, no user files lost" ;;
                    REBUILD) log_subsection "REBUILD - re-downloaded or regenerated on demand" ;;
                    MANUAL) log_subsection "MANUAL - review before deleting, never auto-cleaned" ;;
                esac
                printed=1
            fi
            id=$(( i + 1 ))
            size_str="$(fmt_bytes "${DISK_ITEM_BYTES[$i]}")"
            (( DISK_ITEM_BYTES[$i] == 0 )) && size_str="unknown"
            printf "  %b[%3d]%b  %9s  %-18s %s\n" \
                "${C_BOLD}" "${id}" "${C_RESET}" "${size_str}" "${DISK_ITEM_CAT[$i]}" "${DISK_ITEM_LABEL[$i]}"
            if [[ "${DISK_ITEM_PATH[$i]}" == /* ]]; then
                printf "             %b%s%b\n" "${C_DIM}" "${DISK_ITEM_PATH[$i]}" "${C_RESET}"
            fi
        done
    done
}

disk_print_totals() {
    local safe rebuild manual total
    safe="$(disk_sum_by_risk SAFE)"
    rebuild="$(disk_sum_by_risk REBUILD)"
    manual="$(disk_sum_by_risk MANUAL)"
    total="$(( safe + rebuild ))"

    log_section "Disk Summary"
    log_kv "SAFE reclaimable:" "$(fmt_bytes "${safe}") ($(disk_count_by_risk SAFE) items)"
    log_kv "REBUILD reclaimable:" "$(fmt_bytes "${rebuild}") ($(disk_count_by_risk REBUILD) items)"
    log_kv "MANUAL to review:" "$(fmt_bytes "${manual}") ($(disk_count_by_risk MANUAL) items)"
    log_kv "Total automatable:" "$(fmt_bytes "${total}")"
    if [[ "$(disk_count_by_risk SAFE)" -gt 0 ]]; then
        log_info "Pacman old-version and full-purge entries may overlap in the total above."
    fi
}

disk_print_report() {
    disk_print_overview
    disk_print_category_summary
    log_section "Cleanup Candidates"
    disk_print_items
    disk_print_totals
    DISK_REPORT_SHOWN=1
}
