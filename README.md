# Arch Linux Standby, Power & Disk Optimizer

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Platform: Arch Linux family](https://img.shields.io/badge/Distro-Arch%20%7C%20EndeavourOS%20%7C%20Manjaro%20%7C%20Garuda%20%7C%20CachyOS-1793d1)](https://archlinux.org/)
[![Shell: Bash](https://img.shields.io/badge/Shell-Bash-4EAA25)](https://www.gnu.org/software/bash/)

A modular, hardware-agnostic CLI toolkit for **Arch Linux family laptops** (Arch, EndeavourOS, Manjaro, Garuda, CachyOS, Artix, ...) focused on two things:

1. **Diagnose and eliminate standby battery drain** (`s2idle` / Modern Standby / `S0ix`, ACPI `S3`, `suspend-then-hibernate`).
2. **Analyze real disk usage and decide what to reclaim**, with a console report and an interactive cleanup selector.

No heavy TUI, no external metrics stack: just readable terminal tables, usage bars, actionable categories and explicit confirmation before anything is deleted.

---

## Why Does My Linux Laptop Drain Battery With the Lid Closed?

Modern x86 laptops (especially Intel 12th-15th Gen / Core Ultra and AMD Ryzen) rely on **`s2idle` (Modern Standby / S0ix)** instead of traditional motherboard-enforced **ACPI S3 (`deep`)** sleep.

In `s2idle`, the system stays in ACPI state `S0` while software freezes user tasks, relying on **every PCIe/I2C device** entering deep runtime power states (`D3cold` / PCIe `L1.2`) so the SoC can reach hardware low-power residency (`Package C10` / `SLP_S0`). In practice, three common issues ruin standby battery life on Linux:

1. **Spurious I2C & PCIe Wakeups:** Touchpads (`i2c_hid_acpi`) and USB/Thunderbolt root ports remain configured as wakeup sources, firing hundreds of thousands of interrupts and waking the SoC inside your backpack.
2. **Blocked S0ix Residency:** Default PCIe ASPM policies (`[default]`) and PCI devices locked in `power/control=on` prevent NVMe SSDs and Wi-Fi controllers from entering `L1.2`, blocking hardware `S0ix` residency completely.
3. **ZRAM-Only Setups Cannot Hibernate:** Many Arch-based distributions ship with fast `zram` in RAM and no disk-backed swap. When `systemd` attempts `suspend-then-hibernate`, it silently falls back to `suspend`-only, draining 2-3.5 W continuously instead of dropping to **0.0 W** after a couple of hours.

---

## Key Features

### Power & Standby

- **Deep telemetry (`--analyze`):**
  Reads `/sys/power/suspend_stats`, S0ix hardware vs. software residency, noisy `/sys/class/wakeup` sources, PCIe ASPM policy, NVMe `d3cold`, swap/ZRAM priorities, battery charge limits and platform modules without requiring root.
- **Spurious wakeup & Runtime PM udev rules (`--udev`):**
  Dynamically detects I2C HID touchpads and PCIe/USB/Thunderbolt bridges with wakeup enabled and generates `/etc/udev/rules.d/99-standby-optimizer.rules`, preserving the RTC/ACPI alarm (`ACPI000E` / `rtc0`) needed for `suspend-then-hibernate`.
- **Hibernation-aware swapfiles (`--swap`):**
  Detects existing disk-backed swap and leaves it untouched. Otherwise provisions a dedicated Btrfs `@swap` subvolume (excluded from root snapshots) or a standard ext4/XFS swapfile with priority `0`, keeping `zram` as the primary in-RAM swap. `--swap-size auto` sizes the file from the kernel hibernation image target.
- **systemd sleep configuration (`--systemd`) and live S3 test (`--test-deep`):**
  Clean drop-ins under `/etc/systemd/sleep.conf.d/` and `/etc/systemd/logind.conf.d/`, plus a safe 15-second `rtcwake` test for laptops whose BIOS still exposes `deep` (S3).
- **Multi-bootloader kernel tuning (`--bootloader`):**
  Auto-detects **GRUB**, **systemd-boot** and **Limine**, injecting `pcie_aspm.policy`, `mem_sleep_default`, and `resume` parameters idempotently with automatic backups. Resume handling is initramfs-aware: the `mkinitcpio` `systemd` hook uses native `HibernateLocation`; otherwise `resume=UUID=...` plus `resume_offset=...` are generated for swapfiles (`btrfs inspect-internal map-swapfile` or `filefrag`).
- **Battery awareness:**
  Detects standard `charge_control_end_threshold` interfaces and platform drivers (`thinkpad_acpi`, `ideapad_laptop`, `asus_nb_wmi`, `dell_laptop`, `lg_laptop`, `framework_laptop`, `system76_acpi`, ...).

### Disk Analysis & Cleanup

- **Two-phase workflow:** a **read-only radiography** of disk usage followed by a **numbered interactive selector**. Nothing is deleted during analysis.
- **Risk-based decisions:** every candidate is labeled as:
  - `SAFE` - regenerable caches, old logs, trash and thumbnails; no active user documents are lost (emptying Trash permanently discards what was already deleted).
  - `REBUILD` - re-downloaded or regenerated on demand (`target/`, `node_modules/`, orphan packages, container images).
  - `MANUAL` - never auto-cleaned (Btrfs snapshots, large files, top-level directories); review only.
- **Filesystem overview:** usage bars for `/`, `/home` and `/boot`, plus Btrfs allocation details and snapshot counts.
- **Package, system and log candidates:**
  - Pacman cache (outdated versions and optional full purge), orphan packages.
  - AUR build caches: `paru`, `yay`, `pikaur`, `trizen`, `pamac`.
  - Flatpak unused runtimes, `systemd` journal vacuum, coredumps.
- **Development caches and build artifacts:**
  - Rust: `~/.cargo` download caches and per-project `target/` directories with age.
  - Node: npm/pnpm/yarn/Bun caches and large `node_modules/` directories.
  - Python: pip, uv, Poetry, pre-commit caches.
  - Go: build cache and module download cache.
  - JVM: Gradle caches and Maven local repository.
  - C/C++: ccache.
- **Containers:** Docker and Podman reclaimable images/containers/build cache (volumes are intentionally excluded).
- **Desktop and home hotspots:** trash, thumbnails, browser caches, Steam shader caches, Flatpak app caches, largest `~/.cache` entries, largest top-level home directories and files over 250 MiB.
- **Btrfs snapshots:** Snapper and Timeshift usage is reported as `MANUAL` review items.
- **Interactive selector:** choose individual items, ranges, `s` for all `SAFE`, `a` for `SAFE + REBUILD`, or `q` to abort. A before/after `df` delta reports the space actually freed.

### Safety

- **Dry-run everywhere (`--dry-run`):** preview commands and file contents without touching the system.
- **Automatic backups:** modified files are copied to `/var/backups/standby-optimizer/` before editing.
- **Symmetric revert (`--revert`):** removes udev rules, systemd drop-ins, managed swap storage and kernel parameters from **all** supported bootloaders, not just one.
- **Keyring integration (`--setup-keyring`):** stores the sudo password in `libsecret` (GNOME Keyring / KeePassXC) or KDE KWallet via `SUDO_ASKPASS`, so this CLI can run without prepending `sudo`.

---

## Project Structure

```text
performance-cachyos/
├── optimize-standby.sh          # CLI entrypoint, flag parsing and interactive menu
├── LICENSE                      # MIT License
├── README.md                    # Documentation
└── lib/
    ├── core/
    │   ├── common.sh            # Logging, bars, dry-run, privileged I/O, backups
    │   ├── system.sh            # Arch-family, initramfs, bootloader, FS and hardware probes
    │   ├── auth.sh              # Desktop keyring integration (libsecret / KWallet)
    │   └── askpass-keyring.sh   # SUDO_ASKPASS helper
    ├── disk/
    │   ├── scanner.sh           # Reclaimable-space engine (items, sizes, risk, action)
    │   ├── report.sh            # Filesystem overview, category summary, item tables
    │   └── cleanup.sh           # Interactive selector and action executors
    ├── power/
    │   ├── telemetry.sh         # Sleep/S0ix, wakeups, ASPM, NVMe and battery audit
    │   ├── udev_wakeup.sh       # Wakeup/Runtime PM udev rules (apply + revert)
    │   └── systemd_sleep.sh     # sleep.conf/logind drop-ins, S3 test (apply + revert)
    └── boot/
        ├── swap_hibernate.sh    # Swapfile provisioning, resume offset, revert
        └── bootloader.sh        # GRUB / systemd-boot / Limine kernel parameters
```

Each domain owns its full lifecycle: analysis, application and reversion. There is no duplicated detection logic between modules.

---

## Quick Start

### 1. Clone the repository

```bash
git clone https://github.com/Hoosk/performance-cachyos.git
cd performance-cachyos
```

### 2. Run a non-invasive audit (no root needed)

```bash
./optimize-standby.sh --analyze
```

### 3. Inspect disk usage and cleanup candidates only

```bash
./optimize-standby.sh --disk
```

### 4. Preview all optimizations

```bash
./optimize-standby.sh --all --dry-run
```

### 5. Apply changes

Run the interactive menu:

```bash
./optimize-standby.sh
```

Or run the full automated pipeline (optionally storing the sudo password in your desktop keyring first):

```bash
./optimize-standby.sh --setup-keyring
./optimize-standby.sh --all -y
```

With `-y`, disk cleanup automatically selects `SAFE` items. Use `--clean-dev` to also include `Development` caches and build artifacts in automatic mode:

```bash
./optimize-standby.sh --clean --clean-dev -y
```

---

## CLI Reference

```text
Usage: optimize-standby.sh [ACTIONS] [OPTIONS]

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
  --sleep-mode <mode>    Target sleep mode: s2idle | deep | auto (default: auto)
  --hibernate-delay <t>  Time in suspend before hibernating to disk (default: 2h)
  --swap-size <GB>       Swapfile size in GiB, or 'auto' for hibernation image + 4 GiB
  --dry-run              Preview all commands and file changes without modifying the system
  -y, --yes              Non-interactive mode (assume yes, safe cleanup selection)
  -h, --help             Show this help message
```

---

## Disk Analysis and Decision Workflow

`--disk` and `--clean` share the same scanner. The report is organized in four blocks:

1. **Disk Overview** - usage bars, free space, Btrfs allocation and snapshot count.
2. **Reclaimable Space by Category** - aggregated sizes for packages/logs, AUR, development, containers, desktop, Btrfs and home hotspots.
3. **Cleanup Candidates** - numbered items grouped by `SAFE`, `REBUILD` and `MANUAL`, with size and path.
4. **Disk Summary** - total automatable space and manual review volume.

During `--clean`, the selector accepts:

```text
1 3 5-7   individual items and ranges
s         all SAFE items
d         all SAFE + Development items (dev caches and build artifacts)
a         all SAFE + REBUILD items
q         quit without deleting anything
```

Example session:

```text
Select items to clean:
  numbers/ranges (e.g. 1 3 5-7), s = SAFE only, a = SAFE + REBUILD, q = quit
Your selection [s]: 1 3 5-7

=== Cleanup Plan ===
  [  1]   8.4 GiB  Trash
  [  3]   5.8 GiB  Pacman: purge full cache (packages can be re-downloaded)
  ...
[INFO] Cleanup cancelled.
```

Pacman "outdated versions" and "full purge" entries may overlap in the totals; the report explicitly notes this. Container volumes and all `MANUAL` items are never deleted automatically.

---

## Testing Hardware S3 (`deep`) vs `s2idle`

If `--analyze` reports that the BIOS advertises both `[s2idle] deep` in `/sys/power/mem_sleep`, you can safely test whether the laptop wakes cleanly from S3 using the built-in 15-second RTC alarm test:

```bash
./optimize-standby.sh --test-deep
```

If the display, keyboard and Wi-Fi resume cleanly after 15 seconds, make `deep` permanent:

```bash
./optimize-standby.sh --systemd --bootloader --sleep-mode deep
```

---

## Hibernation and Resume Details

- If a disk-backed swap device already exists (partition or file), `--swap` reports it and does not alter your configuration.
- On Btrfs, the swapfile lives in a dedicated `@swap` subvolume so root snapshots are never blocked.
- With the `mkinitcpio` `systemd` hook, hibernation resumes natively through `HibernateLocation`; no `resume=` parameter is needed.
- With classic initramfs hooks (`udev`/`busybox` or dracut), `--bootloader` adds `resume=UUID=<root>` and computes `resume_offset` for swapfiles.
- `--swap-size auto` targets the kernel hibernation image size plus a safety margin, bounded between 8 GiB and RAM + 2 GiB.

---

## Reverting Changes

Every modified system file (`/etc/fstab`, `/etc/default/limine`, `/etc/default/grub`, systemd-boot entries, etc.) is backed up to `/var/backups/standby-optimizer/` before editing. To roll back all managed configurations, udev rules, systemd drop-ins, swap storage and kernel parameters:

```bash
./optimize-standby.sh --revert
```

Use `--revert --dry-run` to preview the rollback first.

---

## Compatibility Notes

- **Target:** Arch Linux family with `systemd`, `pacman` and standard sysfs power interfaces.
- **Filesystems:** Btrfs (`@swap` subvolume, NoCoW swapfile), ext4 and XFS.
- **Bootloaders:** GRUB, systemd-boot and Limine.
- **Initramfs:** `mkinitcpio`, `dracut` and `booster` detection.
- **AUR helpers:** `paru`, `yay`, `pikaur`, `trizen` and `pamac`.
- `--analyze` and `--disk` are read-only and can run without root. Applying changes requires root, either via `sudo` or the optional desktop keyring integration.

---

## License

Released under the [MIT License](LICENSE).
