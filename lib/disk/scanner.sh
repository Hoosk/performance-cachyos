#!/usr/bin/env bash
# Disk scanning engine: collects reclaimable space candidates into item arrays.
# Each item carries: category, label, path, size (bytes), risk level and action.

DISK_ITEM_CAT=()
DISK_ITEM_LABEL=()
DISK_ITEM_PATH=()
DISK_ITEM_BYTES=()
DISK_ITEM_RISK=()
DISK_ITEM_ACTION=()

disk_scan_init() {
    DISK_ITEM_CAT=()
    DISK_ITEM_LABEL=()
    DISK_ITEM_PATH=()
    DISK_ITEM_BYTES=()
    DISK_ITEM_RISK=()
    DISK_ITEM_ACTION=()
    DISK_SCAN_DONE=0
    DISK_REPORT_SHOWN=0
}

disk_item_exists() {
    local path="$1" action="$2" i
    for i in "${!DISK_ITEM_PATH[@]}"; do
        if [[ "${DISK_ITEM_PATH[$i]}" == "${path}" && "${DISK_ITEM_ACTION[$i]}" == "${action}" ]]; then
            return 0
        fi
    done
    return 1
}

# disk_add_item <category> <label> <path> <bytes|-> <risk> <action>
disk_add_item() {
    local cat="$1" label="$2" path="$3" bytes="$4" risk="$5" action="$6"
    [[ "${bytes}" =~ ^[0-9]+$ ]] || bytes=0
    disk_item_exists "${path}" "${action}" && return 0
    DISK_ITEM_CAT+=("${cat}")
    DISK_ITEM_LABEL+=("${label}")
    DISK_ITEM_PATH+=("${path}")
    DISK_ITEM_BYTES+=("${bytes}")
    DISK_ITEM_RISK+=("${risk}")
    DISK_ITEM_ACTION+=("${action}")
}

# disk_add_dir_item <cat> <label> <path> <risk> <action> <min_bytes>
disk_add_dir_item() {
    local cat="$1" label="$2" path="$3" risk="$4" action="$5" min="${6:-1048576}" bytes
    [[ -e "${path}" ]] || return 0
    bytes="$(dir_size_bytes "${path}")"
    [[ "${bytes}" =~ ^[0-9]+$ ]] || bytes=0
    (( bytes < min )) && return 0
    disk_add_item "${cat}" "${label}" "${path}" "${bytes}" "${risk}" "${action}"
}

disk_scan() {
    if [[ "${DISK_SCAN_DONE}" == "1" ]]; then
        return 0
    fi
    disk_scan_init
    log_info "Scanning disks and reclaimable space (this can take a few seconds)..."
    scan_pacman_cache
    scan_aur_caches
    scan_system_logs
    scan_flatpak
    scan_dev_caches
    scan_dev_projects
    scan_containers
    scan_desktop_caches
    scan_btrfs
    scan_home_hotspots
    disk_sort_items
    DISK_SCAN_DONE=1
}

scan_pacman_cache() {
    command -v pacman >/dev/null 2>&1 || return 0
    local cache total candidates line size f sum=0
    cache="$(pacman-conf CacheDir 2>/dev/null | head -n1 || true)"
    [[ -n "${cache}" ]] || cache="/var/cache/pacman/pkg"
    cache="${cache%/}"
    [[ -d "${cache}" ]] || return 0
    total="$(dir_size_bytes "${cache}")"

    if command -v paccache >/dev/null 2>&1; then
        candidates="$(paccache -dk1 -duk0 -v 2>/dev/null || true)"
        while IFS= read -r f; do
            [[ -f "${f}" ]] || continue
            size="$(stat -c %s -- "${f}" 2>/dev/null || printf "0")"
            sum=$(( sum + size ))
        done < <(printf '%s\n' "${candidates}" | grep -oE "${cache}/[^[:space:]]+" || true)

        if (( sum > 1048576 )); then
            disk_add_item "Packages & Logs" "Pacman: outdated package versions" "${cache}" "${sum}" "SAFE" "paccache_old"
        fi
        if (( total > 536870912 )); then
            disk_add_item "Packages & Logs" "Pacman: purge full cache (packages can be re-downloaded)" "${cache}" "${total}" "SAFE" "paccache_purge"
        fi
    else
        if (( total > 536870912 )); then
            disk_add_item "Packages & Logs" "Pacman: full cache (pacman -Sc)" "${cache}" "${total}" "SAFE" "paccache_purge"
        fi
    fi

    line="$(pacman -Qtdq 2>/dev/null | wc -l || true)"
    [[ "${line}" =~ ^[0-9]+$ ]] || line=0
    if (( line > 0 )); then
        disk_add_item "Packages & Logs" "Orphan packages (${line} packages, size unknown)" "pacman-orphans" 0 "REBUILD" "orphans"
    fi
}

