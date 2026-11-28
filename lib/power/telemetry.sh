#!/usr/bin/env bash
# Power telemetry: sleep modes, S0ix residency, wakeups, ASPM and battery health.

analyze_hardware() {
    log_section "Hardware & System Summary"
    local vendor product cpu kernel distro bootloader root_fs arch_note
    vendor="$(cat /sys/devices/virtual/dmi/id/sys_vendor 2>/dev/null || printf "Unknown")"
    product="$(cat /sys/devices/virtual/dmi/id/product_name 2>/dev/null || printf "Unknown")"
    cpu="$(grep -m1 'model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2 | xargs || printf "Unknown")"
    kernel="$(uname -r)"
    distro="$(detect_distro_name)"
    bootloader="$(detect_bootloader)"
    root_fs="$(detect_root_fstype)"
    if is_arch_family; then
        arch_note="Arch family"
    else
        arch_note="non-Arch family (best effort)"
    fi

    log_kv "Device:" "${vendor} ${product}"
    log_kv "CPU:" "${cpu}"
    log_kv "Distro:" "${distro} (kernel ${kernel}, ${arch_note})"
    log_kv "Initramfs:" "$(detect_initramfs)"
    log_kv "Bootloader:" "${bootloader} | Root FS: ${root_fs}"
    log_kv "AUR helper:" "$(detect_aur_helper)"
    log_kv "Cmdline:" "$(cat /proc/cmdline 2>/dev/null)"
}

analyze_sleep() {
    log_section "Sleep Mode & Hardware Residency Telemetry"
    local mem_sleep state succ fail last_hw total_hw sys_res cpu_res
    mem_sleep="$(cat /sys/power/mem_sleep 2>/dev/null || printf "unknown")"
    state="$(cat /sys/power/state 2>/dev/null || printf "unknown")"
    log_kv "Sleep modes:" "${mem_sleep}"
    log_kv "Power states:" "${state}"

    if [[ "${mem_sleep}" == *"[s2idle]"* && "${mem_sleep}" == *"deep"* ]]; then
        log_warn "Currently using [s2idle] (Modern Standby), but hardware S3 (deep) is also advertised by the BIOS."
    elif [[ "${mem_sleep}" == *"[deep]"* ]]; then
        log_ok "Currently using [deep] (ACPI S3)."
    fi

    succ="$(cat /sys/power/suspend_stats/success 2>/dev/null || printf "0")"
    fail="$(cat /sys/power/suspend_stats/fail 2>/dev/null || printf "0")"
    last_hw="$(cat /sys/power/suspend_stats/last_hw_sleep 2>/dev/null || printf "0")"
    total_hw="$(cat /sys/power/suspend_stats/total_hw_sleep 2>/dev/null || printf "0")"
    sys_res="$(cat /sys/devices/system/cpu/cpuidle/low_power_idle_system_residency_us 2>/dev/null || printf "0")"
    cpu_res="$(cat /sys/devices/system/cpu/cpuidle/low_power_idle_cpu_residency_us 2>/dev/null || printf "0")"

    log_kv "Suspend cycles:" "${succ} successful, ${fail} failed"
    log_kv "Last HW residency:" "$(( last_hw / 60000000 )) min (${last_hw} us)"
    log_kv "Total HW residency:" "$(( total_hw / 60000000 )) min (${total_hw} us)"
    log_kv "S0ix residency:" "system $(( sys_res / 60000000 )) min | cpu $(( cpu_res / 60000000 )) min"

    local image_size
    image_size="$(cat /sys/power/image_size 2>/dev/null || printf "0")"
    log_kv "Hibernation image:" "$(fmt_bytes "${image_size}") max target"
}

