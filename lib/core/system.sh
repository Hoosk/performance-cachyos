#!/usr/bin/env bash
# Generic Arch Linux family detection helpers (Arch, EndeavourOS, Manjaro,
# Garuda, CachyOS, Artix, ArcoLinux, ...) and hardware/filesystem probes.

get_target_user() {
    if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
        printf "%s" "${SUDO_USER}"
    else
        id -un
    fi
}

get_target_home() {
    local usr home
    usr="$(get_target_user)"
    home="$(getent passwd "${usr}" | cut -d: -f6 || true)"
    [[ -n "${home}" ]] || home="${HOME:-/root}"
    printf "%s" "${home}"
}

detect_distro_id() {
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        ( . /etc/os-release; printf "%s" "${ID:-unknown}" )
    else
        printf "unknown"
    fi
}

detect_distro_name() {
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        ( . /etc/os-release; printf "%s" "${PRETTY_NAME:-${NAME:-unknown}}" )
    else
        printf "unknown"
    fi
}

is_arch_family() {
    local id like
    id="$(detect_distro_id)"
    like=""
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        like="$( . /etc/os-release; printf "%s" "${ID_LIKE:-}" )"
    fi
    case "${id}" in
        arch|archarm|artix|cachyos|endeavouros|garuda|manjaro|arcolinux|rebornos|archcraft|biglinux)
            return 0 ;;
    esac
    [[ "${like}" == *arch* ]]
}

detect_aur_helper() {
    local helper
    for helper in paru yay pikaur trizen; do
        if command -v "${helper}" >/dev/null 2>&1; then
            printf "%s" "${helper}"
            return 0
        fi
    done
    printf "none"
}

detect_initramfs() {
    if [[ -f /etc/mkinitcpio.conf ]]; then
        printf "mkinitcpio"
    elif command -v dracut >/dev/null 2>&1 || [[ -d /etc/dracut.conf.d ]]; then
        printf "dracut"
    elif command -v booster >/dev/null 2>&1 || [[ -f /etc/booster.yaml ]]; then
        printf "booster"
    else
        printf "unknown"
    fi
}

# True (0) when the initramfs does NOT resolve the hibernation device natively
# and the kernel command line needs explicit resume= / resume_offset= params.
initramfs_needs_resume_param() {
    local initramfs hooks_line
    initramfs="$(detect_initramfs)"
    case "${initramfs}" in
        mkinitcpio)
            hooks_line="$(grep -E '^HOOKS=' /etc/mkinitcpio.conf 2>/dev/null || true)"
            [[ "${hooks_line}" != *systemd* ]]
            ;;
        *)
            return 0
            ;;
    esac
}

detect_bootloader() {
    if [[ -f /etc/default/limine ]] || command -v limine-update >/dev/null 2>&1; then
        printf "limine"
    elif [[ -d /boot/loader/entries ]] || [[ -f /boot/loader/loader.conf ]]; then
        printf "systemd-boot"
    elif [[ -f /etc/default/grub ]] && { command -v grub-mkconfig >/dev/null 2>&1 || command -v grub2-mkconfig >/dev/null 2>&1 || command -v update-grub >/dev/null 2>&1; }; then
        printf "grub"
    else
        printf "unknown"
    fi
}

detect_root_fstype() {
    findmnt -n -o FSTYPE / 2>/dev/null || printf "unknown"
}

detect_root_source() {
    findmnt -n -o SOURCE / 2>/dev/null | sed 's/\[.*\]//' || true
}

detect_root_uuid() {
    local src uuid
    src="$(detect_root_source)"
    uuid="$(findmnt -n -o UUID / 2>/dev/null | head -n1 || true)"
    if [[ -z "${uuid}" && -n "${src}" ]]; then
        uuid="$(lsblk -no UUID "${src}" 2>/dev/null | head -n1 || true)"
    fi
    if [[ -z "${uuid}" && -n "${src}" ]]; then
        uuid="$(blkid -s UUID -o value "${src}" 2>/dev/null || true)"
    fi
    printf "%s" "${uuid}"
}

# Print the first disk-backed swap device (ignores zram), or nothing.
detect_disk_swap() {
    local name type
    while read -r name type _; do
        [[ "${name}" == "Filename" || -z "${name}" ]] && continue
        [[ "${name}" == *"/zram"* ]] && continue
        printf "%s" "${name}"
        return 0
    done < /proc/swaps
}

swap_uuid_for() {
    local dev="$1"
    lsblk -no UUID "${dev}" 2>/dev/null | head -n1 || true
}

mem_total_gb() {
    local kb
    kb="$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null || printf "0")"
    LC_ALL=C awk -v kb="${kb}" 'BEGIN { printf "%d", (kb + 1048575) / 1048576 }'
}

recommended_swap_gb() {
    local ram image_bytes image_gb target
    ram="$(mem_total_gb)"
    image_bytes="$(cat /sys/power/image_size 2>/dev/null || printf "0")"
    [[ "${image_bytes}" =~ ^[0-9]+$ ]] || image_bytes=0
    if (( image_bytes > 0 )); then
        image_gb=$(( (image_bytes + 1073741823) / 1073741824 ))
        target=$(( image_gb + 4 ))
    else
        target=$(( ram / 2 + 4 ))
    fi
    (( target < 8 )) && target=8
    (( target > ram + 2 )) && target=$(( ram + 2 ))
    printf "%d" "${target}"
}

detect_battery_threshold_path() {
    local bat
    for bat in /sys/class/power_supply/BAT*; do
        [[ -d "${bat}" ]] || continue
        if [[ -f "${bat}/charge_control_end_threshold" ]]; then
            printf "%s" "${bat}/charge_control_end_threshold"
            return 0
        fi
        if [[ -f "${bat}/charge_control_start_threshold" ]]; then
            printf "%s" "${bat}/charge_control_end_threshold"
            return 0
        fi
    done
    return 1
}

detect_platform_modules() {
    local mod loaded=()
    for mod in thinkpad_acpi ideapad_laptop ideapad_acpi asus_nb_wmi asus_wmi dell_laptop lg_laptop framework_laptop system76_acpi hp_wmi acer_wmi; do
        if [[ -d "/sys/module/${mod}" ]]; then
            loaded+=("${mod}")
        fi
    done
    printf "%s" "${loaded[*]:-none}"
}

detect_btrfs_snapshots() {
    local count=0
    if [[ -d /.snapshots ]]; then
        count="$(find /.snapshots -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l)"
    fi
    printf "%d" "${count}"
}

detect_timeshift_dir() {
    local dir
    for dir in /timeshift /run/timeshift/backup; do
        if [[ -d "${dir}" ]]; then
            printf "%s" "${dir}"
            return 0
        fi
    done
    return 1
}