scan_aur_caches() {
    local home paru yay pikaur trizen dir
    home="$(get_target_home)"
    paru="${home}/.cache/paru/clone"
    yay="${home}/.cache/yay"
    pikaur="${home}/.cache/pikaur/build"
    trizen="${home}/.cache/trizen"

    disk_add_dir_item "AUR Caches" "Paru: AUR build clones" "${paru}" "SAFE" "rm_rf" 1048576
    disk_add_dir_item "AUR Caches" "Yay: AUR build cache" "${yay}" "SAFE" "rm_rf" 1048576
    disk_add_dir_item "AUR Caches" "Pikaur: AUR build cache" "${pikaur}" "SAFE" "rm_rf" 1048576
    disk_add_dir_item "AUR Caches" "Trizen: AUR build cache" "${trizen}" "SAFE" "rm_rf" 1048576

    for dir in /var/tmp/pamac-build-*; do
        [[ -d "${dir}" ]] || continue
        disk_add_dir_item "AUR Caches" "Pamac: AUR build cache" "${dir}" "SAFE" "rm_rf" 1048576
    done
}

scan_system_logs() {
    local journal coredumps
    journal="/var/log/journal"
    coredumps="/var/lib/systemd/coredump"

    if [[ -d "${journal}" ]]; then
        disk_add_dir_item "Packages & Logs" "systemd journal logs (vacuum to 2 weeks)" "${journal}" "SAFE" "journal_vacuum" 52428800
    fi
    if [[ -d "${coredumps}" ]]; then
        disk_add_dir_item "Packages & Logs" "systemd coredumps" "${coredumps}" "SAFE" "coredumps" 1048576
    fi
}

scan_flatpak() {
    command -v flatpak >/dev/null 2>&1 || return 0
    local line size total=0
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        size="$(parse_human_size "${line}")"
        total=$(( total + size ))
    done < <(flatpak list --runtime --columns=size 2>/dev/null || true)

    if (( total > 52428800 )); then
        disk_add_item "Packages & Logs" "Flatpak: unused runtimes (upper estimate)" "flatpak" "${total}" "SAFE" "flatpak_unused"
    fi
}

dev_cache_item() {
    local path="$1" label="$2" risk="$3"
    disk_add_dir_item "Development" "${label}" "${path}" "${risk}" "rm_rf" 1048576
}

scan_dev_caches() {
    local home
    home="$(get_target_home)"

    dev_cache_item "${home}/.cargo/registry/cache" "Rust: crate download cache" "SAFE"
    dev_cache_item "${home}/.cargo/git/db" "Rust: git dependency cache" "SAFE"
    dev_cache_item "${home}/.npm/_cacache" "Node: npm cache" "SAFE"
    dev_cache_item "${home}/.cache/yarn" "Node: Yarn cache" "SAFE"
    dev_cache_item "${home}/.local/share/pnpm/store" "Node: pnpm store" "SAFE"
    dev_cache_item "${home}/.bun/install/cache" "Node: Bun cache" "SAFE"
    dev_cache_item "${home}/.cache/pip" "Python: pip cache" "SAFE"
    dev_cache_item "${home}/.cache/uv" "Python: uv cache" "SAFE"
    dev_cache_item "${home}/.cache/pypoetry" "Python: Poetry cache" "SAFE"
    dev_cache_item "${home}/.cache/pre-commit" "Python: pre-commit cache" "SAFE"
    dev_cache_item "${home}/.cache/go-build" "Go: build cache" "SAFE"
    dev_cache_item "${home}/go/pkg/mod/cache/download" "Go: module download cache" "SAFE"
    dev_cache_item "${home}/.gradle/caches" "JVM: Gradle cache" "REBUILD"
    dev_cache_item "${home}/.m2/repository" "JVM: Maven local repository" "REBUILD"
    dev_cache_item "${home}/.cache/ccache" "C/C++: ccache" "SAFE"
    dev_cache_item "${home}/.ccache" "C/C++: ccache (legacy path)" "SAFE"
}

