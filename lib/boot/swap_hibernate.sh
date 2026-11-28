#!/usr/bin/env bash
# Disk-backed swap lifecycle for hibernation (Btrfs @swap / ext4 / XFS).

resolve_swap_size_gb() {
    if [[ "${SWAP_SIZE_GB}" == "auto" ]]; then
        recommended_swap_gb
    else
        printf "%s" "${SWAP_SIZE_GB}"
    fi
}

resume_offset_for_swapfile() {
    local path="$1" phys blocksize out fstype
    fstype="$(findmnt -n -o FSTYPE --target "${path}" 2>/dev/null || detect_root_fstype)"
    if [[ "${fstype}" == "btrfs" ]] && command -v btrfs >/dev/null 2>&1; then
        out="$(btrfs inspect-internal map-swapfile -r "${path}" 2>/dev/null || sudo -n btrfs inspect-internal map-swapfile -r "${path}" 2>/dev/null || true)"
        if [[ "${out}" =~ ^[0-9]+$ ]]; then
            printf "%s" "${out}"
            return 0
        fi
        return 1
    fi

    command -v filefrag >/dev/null 2>&1 || return 1
    out="$(filefrag -v "${path}" 2>/dev/null || sudo -n filefrag -v "${path}" 2>/dev/null || true)"
    phys="$(printf '%s\n' "${out}" | awk 'NR > 3 && /^ *[0-9]+:/ { gsub(":", "", $4); print $4; exit }')"
    [[ "${phys}" =~ ^[0-9]+$ ]] || return 1
    blocksize="$(stat -f -c %S "$(dirname "${path}")" 2>/dev/null || printf "4096")"
    [[ "${blocksize}" =~ ^[0-9]+$ ]] || blocksize=4096
    printf "%d" $(( phys * blocksize / 4096 ))
}

analyze_swap_hibernate() {
    log_section "Swap, ZRAM & Hibernation Readiness"
    local fname ftype fsize fused fprio swaps_disk=0 existing img_size avail_kb avail_gb required

    while read -r fname ftype fsize fused fprio; do
        [[ "${fname}" == "Filename" || -z "${fname}" ]] && continue
        log_kv "Swap active:" "${fname} (${ftype}, $(( fsize / 1024 )) MiB, prio=${fprio})"
        [[ "${fname}" != *"/zram"* ]] && swaps_disk=1
    done < /proc/swaps

    img_size="$(cat /sys/power/image_size 2>/dev/null || printf "0")"
    log_kv "Hibernation image target:" "$(fmt_bytes "${img_size}")"

    existing="$(detect_disk_swap)"
    if [[ -n "${existing}" ]]; then
        log_ok "Disk-backed swap is present (${existing}); hibernation is possible."
    else
        log_warn "No disk-backed swap detected (zram only). System CANNOT hibernate or use suspend-then-hibernate."
    fi

    required="$(resolve_swap_size_gb)"
    avail_kb="$(df --output=avail / 2>/dev/null | tail -n1 | xargs || printf "0")"
    avail_gb=$(( ${avail_kb:-0} / 1048576 ))
    log_kv "Root free space:" "${avail_gb} GiB"
    log_kv "Recommended swapfile:" "${required} GiB (RAM $(mem_total_gb) GiB)"
}

setup_btrfs_swapfile() {
    local root_src="$1" root_uuid="$2" tmp_mnt="/run/btrfs-standby-root" size_gb="$3"

    log_info "Preparing dedicated Btrfs '@swap' subvolume (excluded from root snapshots)..."
    run_priv mkdir -p "${tmp_mnt}" "${SWAP_MOUNT_DIR}"

    if [[ "${DRY_RUN}" != "1" ]]; then
        if run_priv mount -o subvolid=5 "${root_src}" "${tmp_mnt}"; then
            if [[ ! -d "${tmp_mnt}/@swap" ]]; then
                log_info "Creating Btrfs subvolume @swap..."
                run_priv btrfs subvolume create "${tmp_mnt}/@swap"
            else
                log_info "Btrfs subvolume @swap already exists."
            fi
            run_priv umount "${tmp_mnt}"
        else
            log_err "Could not mount ${root_src} subvolid=5 to prepare @swap."
            return 1
        fi
        run_priv rmdir "${tmp_mnt}" 2>/dev/null || true
    else
        log_dry "mount -o subvolid=5 ${root_src} ${tmp_mnt} && create @swap if missing"
    fi

    if ! grep -qE "[[:space:]]${SWAP_MOUNT_DIR}[[:space:]]+btrfs" /etc/fstab 2>/dev/null; then
        log_info "Adding /swap subvolume mount to /etc/fstab..."
        append_priv_file /etc/fstab "UUID=${root_uuid} ${SWAP_MOUNT_DIR} btrfs subvol=/@swap,defaults,noatime 0 0"
    fi

    if ! mountpoint -q "${SWAP_MOUNT_DIR}" 2>/dev/null; then
        log_info "Mounting ${SWAP_MOUNT_DIR}..."
        run_priv mount "${SWAP_MOUNT_DIR}"
        run_priv systemctl daemon-reload
    fi

    if [[ ! -f "${SWAP_FILE_PATH}" ]]; then
        log_info "Creating ${size_gb} GiB Btrfs swapfile at ${SWAP_FILE_PATH} (NoCoW + uncompressed)..."
        if command -v btrfs >/dev/null 2>&1; then
            run_priv btrfs filesystem mkswapfile --size "${size_gb}g" "${SWAP_FILE_PATH}"
        else
            run_priv truncate -s "${size_gb}G" "${SWAP_FILE_PATH}"
            run_priv chattr +C "${SWAP_FILE_PATH}" 2>/dev/null || true
            run_priv chmod 0600 "${SWAP_FILE_PATH}"
            run_priv mkswap "${SWAP_FILE_PATH}"
        fi
    else
        log_info "Swapfile ${SWAP_FILE_PATH} already exists."
    fi
}

