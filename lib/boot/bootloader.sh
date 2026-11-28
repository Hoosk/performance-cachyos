#!/usr/bin/env bash
# Kernel command-line lifecycle for GRUB, systemd-boot and Limine (idempotent,
# with symmetric revert), plus initramfs/hibernation parameter validation.

BOOT_MANAGED_PARAM_REGEX='pcie_aspm\.policy=[^[:space:]"'\'']+|mem_sleep_default=[^[:space:]"'\'']+|resume=[^[:space:]"'\'']+|resume_offset=[^[:space:]"'\'']+'

strip_managed_params() {
    local line="$1"
    printf "%s" "${line}" | sed -E "s/[[:space:]]*(${BOOT_MANAGED_PARAM_REGEX})//g"
}

has_managed_params() {
    local target="$1"
    grep -qE "${BOOT_MANAGED_PARAM_REGEX}" "${target}" 2>/dev/null
}

regenerate_grub() {
    if command -v grub-mkconfig >/dev/null 2>&1; then
        run_priv grub-mkconfig -o /boot/grub/grub.cfg
    elif command -v grub2-mkconfig >/dev/null 2>&1; then
        local out="/boot/grub2/grub.cfg"
        [[ -f /boot/grub/grub.cfg ]] && out="/boot/grub/grub.cfg"
        run_priv grub2-mkconfig -o "${out}"
    elif command -v update-grub >/dev/null 2>&1; then
        run_priv update-grub
    else
        log_warn "No GRUB regeneration command found; kernel parameters were edited but not applied."
    fi
}

analyze_initramfs() {
    local initramfs hooks_line
    initramfs="$(detect_initramfs)"
    log_kv "Initramfs generator:" "${initramfs}"

    if [[ "${initramfs}" == "mkinitcpio" ]]; then
        hooks_line="$(grep -E '^HOOKS=' /etc/mkinitcpio.conf 2>/dev/null || true)"
        if [[ "${hooks_line}" == *systemd* ]]; then
            log_ok "mkinitcpio uses the 'systemd' hook (native HibernateLocation resume, no explicit resume= needed)."
        elif [[ "${hooks_line}" == *resume* ]]; then
            log_ok "mkinitcpio includes the 'resume' hook."
        else
            log_warn "mkinitcpio HOOKS do not include 'systemd' or 'resume'. Add 'resume' (or the systemd hook) for hibernation."
        fi
    elif [[ "${initramfs}" == "dracut" ]]; then
        log_info "dracut detected: explicit resume= parameters will be managed on the kernel command line."
    elif [[ "${initramfs}" == "booster" ]]; then
        log_info "booster detected: verify the hibernation resume configuration in /etc/booster.yaml."
    fi
}

build_kernel_params() {
    KERNEL_PARAMS_TO_ADD=("pcie_aspm.policy=powersupersave")
    case "${SLEEP_MODE_PREF}" in
        deep) KERNEL_PARAMS_TO_ADD+=("mem_sleep_default=deep") ;;
        s2idle) KERNEL_PARAMS_TO_ADD+=("mem_sleep_default=s2idle") ;;
    esac

    if ! initramfs_needs_resume_param; then
        return 0
    fi

    local disk_swap offset uuid
    disk_swap="$(detect_disk_swap)"
    if [[ -z "${disk_swap}" ]]; then
        log_warn "No disk-backed swap active: resume= parameters cannot be generated yet. Run --swap first."
        return 0
    fi

    if [[ "${disk_swap}" == /* && "${disk_swap}" != /dev/* ]]; then
        offset="$(resume_offset_for_swapfile "${disk_swap}" || true)"
        if [[ "${offset}" =~ ^[0-9]+$ ]]; then
            uuid="$(findmnt -n -o UUID --target "${disk_swap}" 2>/dev/null | head -n1 || true)"
            [[ -n "${uuid}" ]] || uuid="$(detect_root_uuid)"
            KERNEL_PARAMS_TO_ADD+=("resume=UUID=${uuid}" "resume_offset=${offset}")
            log_info "Hibernation resume: filesystem UUID ${uuid}, swapfile offset ${offset}."
        else
            log_warn "Could not compute resume_offset for ${disk_swap} (needs root; it will be retried on a real run)."
        fi
    else
        uuid="$(swap_uuid_for "${disk_swap}")"
        if [[ -n "${uuid}" ]]; then
            KERNEL_PARAMS_TO_ADD+=("resume=UUID=${uuid}")
            log_info "Hibernation resume: swap partition UUID ${uuid}."
        else
            log_warn "Could not determine UUID for ${disk_swap}; skipping resume= parameter."
        fi
    fi
}

analyze_bootloader() {
    log_section "Bootloader & Kernel Command-Line"
    local bootloader
    bootloader="$(detect_bootloader)"
    log_kv "Detected bootloader:" "${bootloader}"
    log_kv "Selected sleep mode:" "${SLEEP_MODE_PREF}"
    analyze_initramfs

    case "${bootloader}" in
        limine)
            grep -E '^KERNEL_CMDLINE\[default\]\+=' /etc/default/limine 2>/dev/null | sed 's/^/  /' || true
            ;;
        grub)
            grep -E '^GRUB_CMDLINE_LINUX_DEFAULT=' /etc/default/grub 2>/dev/null | sed 's/^/  /' || true
            ;;
        systemd-boot)
            grep -hE '^options[[:space:]]+' /boot/loader/entries/*.conf 2>/dev/null | sed 's/^/  /' || true
            ;;
        *)
            log_warn "Unknown bootloader. Managed parameters must be added manually: pcie_aspm.policy, mem_sleep_default, resume, resume_offset."
            ;;
    esac
}

update_limine_cmdline() {
    local limine_file="/etc/default/limine"
    if [[ ! -f "${limine_file}" ]]; then
        log_err "${limine_file} not found."
        return 1
    fi

    local cmdline_line updated_line new_content param
    cmdline_line="$(grep -E '^KERNEL_CMDLINE\[default\]\+=' "${limine_file}" | head -n1 || true)"
    if [[ -z "${cmdline_line}" ]]; then
        log_err "Could not find KERNEL_CMDLINE[default]+= in ${limine_file}."
        return 1
    fi

    backup_file "${limine_file}"
    updated_line="$(strip_managed_params "${cmdline_line}")"
    for param in "$@"; do
        updated_line="$(printf "%s" "${updated_line}" | sed -E "s/([\"'])$/ ${param}\1/")"
    done

    new_content="$(awk -v repl="${updated_line}" '
        /^KERNEL_CMDLINE\[default\]\+=/ && !done { print repl; done=1; next }
        { print }
    ' "${limine_file}")"
    write_priv_file "${limine_file}" "${new_content}"
    log_ok "Updated ${limine_file}: ${updated_line}"

    if command -v limine-update >/dev/null 2>&1; then
        log_info "Running limine-update..."
        run_priv limine-update
        log_ok "Limine boot entries updated."
    else
        log_warn "'limine-update' not found; regenerate Limine entries manually."
    fi
}

update_grub_cmdline() {
    local grub_file="/etc/default/grub"
    if [[ ! -f "${grub_file}" ]]; then
        log_err "${grub_file} not found."
        return 1
    fi

    local cmdline_line updated_line new_content param
    cmdline_line="$(grep -E '^GRUB_CMDLINE_LINUX_DEFAULT=' "${grub_file}" | head -n1 || true)"
    if [[ -z "${cmdline_line}" ]]; then
        log_err "Could not find GRUB_CMDLINE_LINUX_DEFAULT in ${grub_file}."
        return 1
    fi

    backup_file "${grub_file}"
    updated_line="$(strip_managed_params "${cmdline_line}")"
    for param in "$@"; do
        updated_line="$(printf "%s" "${updated_line}" | sed -E "s/([\"'])$/ ${param}\1/")"
    done

    new_content="$(awk -v repl="${updated_line}" '
        /^GRUB_CMDLINE_LINUX_DEFAULT=/ && !done { print repl; done=1; next }
        { print }
    ' "${grub_file}")"
    write_priv_file "${grub_file}" "${new_content}"
    log_ok "Updated ${grub_file}: ${updated_line}"

    log_info "Regenerating GRUB configuration..."
    regenerate_grub
    log_ok "GRUB configuration updated."
}

update_systemd_boot_cmdline() {
    log_info "Updating systemd-boot entries under /boot/loader/entries/..."
    local entry content opts_line updated_opts new_content param
    for entry in /boot/loader/entries/*.conf; do
        [[ -f "${entry}" ]] || continue
        content="$(cat "${entry}")"
        opts_line="$(grep -E '^options[[:space:]]+' "${entry}" | head -n1 || true)"
        [[ -z "${opts_line}" ]] && continue
        backup_file "${entry}"
        updated_opts="$(strip_managed_params "${opts_line}")"
        for param in "$@"; do
            updated_opts+=" ${param}"
        done
        new_content="$(awk -v repl="${updated_opts}" '
            /^options[[:space:]]+/ && !done { print repl; done=1; next }
            { print }
        ' "${entry}")"
        write_priv_file "${entry}" "${new_content}"
        log_ok "Updated ${entry}"
    done
}

apply_bootloader() {
    log_section "Bootloader & Kernel Command-Line Optimization"

    if [[ "${DRY_RUN}" != "1" ]]; then
        ensure_priv_auth || return 1
    fi

    analyze_bootloader
    KERNEL_PARAMS_TO_ADD=()
    build_kernel_params

    local bootloader
    bootloader="$(detect_bootloader)"
    case "${bootloader}" in
        limine)
            update_limine_cmdline "${KERNEL_PARAMS_TO_ADD[@]}"
            ;;
        grub)
            update_grub_cmdline "${KERNEL_PARAMS_TO_ADD[@]}"
            ;;
        systemd-boot)
            update_systemd_boot_cmdline "${KERNEL_PARAMS_TO_ADD[@]}"
            ;;
        *)
            log_warn "Unknown bootloader. Add these kernel parameters manually: ${KERNEL_PARAMS_TO_ADD[*]}"
            ;;
    esac

    log_ok "Kernel parameters managed: ${KERNEL_PARAMS_TO_ADD[*]}"
}

revert_bootloader() {
    local limine_file="/etc/default/limine" grub_file="/etc/default/grub"
    local cleaned entry changed

    if [[ -f "${limine_file}" ]] && has_managed_params "${limine_file}"; then
        log_info "Cleaning managed kernel parameters from ${limine_file}..."
        backup_file "${limine_file}"
        cleaned="$(sed -E "/^KERNEL_CMDLINE\[[^]]+\]\+=/ s/[[:space:]]*(${BOOT_MANAGED_PARAM_REGEX})//g" "${limine_file}")"
        write_priv_file "${limine_file}" "${cleaned}"
        if command -v limine-update >/dev/null 2>&1; then
            run_priv limine-update
        fi
        log_ok "Limine kernel parameters reverted."
    fi

    if [[ -f "${grub_file}" ]] && has_managed_params "${grub_file}"; then
        log_info "Cleaning managed kernel parameters from ${grub_file}..."
        backup_file "${grub_file}"
        cleaned="$(sed -E "/^GRUB_CMDLINE_LINUX_DEFAULT=/ s/[[:space:]]*(${BOOT_MANAGED_PARAM_REGEX})//g" "${grub_file}")"
        write_priv_file "${grub_file}" "${cleaned}"
        regenerate_grub
        log_ok "GRUB kernel parameters reverted."
    fi

    local entry_file
    for entry_file in /boot/loader/entries/*.conf; do
        [[ -f "${entry_file}" ]] || continue
        has_managed_params "${entry_file}" || continue
        log_info "Cleaning managed kernel parameters from ${entry_file}..."
        backup_file "${entry_file}"
        cleaned="$(sed -E "/^options[[:space:]]/ s/[[:space:]]*(${BOOT_MANAGED_PARAM_REGEX})//g" "${entry_file}")"
        write_priv_file "${entry_file}" "${cleaned}"
        changed=1
    done
    if [[ "${changed:-0}" == "1" ]]; then
        log_ok "systemd-boot entries reverted."
    fi
}