scan_dev_projects() {
    local home target proj size age count=0
    home="$(get_target_home)"

    while IFS= read -r -d '' cargo_toml; do
        (( count >= 25 )) && break
        proj="$(dirname "${cargo_toml}")"
        target="${proj}/target"
        [[ -d "${target}" ]] || continue
        size="$(dir_size_bytes "${target}")"
        (( size < 104857600 )) && continue
        age="$(path_age_days "${target}")"
        disk_add_item "Development" "Rust: target/ (last build ${age}d ago)" "${target}" "${size}" "REBUILD" "rm_rf"
        count=$(( count + 1 ))
    done < <(find "${home}" -maxdepth 5 -name "Cargo.toml" -not -path "*/.git/*" -not -path "*/target/*" -print0 2>/dev/null)

    count=0
    while IFS= read -r -d '' nm; do
        (( count >= 25 )) && break
        size="$(dir_size_bytes "${nm}")"
        (( size < 104857600 )) && continue
        age="$(path_age_days "${nm}")"
        disk_add_item "Development" "Node: node_modules/ (untouched ${age}d)" "${nm}" "${size}" "REBUILD" "rm_rf"
        count=$(( count + 1 ))
    done < <(find "${home}" -maxdepth 5 -type d -name "node_modules" \
        -not -path "*/.git/*" -not -path "${home}/.npm/*" -not -path "${home}/.cache/*" \
        -not -path "${home}/.local/share/pnpm/*" -not -path "${home}/.bun/*" -not -path "${home}/.cargo/*" \
        -prune -print0 2>/dev/null)
}

scan_containers() {
    local out line type reclaim sum
    if command -v docker >/dev/null 2>&1; then
        out="$(docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null || true)"
        if [[ -z "${out}" ]] && [[ "${EUID}" -eq 0 || "${DRY_RUN}" == "1" ]] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
            out="$(sudo docker system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null || true)"
        fi
        sum=0
        while IFS= read -r line; do
            [[ -z "${line}" ]] && continue
            type="${line%%|*}"
            [[ "${type}" == *"olume"* ]] && continue
            reclaim="${line#*|}"
            sum=$(( sum + $(parse_human_size "${reclaim}") ))
        done <<< "${out}"
        if (( sum > 52428800 )); then
            disk_add_item "Containers" "Docker: unused images, containers and build cache" "docker" "${sum}" "REBUILD" "docker_prune"
        fi
    fi

    if command -v podman >/dev/null 2>&1; then
        out="$(podman system df --format '{{.Type}}|{{.Reclaimable}}' 2>/dev/null || true)"
        sum=0
        while IFS= read -r line; do
            [[ -z "${line}" ]] && continue
            type="${line%%|*}"
            [[ "${type}" == *"olume"* ]] && continue
            reclaim="${line#*|}"
            sum=$(( sum + $(parse_human_size "${reclaim}") ))
        done <<< "${out}"
        if (( sum > 52428800 )); then
            disk_add_item "Containers" "Podman: unused images, containers and build cache" "podman" "${sum}" "REBUILD" "podman_prune"
        fi
    fi
}

scan_desktop_caches() {
    local home dir cache_dir
    home="$(get_target_home)"

    disk_add_dir_item "Desktop & Home" "Trash" "${home}/.local/share/Trash" "SAFE" "trash" 10485760
    disk_add_dir_item "Desktop & Home" "Thumbnail cache" "${home}/.cache/thumbnails" "SAFE" "rm_rf" 10485760

    for dir in \
        "${home}/.cache/mozilla" \
        "${home}/.cache/google-chrome" \
        "${home}/.cache/chromium" \
        "${home}/.cache/BraveSoftware" \
        "${home}/.cache/microsoft-edge" \
        "${home}/.cache/vivaldi" \
        "${home}/.cache/opera"; do
        disk_add_dir_item "Desktop & Home" "Browser cache: $(basename "${dir}")" "${dir}" "SAFE" "rm_rf" 52428800
    done

    disk_add_dir_item "Desktop & Home" "Steam: shader cache" "${home}/.steam/steam/steamapps/shadercache" "REBUILD" "rm_rf" 104857600
    disk_add_dir_item "Desktop & Home" "Steam: shader cache" "${home}/.local/share/Steam/steamapps/shadercache" "REBUILD" "rm_rf" 104857600

    local app count=0
    for cache_dir in "${home}/.var/app/"*/cache; do
        [[ -d "${cache_dir}" ]] || continue
        (( count >= 10 )) && break
        app="$(basename "$(dirname "${cache_dir}")")"
        disk_add_dir_item "Desktop & Home" "Flatpak app cache: ${app}" "${cache_dir}" "SAFE" "rm_rf" 52428800
        count=$(( count + 1 ))
    done

    local sub size count=0
    while read -r size sub; do
        (( count >= 5 )) && break
        [[ -d "${sub}" ]] || continue
        disk_add_item "Desktop & Home" "Largest ~/.cache entry (review before deleting)" "${sub}" "${size}" "MANUAL" "none"
        count=$(( count + 1 ))
    done < <(du -x --max-depth=1 --block-size=1 "${home}/.cache" 2>/dev/null | sort -nr | tail -n +2)
}