analyze_wakeups() {
    log_section "Wakeup Sources & Spurious Interrupts"
    local wf wname wact tmp
    tmp="$(mktemp)"

    for wf in /sys/class/wakeup/wakeup*; do
        [[ -d "${wf}" ]] || continue
        wname="$(cat "${wf}/name" 2>/dev/null || printf "unknown")"
        wact="$(cat "${wf}/active_count" 2>/dev/null || printf "0")"
        [[ "${wact}" =~ ^[0-9]+$ ]] || wact=0
        if (( wact > 10 )); then
            printf "%s\t%s\n" "${wact}" "${wname}" >> "${tmp}"
        fi
    done
    if [[ -s "${tmp}" ]]; then
        log_info "Top active kernel wakeup sources:"
        sort -t $'\t' -k1,1nr "${tmp}" | head -n 10 | while IFS=$'\t' read -r wact wname; do
            printf "  - %-30s active_count=%s\n" "${wname}" "${wact}"
        done
    else
        log_info "No wakeup sources with significant activity."
    fi
    rm -f "${tmp}"

    log_info "I2C / PCI devices currently allowed to wake the system:"
    local found=0 wpath dev_dir dev_id dev_desc
    for wpath in /sys/bus/i2c/devices/*/power/wakeup /sys/bus/pci/devices/*/power/wakeup; do
        [[ -f "${wpath}" ]] || continue
        [[ "$(cat "${wpath}" 2>/dev/null)" == "enabled" ]] || continue
        found=1
        dev_dir="$(dirname "$(dirname "${wpath}")")"
        dev_id="$(basename "${dev_dir}")"
        if [[ "${wpath}" == *"/pci/"* ]]; then
            dev_desc="$(lspci -s "${dev_id}" 2>/dev/null || printf "PCI device")"
        else
            dev_desc="I2C HID/Touchpad ($(cat "${dev_dir}/name" 2>/dev/null || printf "i2c"))"
        fi
        log_warn "Wakeup ENABLED on ${dev_id}: ${dev_desc}"
    done
    if (( found == 0 )); then
        log_ok "No I2C/PCI wakeup sources enabled."
    fi
}

analyze_pcie() {
    log_section "PCIe ASPM, Runtime PM & NVMe Power State"
    local aspm_policy pci_on_count ctrl nv nv_name nv_model nv_d3
    aspm_policy="$(cat /sys/module/pcie_aspm/parameters/policy 2>/dev/null || printf "unknown")"
    log_kv "PCIe ASPM policy:" "${aspm_policy}"
    if [[ "${aspm_policy}" == *"[default]"* ]]; then
        log_warn "PCIe ASPM is [default]. 'powersupersave' or 'powersave' helps NVMe/Wi-Fi reach L1.2 for S0ix."
    elif [[ "${aspm_policy}" != "unknown" ]]; then
        log_ok "PCIe ASPM policy is tuned."
    fi

    pci_on_count=0
    for ctrl in /sys/bus/pci/devices/*/power/control; do
        [[ -f "${ctrl}" ]] || continue
        [[ "$(cat "${ctrl}" 2>/dev/null)" == "on" ]] && pci_on_count=$(( pci_on_count + 1 ))
    done
    log_kv "PCI Runtime PM forced on:" "${pci_on_count} devices"

    for nv in /sys/class/nvme/nvme*; do
        [[ -d "${nv}" ]] || continue
        nv_name="$(basename "${nv}")"
        nv_model="$(cat "${nv}/model" 2>/dev/null | xargs || printf "Unknown")"
        nv_d3="$(cat "${nv}/device/d3cold_allowed" 2>/dev/null || printf "?")"
        log_kv "NVMe ${nv_name}:" "${nv_model} (d3cold_allowed=${nv_d3})"
    done
}

analyze_battery() {
    log_section "Battery Health & Charge Thresholds"
    local bat found=0 name capacity status threshold
    for bat in /sys/class/power_supply/BAT*; do
        [[ -d "${bat}" ]] || continue
        found=1
        name="$(basename "${bat}")"
        capacity="$(cat "${bat}/capacity" 2>/dev/null || printf "?")"
        status="$(cat "${bat}/status" 2>/dev/null || printf "?")"
        if [[ -f "${bat}/charge_control_end_threshold" ]]; then
            threshold="$(cat "${bat}/charge_control_end_threshold" 2>/dev/null || printf "?")"
            log_kv "${name}:" "charge=${capacity}% status=${status} limit=${threshold}%"
        else
            log_kv "${name}:" "charge=${capacity}% status=${status} (no charge limit interface)"
        fi
    done
    (( found == 0 )) && log_info "No battery detected (desktop or VM)."

    log_kv "Platform modules:" "$(detect_platform_modules)"
}