setup_standard_swapfile() {
    local size_gb="$1"
    run_priv mkdir -p "${SWAP_MOUNT_DIR}"
    if [[ ! -f "${SWAP_FILE_PATH}" ]]; then
        log_info "Creating ${size_gb} GiB swapfile at ${SWAP_FILE_PATH}..."
        if ! run_priv fallocate -l "${size_gb}G" "${SWAP_FILE_PATH}" 2>/dev/null; then
            run_priv dd if=/dev/zero of="${SWAP_FILE_PATH}" bs=1M count=$(( size_gb * 1024 )) status=progress
        fi
        run_priv chmod 0600 "${SWAP_FILE_PATH}"
        run_priv mkswap "${SWAP_FILE_PATH}"
    else
        log_info "Swapfile ${SWAP_FILE_PATH} already exists."
    fi
}

apply_swap_hibernate() {
    log_section "Disk Swapfile Setup for Hibernation (0W Standby)"

    local existing root_fs root_src root_uuid size_gb avail_kb avail_gb required_gb
    existing="$(detect_disk_swap)"
    if [[ -n "${existing}" && "${existing}" != "${SWAP_FILE_PATH}" ]]; then
        log_ok "A disk-backed swap device is already configured: ${existing}"
        log_info "Skipping swapfile creation to avoid altering your existing configuration."
        log_info "Hibernation will use ${existing} as long as it is large enough for the hibernation image."
        return 0
    fi
    if [[ "${existing}" == "${SWAP_FILE_PATH}" ]]; then
        log_ok "Managed disk-backed swapfile is already active: ${SWAP_FILE_PATH}"
        if ! grep -qE "^${SWAP_FILE_PATH}[[:space:]]" /etc/fstab 2>/dev/null; then
            backup_file /etc/fstab
            append_priv_file /etc/fstab "${SWAP_FILE_PATH} none swap defaults,pri=0 0 0"
        fi
        if [[ "${DRY_RUN}" != "1" ]]; then
            run_priv touch "${SWAP_MARKER}"
        fi
        return 0
    fi

    root_fs="$(detect_root_fstype)"
    root_src="$(detect_root_source)"
    root_uuid="$(detect_root_uuid)"
    size_gb="$(resolve_swap_size_gb)"

    case "${root_fs}" in
        btrfs|ext4|xfs) ;;
        *)
            log_err "Unsupported root filesystem '${root_fs}' for automatic swapfile provisioning."
            return 1
            ;;
    esac

    avail_kb="$(df --output=avail / 2>/dev/null | tail -n1 | xargs || printf "0")"
    avail_gb=$(( ${avail_kb:-0} / 1048576 ))
    required_gb=$(( size_gb + 5 ))
    if (( avail_gb < required_gb )); then
        log_err "Insufficient free space on /: ${avail_gb} GiB available, need at least ${required_gb} GiB (${size_gb} GiB swapfile + 5 GiB buffer)."
        log_err "Run './optimize-standby.sh --clean' first to free up disk space."
        return 1
    fi

    log_info "Root filesystem: ${root_fs} on ${root_src} (UUID=${root_uuid}), free space: ${avail_gb} GiB"
    backup_file /etc/fstab

    if [[ "${root_fs}" == "btrfs" ]]; then
        setup_btrfs_swapfile "${root_src}" "${root_uuid}" "${size_gb}"
    else
        setup_standard_swapfile "${size_gb}"
    fi

    if ! grep -qE "^${SWAP_FILE_PATH}[[:space:]]" /etc/fstab 2>/dev/null; then
        log_info "Adding ${SWAP_FILE_PATH} (pri=0) to /etc/fstab..."
        append_priv_file /etc/fstab "${SWAP_FILE_PATH} none swap defaults,pri=0 0 0"
    else
        log_info "${SWAP_FILE_PATH} is already present in /etc/fstab."
    fi

    if ! grep -q "^${SWAP_FILE_PATH}[[:space:]]" /proc/swaps 2>/dev/null; then
        log_info "Activating swapfile ${SWAP_FILE_PATH} with priority 0 (zram remains primary)..."
        run_priv swapon -p 0 "${SWAP_FILE_PATH}"
    else
        log_info "Swapfile ${SWAP_FILE_PATH} is already active."
    fi

    if [[ "${DRY_RUN}" != "1" ]]; then
        run_priv touch "${SWAP_MARKER}"
    fi

    log_ok "Swapfile configured and active for hibernation:"
    cat /proc/swaps | sed 's/^/  /'
}