scan_btrfs() {
    [[ "$(detect_root_fstype)" == "btrfs" ]] || return 0
    local count size ts dir
    count="$(detect_btrfs_snapshots)"
    if (( count > 0 )); then
        size="$(btrfs filesystem du -s --raw /.snapshots 2>/dev/null | awk 'END { print $1 }' || true)"
        [[ "${size}" =~ ^[0-9]+$ ]] || size=0
        disk_add_item "Btrfs" "Snapper snapshots (${count} snapshots, review with 'snapper list')" "/.snapshots" "${size}" "MANUAL" "none"
    fi

    if ts="$(detect_timeshift_dir)"; then
        size="$(dir_size_bytes "${ts}")"
        (( size < 104857600 )) && return 0
        disk_add_item "Btrfs" "Timeshift snapshots (manage with timeshift)" "${ts}" "${size}" "MANUAL" "none"
    fi
}

scan_home_hotspots() {
    local home size path count=0
    home="$(get_target_home)"

    while IFS=$'\t' read -r -d '' size path; do
        (( count >= 6 )) && break
        [[ "${path}" == "${home}" ]] && continue
        [[ -e "${path}" ]] || continue
        disk_add_item "Home Hotspots" "Largest top-level directory" "${path}" "${size}" "MANUAL" "none"
        count=$(( count + 1 ))
    done < <(du -0 -x --max-depth=1 --block-size=1 "${home}" 2>/dev/null | sort -z -nr | tail -z -n +2)

    count=0
    while IFS=$'\t' read -r -d '' size path; do
        (( count >= 10 )) && break
        disk_add_item "Home Hotspots" "Large file (over 250 MiB)" "${path}" "${size}" "MANUAL" "none"
        count=$(( count + 1 ))
    done < <(find "${home}" -xdev -type f -size +250M -printf '%s\t%p\0' 2>/dev/null | sort -z -t $'\t' -k1,1nr | head -z -n 10)
}

disk_sort_items() {
    local i idx risk_rank
    local -a order=()
    local -a cat=() label=() path=() bytes=() risk=() action=()

    if (( ${#DISK_ITEM_BYTES[@]} == 0 )); then
        return 0
    fi

    mapfile -t order < <(
        for i in "${!DISK_ITEM_BYTES[@]}"; do
            case "${DISK_ITEM_RISK[$i]}" in
                SAFE) risk_rank=0 ;;
                REBUILD) risk_rank=1 ;;
                *) risk_rank=2 ;;
            esac
            printf '%s\t%s\t%s\n' "${risk_rank}" "${DISK_ITEM_BYTES[$i]}" "${i}"
        done | sort -t $'\t' -k1,1n -k2,2nr | cut -f3
    )

    for idx in "${order[@]}"; do
        cat+=("${DISK_ITEM_CAT[$idx]}")
        label+=("${DISK_ITEM_LABEL[$idx]}")
        path+=("${DISK_ITEM_PATH[$idx]}")
        bytes+=("${DISK_ITEM_BYTES[$idx]}")
        risk+=("${DISK_ITEM_RISK[$idx]}")
        action+=("${DISK_ITEM_ACTION[$idx]}")
    done

    DISK_ITEM_CAT=("${cat[@]}")
    DISK_ITEM_LABEL=("${label[@]}")
    DISK_ITEM_PATH=("${path[@]}")
    DISK_ITEM_BYTES=("${bytes[@]}")
    DISK_ITEM_RISK=("${risk[@]}")
    DISK_ITEM_ACTION=("${action[@]}")
}

disk_count_by_risk() {
    local risk="$1" i count=0
    for i in "${!DISK_ITEM_RISK[@]}"; do
        [[ "${DISK_ITEM_RISK[$i]}" == "${risk}" ]] && count=$(( count + 1 ))
    done
    printf "%d" "${count}"
}

disk_sum_by_risk() {
    local risk="$1" i sum=0
    for i in "${!DISK_ITEM_RISK[@]}"; do
        [[ "${DISK_ITEM_RISK[$i]}" == "${risk}" ]] && sum=$(( sum + DISK_ITEM_BYTES[$i] ))
    done
    printf "%d" "${sum}"
}

disk_total_reclaimable() {
    printf "%d" "$(( $(disk_sum_by_risk SAFE) + $(disk_sum_by_risk REBUILD) ))"
}