revert_swap_hibernate() {
    local owned=0 existing had_swap_mount=0 had_marker=0
    existing="$(detect_disk_swap)"
    if grep -qE "[[:space:]]${SWAP_MOUNT_DIR}[[:space:]]+btrfs" /etc/fstab 2>/dev/null; then
        had_swap_mount=1
    fi
    if [[ -f "${SWAP_MARKER}" ]]; then
        had_marker=1
    fi

    if (( had_marker == 1 )); then
        owned=1
    elif grep -qE "^${SWAP_FILE_PATH}[[:space:]]" /etc/fstab 2>/dev/null; then
        owned=1
    elif [[ "${existing}" == "${SWAP_FILE_PATH}" ]]; then
        owned=1
    fi

    if (( owned == 0 )); then
        return 0
    fi

    log_section "Reverting Swapfile & Hibernation Storage"

    if grep -q "^${SWAP_FILE_PATH}[[:space:]]" /proc/swaps 2>/dev/null; then
        log_info "Deactivating swapfile ${SWAP_FILE_PATH}..."
        run_priv swapoff "${SWAP_FILE_PATH}"
    fi

    if [[ -f /etc/fstab ]] && grep -qE "^${SWAP_FILE_PATH}[[:space:]]|[[:space:]]${SWAP_MOUNT_DIR}[[:space:]]+btrfs" /etc/fstab 2>/dev/null; then
        log_info "Removing managed /swap entries from /etc/fstab..."
        backup_file /etc/fstab
        if [[ "${DRY_RUN}" == "1" ]]; then
            log_dry "Remove ${SWAP_FILE_PATH} and /swap btrfs lines from /etc/fstab"
        else
            local cleaned
            cleaned="$(awk -v swap="${SWAP_FILE_PATH}" -v mnt="${SWAP_MOUNT_DIR}" '
                $0 ~ "^[[:space:]]*" swap "[[:space:]]" { next }
                $0 ~ "[[:space:]]" mnt "[[:space:]]+btrfs" { next }
                { print }
            ' /etc/fstab)"
            write_priv_file /etc/fstab "${cleaned}"
        fi
    fi

    if [[ -f "${SWAP_FILE_PATH}" ]]; then
        log_info "Removing ${SWAP_FILE_PATH}..."
        run_priv rm -f "${SWAP_FILE_PATH}"
    fi

    if (( had_swap_mount == 1 )) && mountpoint -q "${SWAP_MOUNT_DIR}" 2>/dev/null; then
        log_info "Unmounting ${SWAP_MOUNT_DIR}..."
        run_priv umount "${SWAP_MOUNT_DIR}" || log_warn "Could not unmount ${SWAP_MOUNT_DIR}."
    fi

    if [[ "$(detect_root_fstype)" == "btrfs" ]] && (( had_marker == 1 )); then
        local root_src tmp_mnt="/run/btrfs-standby-root"
        root_src="$(detect_root_source)"
        if [[ "${DRY_RUN}" == "1" ]]; then
            log_dry "Delete Btrfs subvolume @swap from ${root_src}"
        elif run_priv mkdir -p "${tmp_mnt}" && run_priv mount -o subvolid=5 "${root_src}" "${tmp_mnt}"; then
            run_priv btrfs subvolume delete "${tmp_mnt}/@swap" || log_warn "Could not delete @swap subvolume."
            run_priv umount "${tmp_mnt}" || true
            run_priv rmdir "${tmp_mnt}" 2>/dev/null || true
        fi
    fi

    if [[ "${DRY_RUN}" != "1" ]]; then
        rmdir "${SWAP_MOUNT_DIR}" 2>/dev/null || true
    fi

    log_ok "Swapfile and hibernation storage reverted."
}
