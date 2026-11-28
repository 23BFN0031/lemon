#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
#  0. Global Failure / Exit Cleanup Trap
# ==============================================================================
CRED_TMP=""
INSTALL_MOUNTED=0

cleanup() {
    local exit_code=$?
    if [[ -n "$CRED_TMP" && -f "$CRED_TMP" ]]; then
        rm -f "$CRED_TMP"
    fi
    if (( INSTALL_MOUNTED == 1 )); then
        if swapon --show=NAME --noheadings 2>/dev/null | grep -qx '/mnt/swap/swapfile'; then
            swapoff /mnt/swap/swapfile 2>/dev/null || true
        fi
        if mountpoint -q /mnt 2>/dev/null; then
            umount -R /mnt 2>/dev/null || true
        fi
    fi
    if (( exit_code != 0 )); then
        echo "" >&2
        echo "ERROR: Installation failed (exit code $exit_code). Cleaned up mounts and temp files." >&2
    fi
}
trap cleanup EXIT

# ==============================================================================
#  1. Pre-Installation Safety & Environment Checks
# ==============================================================================
if [[ $EUID -ne 0 ]]; then
    echo "ERROR: Run this script as root inside the CachyOS Live ISO." >&2
    exit 1
fi

if [[ ! -d /sys/firmware/efi/efivars ]]; then
    echo "ERROR: System is not booted in UEFI mode. Limine UEFI setup requires UEFI." >&2
    exit 1
fi

if mountpoint -q /mnt 2>/dev/null; then
    echo "ERROR: /mnt is already mounted. Unmount /mnt manually before running this installer." >&2
    exit 1
fi

if ! curl -fsI --connect-timeout 4 https://mirror.cachyos.org &>/dev/null \
   && ! ping -c 1 -W 3 archlinux.org &>/dev/null; then
    echo "ERROR: No active internet connection or CachyOS mirror unreachable." >&2
    exit 1
fi

echo "============================================================"
echo "  CachyOS Bare-Metal Installer V6 (Limine + Btrfs + Snapper)"
echo "============================================================"
echo ""

# ==============================================================================
#  2. Interactive Disk Selection & Strict Validation
# ==============================================================================
lsblk -d -p -n -o NAME,SIZE,MODEL,TRAN | grep -vE "loop|sr0|zram"
echo ""

DEFAULT_DISK=$(lsblk -d -p -n -o NAME | grep -E "^/dev/nvme[0-9]+n1$" | head -n 1 || true)
if [[ -n "$DEFAULT_DISK" ]]; then
    read -rp "Enter target disk [$DEFAULT_DISK]: " DISK
    DISK=${DISK:-$DEFAULT_DISK}
else
    read -rp "Enter target disk (e.g., /dev/nvme0n1 or /dev/sda): " DISK
fi

if [[ ! -b "$DISK" ]]; then
    echo "ERROR: '$DISK' is not a valid block device." >&2
    exit 1
fi

DISK_REAL=$(readlink -f "$DISK")
DISK_TYPE=$(lsblk -d -n -o TYPE "$DISK_REAL" 2>/dev/null || true)
if [[ "$DISK_TYPE" != "disk" ]]; then
    echo "ERROR: '$DISK_REAL' has type '$DISK_TYPE' (expected 'disk'). Do not pass a partition." >&2
    exit 1
fi

# Resolve underlying parent disk of Live ISO boot medium to prevent self-wipe
LIVE_SOURCE=$(findmnt -n -o SOURCE /run/archiso/bootmnt 2>/dev/null || true)
if [[ -n "$LIVE_SOURCE" ]]; then
    LIVE_PARENT=$(lsblk -no PKNAME "$LIVE_SOURCE" 2>/dev/null | head -n 1 || true)
    if [[ "$LIVE_SOURCE" == "${DISK_REAL}"* || ( -n "$LIVE_PARENT" && "/dev/${LIVE_PARENT}" == "$DISK_REAL" ) ]]; then
        echo "ERROR: '$DISK_REAL' contains the active CachyOS Live ISO (/run/archiso/bootmnt)!" >&2
        exit 1
    fi
fi

# Prevent wiping a disk with active mounts
if lsblk -n -o MOUNTPOINTS "$DISK_REAL" | grep -qE '\S'; then
    echo "ERROR: One or more partitions on '$DISK_REAL' are currently mounted:" >&2
    lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINTS "$DISK_REAL" >&2
    exit 1
fi

# Prevent wiping a disk with active swap partitions
while read -r swapdev; do
    [[ -b "$swapdev" ]] || continue
    swap_parent=$(lsblk -n -o PKNAME "$swapdev" 2>/dev/null | head -n 1 || true)
    if [[ -n "$swap_parent" && "/dev/${swap_parent}" == "$DISK_REAL" ]]; then
        echo "ERROR: '$DISK_REAL' contains an active swap device: $swapdev" >&2
        exit 1
    fi
done < <(swapon --show=NAME --noheadings)

# Require at least 32 GiB for 4 GiB EFI + 8 GiB swapfile + OS + snapshots
DISK_BYTES=$(lsblk -d -b -n -o SIZE "$DISK_REAL")
MIN_BYTES=$((32 * 1024 * 1024 * 1024))
if (( DISK_BYTES < MIN_BYTES )); then
    echo "ERROR: '$DISK_REAL' is smaller than 32 GiB. Insufficient space for EFI + swap + snapshots." >&2
    exit 1
fi

echo ""
lsblk -o NAME,SIZE,TYPE,MODEL "$DISK_REAL"
echo ""
read -rp "WARNING: ALL DATA ON $DISK_REAL WILL BE WIPED! Type YES to continue: " CONFIRM
if [[ "$CONFIRM" != "YES" ]]; then
    echo "Aborted."
    exit 1
fi

# ==============================================================================
#  3. Input Validation & Credential Prompts (Before Partitioning)
# ==============================================================================
TIMEZONE_INPUT="Asia/Kolkata"
LOCALE_INPUT="en_US.UTF-8"

echo ""
read -rp "Enter hostname [cachyos]: " HOSTNAME_INPUT
HOSTNAME_INPUT=${HOSTNAME_INPUT:-cachyos}
if [[ ! "$HOSTNAME_INPUT" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
    echo "ERROR: Invalid hostname '$HOSTNAME_INPUT' (use alphanumeric characters and hyphens only)." >&2
    exit 1
fi

read -rp "Enter username: " USERNAME
if [[ ! "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ || "$USERNAME" == "root" ]]; then
    echo "ERROR: Invalid Linux username '$USERNAME' (lowercase letters, digits, '_', '-' only)." >&2
    exit 1
fi

while true; do
    read -r -s -p "Enter ROOT password: " ROOT_PASS; echo
    read -r -s -p "Confirm ROOT password: " ROOT_PASS_CONFIRM; echo
    [[ "$ROOT_PASS" == "$ROOT_PASS_CONFIRM" && -n "$ROOT_PASS" ]] && break
    echo "Passwords did not match or were empty. Try again."
done

while true; do
    read -r -s -p "Enter password for $USERNAME: " USER_PASS; echo
    read -r -s -p "Confirm password for $USERNAME: " USER_PASS_CONFIRM; echo
    [[ "$USER_PASS" == "$USER_PASS_CONFIRM" && -n "$USER_PASS" ]] && break
    echo "Passwords did not match or were empty. Try again."
done

# Store credentials strictly in RAM (/run tmpfs) instead of CoW Btrfs
CRED_TMP=$(mktemp /run/cachyos-creds.XXXXXX)
chmod 0600 "$CRED_TMP"
printf 'root:%s\n%s:%s\n' "$ROOT_PASS" "$USERNAME" "$USER_PASS" > "$CRED_TMP"
unset ROOT_PASS ROOT_PASS_CONFIRM USER_PASS USER_PASS_CONFIRM

# ==============================================================================
#  4. GPT Partitioning (4 GiB EFI + Remaining Btrfs Root)
# ==============================================================================
echo ""
echo ":: Wiping and partitioning $DISK_REAL..."
sgdisk --zap-all "$DISK_REAL"
sgdisk -n 1:0:+4G -t 1:ef00 -c 1:"EFI" "$DISK_REAL"
sgdisk -n 2:0:0   -t 2:8300 -c 2:"CachyOS" "$DISK_REAL"
partprobe "$DISK_REAL"
udevadm settle

if [[ "$DISK_REAL" =~ (nvme|mmcblk) ]]; then
    EFI_PART="${DISK_REAL}p1"
    ROOT_PART="${DISK_REAL}p2"
else
    EFI_PART="${DISK_REAL}1"
    ROOT_PART="${DISK_REAL}2"
fi

echo ":: Formatting partitions ($EFI_PART -> FAT32, $ROOT_PART -> Btrfs)..."
mkfs.fat -F32 -n EFI "$EFI_PART"
mkfs.btrfs -f -L CachyOS "$ROOT_PART"

# ==============================================================================
#  5. Btrfs Subvolumes & Rotational-Aware Mount Options + 8 GiB Swapfile
# ==============================================================================
echo ":: Creating Btrfs subvolumes..."
INSTALL_MOUNTED=1
mount "$ROOT_PART" /mnt
for subvol in @ @home @root @srv @cache @log @tmp @snapshots @swap; do
    btrfs subvolume create "/mnt/$subvol"
done
umount /mnt

IS_ROTA=$(lsblk -d -n -o ROTA "$DISK_REAL" | tr -d '[:space:]')
if [[ "$IS_ROTA" == "0" ]]; then
    BTRFS_OPTS="rw,noatime,compress=zstd:3,ssd,discard=async"
    SWAP_OPTS="rw,noatime,nodatacow,compress=no,ssd,discard=async"
else
    BTRFS_OPTS="rw,noatime,compress=zstd:3"
    SWAP_OPTS="rw,noatime,nodatacow,compress=no"
fi

mount -o "${BTRFS_OPTS},subvol=@" "$ROOT_PART" /mnt
mkdir -p /mnt/{home,root,srv,var/cache,var/log,var/tmp,.snapshots,swap,boot}

mount -o "${BTRFS_OPTS},subvol=@home"      "$ROOT_PART" /mnt/home
mount -o "${BTRFS_OPTS},subvol=@root"      "$ROOT_PART" /mnt/root
mount -o "${BTRFS_OPTS},subvol=@srv"       "$ROOT_PART" /mnt/srv
mount -o "${BTRFS_OPTS},subvol=@cache"     "$ROOT_PART" /mnt/var/cache
mount -o "${BTRFS_OPTS},subvol=@log"       "$ROOT_PART" /mnt/var/log
mount -o "${BTRFS_OPTS},subvol=@tmp"       "$ROOT_PART" /mnt/var/tmp
mount -o "${BTRFS_OPTS},subvol=@snapshots" "$ROOT_PART" /mnt/.snapshots
mount -o "${SWAP_OPTS},subvol=@swap"       "$ROOT_PART" /mnt/swap
mount "$EFI_PART" /mnt/boot

echo ":: Creating 8 GiB Btrfs swapfile in /mnt/swap/swapfile..."
btrfs filesystem mkswapfile --size 8g --uuid clear /mnt/swap/swapfile
swapon /mnt/swap/swapfile

# ==============================================================================
#  6. Base Package Installation via pacstrap
# ==============================================================================
echo ":: Refreshing live ISO package databases..."
pacman -Sy --noconfirm

CPU_UCODE=""
if grep -qi "GenuineIntel" /proc/cpuinfo; then
    CPU_UCODE="intel-ucode"
elif grep -qi "AuthenticAMD" /proc/cpuinfo; then
    CPU_UCODE="amd-ucode"
fi

BASE_PKGS=(
    base
    linux-cachyos
    linux-firmware
    ${CPU_UCODE:+$CPU_UCODE}
    cachyos-keyring
    cachyos-mirrorlist
    cachyos-settings
    cachyos-wallpapers
    btrfs-progs
    snapper
    snap-pac
    inotify-tools
    limine
    limine-mkinitcpio-hook
    limine-snapper-sync
    efibootmgr
    networkmanager
    sudo
    neovim
    git
    base-devel
    zsh
)

echo ":: Installing base CachyOS system with pacstrap..."
pacstrap -K /mnt "${BASE_PKGS[@]}"

# ==============================================================================
#  7. Generate fstab, Copy Pacman Config & Splash Asset
# ==============================================================================
echo ":: Generating /etc/fstab and staging configuration assets..."
genfstab -U /mnt >> /mnt/etc/fstab
cp /etc/pacman.conf /mnt/etc/pacman.conf

if [[ -f /run/archiso/bootmnt/boot/limine-splash.png ]]; then
    cp /run/archiso/bootmnt/boot/limine-splash.png /mnt/boot/limine-splash.png
else
    WALLPAPER_SRC=$(find /mnt/usr/share/wallpapers/cachyos -type f \( -iname "cachyos-dark.png" -o -iname "cachyos.png" -o -iname "*.png" \) 2>/dev/null | head -n 1)
    if [[ -n "$WALLPAPER_SRC" ]]; then
        cp "$WALLPAPER_SRC" /mnt/boot/limine-splash.png
    fi
fi

# ==============================================================================
#  8. System, Snapper & Limine Configuration Inside arch-chroot
# ==============================================================================
echo ":: Configuring system inside chroot..."
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")

# Pass script via stdin (heredoc) and credentials separately via FD 3
arch-chroot /mnt /usr/bin/env \
    DISK="$DISK_REAL" \
    ROOT_UUID="$ROOT_UUID" \
    TIMEZONE_INPUT="$TIMEZONE_INPUT" \
    LOCALE_INPUT="$LOCALE_INPUT" \
    HOSTNAME_INPUT="$HOSTNAME_INPUT" \
    USERNAME="$USERNAME" \
    /bin/bash -euo pipefail 3< "$CRED_TMP" <<'EOF'

# Enforce standard permissions on newly created subvolume mount roots
chmod 700 /root
chmod 1777 /var/tmp

# Timezone & Hardware Clock (Asia/Kolkata)
ln -sf "/usr/share/zoneinfo/${TIMEZONE_INPUT}" /etc/localtime
hwclock --systohc

# Locale (en_US.UTF-8)
sed -i "s/^#\(${LOCALE_INPUT}\)/\1/" /etc/locale.gen
locale-gen
echo "LANG=${LOCALE_INPUT}" > /etc/locale.conf

# Hostname & Hosts
echo "${HOSTNAME_INPUT}" > /etc/hostname
cat <<HOSTS > /etc/hosts
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${HOSTNAME_INPUT}.localdomain ${HOSTNAME_INPUT}
HOSTS

# User Creation & Password Application from FD 3 (tmpfs)
useradd -m -G wheel,audio,video,storage,input -s /usr/bin/zsh "${USERNAME}"
chpasswd <&3
exec 3<&-
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# Enable NetworkManager & Btrfs Periodic Trim
systemctl enable NetworkManager
systemctl enable fstrim.timer

# Install cachyos-snapper-support FIRST inside chroot (matches Calamares order)
if pacman -Si cachyos-snapper-support &>/dev/null; then
    pacman -S --needed --noconfirm cachyos-snapper-support
fi

# Fallback: Create root Snapper config against @snapshots only if package didn't
if ! snapper --no-dbus list-configs | grep -qE '^root\s'; then
    umount /.snapshots
    rmdir /.snapshots
    snapper --no-dbus -c root create-config /
    btrfs subvolume delete /.snapshots
    mkdir -p /.snapshots
    mount /.snapshots
fi

snapper --no-dbus -c root set-config \
    ALLOW_USERS="${USERNAME}" \
    SYNC_ACL=yes \
    TIMELINE_CREATE=yes \
    TIMELINE_CLEANUP=yes \
    NUMBER_CLEANUP=yes \
    NUMBER_LIMIT=10 \
    NUMBER_LIMIT_IMPORTANT=5 \
    TIMELINE_LIMIT_HOURLY=5 \
    TIMELINE_LIMIT_DAILY=5 \
    TIMELINE_LIMIT_WEEKLY=2 \
    TIMELINE_LIMIT_MONTHLY=1 \
    TIMELINE_LIMIT_YEARLY=0

chmod 750 /.snapshots
chown :wheel /.snapshots
systemctl enable snapper-timeline.timer snapper-cleanup.timer

# Verify & Configure Exact Installed Btrfs Overlay Hook in mkinitcpio.conf.d
mkdir -p /etc/mkinitcpio.conf.d
if grep -qE '^[[:space:]]*HOOKS=.*\bsystemd\b' /etc/mkinitcpio.conf && [[ -f /usr/lib/initcpio/install/sd-btrfs-overlayfs ]]; then
    OVERLAY_HOOK="sd-btrfs-overlayfs"
elif [[ -f /usr/lib/initcpio/install/btrfs-overlayfs ]]; then
    OVERLAY_HOOK="btrfs-overlayfs"
else
    echo "ERROR: Neither sd-btrfs-overlayfs nor btrfs-overlayfs found in /usr/lib/initcpio/install/" >&2
    exit 1
fi

if ! grep -RqsE "^[[:space:]]*HOOKS(\+)?=.*\b${OVERLAY_HOOK}\b" /etc/mkinitcpio.conf /etc/mkinitcpio.conf.d/ 2>/dev/null; then
    cat <<MKINIT > /etc/mkinitcpio.conf.d/10-limine-snapper-sync.conf
# Managed by CachyOS installer for booting read-only Btrfs snapshots
HOOKS+=("${OVERLAY_HOOK}")
MKINIT
fi

# Register Primary & UEFI Fallback Limine Bootloaders (clean stale duplicates first)
for bootnum in $(efibootmgr | awk '
    /CachyOS \(Limine\)/ {
        sub(/^Boot/, "", $1)
        sub(/\*$/, "", $1)
        print $1
    }
'); do
    efibootmgr -b "$bootnum" -B || true
done

mkdir -p /boot/EFI/limine /boot/EFI/BOOT
cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI
cp /usr/share/limine/BOOTX64.EFI /boot/EFI/BOOT/BOOTX64.EFI
efibootmgr --create --disk "${DISK}" --part 1 --label "CachyOS (Limine)" --loader '\EFI\limine\BOOTX64.EFI' --unicode

# Configure /etc/default/limine for limine-mkinitcpio-hook
mkdir -p /etc/default
cat <<LIMINE_DEF > /etc/default/limine
TARGET_OS_NAME="CachyOS"
ESP_PATH="/boot"
KERNEL_CMDLINE[default]="root=UUID=${ROOT_UUID} rootflags=subvol=/@ rw quiet splash"
BOOT_ORDER="*, *fallback, Snapshots"
LIMINE_DEF

# Configure & Verify /etc/limine-snapper-sync.conf
set_kv() {
    local file="$1" key="$2" val="$3"
    if grep -qE "^#?${key}=" "$file"; then
        sed -i "s|^#*${key}=.*|${key}=${val}|" "$file"
    else
        printf '%s=%s\n' "$key" "$val" >> "$file"
    fi
}

if [[ -f /etc/limine-snapper-sync.conf ]]; then
    set_kv /etc/limine-snapper-sync.conf ESP_PATH '"/boot"'
    set_kv /etc/limine-snapper-sync.conf ROOT_SUBVOLUME_PATH '"/@"'
    set_kv /etc/limine-snapper-sync.conf ROOT_SNAPSHOTS_PATH '"/@snapshots"'
    set_kv /etc/limine-snapper-sync.conf MAX_SNAPSHOT_ENTRIES '8'
fi

if systemctl list-unit-files | grep -q 'limine-snapper-sync.service'; then
    systemctl enable limine-snapper-sync.service
fi

# Regenerate Initramfs & Limine Boot Entries First
if command -v limine-mkinitcpio &>/dev/null; then
    limine-mkinitcpio
else
    mkinitcpio -P
fi

# Create Initial Baseline Snapshot & Sync to Limine Menu
snapper --no-dbus -c root create --description "Fresh CachyOS Install"
if command -v limine-snapper-sync &>/dev/null; then
    limine-snapper-sync
fi

# Create Reusable Limine Theme Helper (atomic rename on /boot) + Pacman Hook
mkdir -p /usr/local/bin /etc/pacman.d/hooks
cat <<'THEME_SCRIPT' > /usr/local/bin/apply-cachyos-limine-theme
#!/usr/bin/env bash
set -euo pipefail
CONF="/boot/limine.conf"
[[ -f "$CONF" ]] || exit 0
grep -q '^term_palette: 1e1e2e;' "$CONF" && exit 0

TMP_CONF=$(mktemp /boot/.limine.conf.XXXXXX)
trap 'rm -f "$TMP_CONF"' EXIT
cat <<'HEADER' > "$TMP_CONF"
term_palette: 1e1e2e;f38ba8;a6e3a1;f9e2af;89b4fa;f5c2e7;94e2d5;cdd6f4
term_palette_bright: 585b70;f38ba8;a6e3a1;f9e2af;89b4fa;f5c2e7;94e2d5;cdd6f4
term_background: ffffffff
term_foreground: cdd6f4
term_background_bright: ffffffff
term_foreground_bright: cdd6f4
interface_branding:
wallpaper: boot():/limine-splash.png
wallpaper_style: stretched
HEADER
cat "$CONF" >> "$TMP_CONF"
mv -f "$TMP_CONF" "$CONF"
THEME_SCRIPT
chmod 0755 /usr/local/bin/apply-cachyos-limine-theme

cat <<'PAC_HOOK' > /etc/pacman.d/hooks/99-limine-theme.hook
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = linux-cachyos*
Target = limine*

[Action]
Description = Preserving CachyOS Catppuccin theme header in /boot/limine.conf...
When = PostTransaction
Exec = /usr/local/bin/apply-cachyos-limine-theme
PAC_HOOK

# Apply CachyOS Limine Theme Header Now (after limine-mkinitcpio & limine-snapper-sync)
/usr/local/bin/apply-cachyos-limine-theme

# ==============================================================================
#  9. Automated Pre-Reboot Verification (Executed Inside chroot)
# ==============================================================================
echo ""
echo ":: Running pre-reboot verification checks..."
grep -qE 'subvol=/?@swap' /etc/fstab || { echo "ERROR: @swap missing from /etc/fstab" >&2; exit 1; }
grep -q '/swap/swapfile' /etc/fstab || { echo "ERROR: /swap/swapfile missing from /etc/fstab" >&2; exit 1; }
[[ -f /boot/EFI/limine/BOOTX64.EFI && -f /boot/EFI/BOOT/BOOTX64.EFI ]] || { echo "ERROR: Limine EFI binaries missing" >&2; exit 1; }
grep -q '^term_palette: 1e1e2e;' /boot/limine.conf || { echo "ERROR: CachyOS theme header missing in /boot/limine.conf" >&2; exit 1; }
grep -q "UUID=${ROOT_UUID}" /boot/limine.conf || { echo "ERROR: Root UUID missing in /boot/limine.conf" >&2; exit 1; }
grep -q "Snapshots" /boot/limine.conf || { echo "ERROR: Snapshots menu missing in /boot/limine.conf" >&2; exit 1; }
grep -RqsE "^[[:space:]]*HOOKS(\+)?=.*\b${OVERLAY_HOOK}\b" /etc/mkinitcpio.conf /etc/mkinitcpio.conf.d/ || { echo "ERROR: ${OVERLAY_HOOK} not configured" >&2; exit 1; }

if [[ -f /etc/limine-snapper-sync.conf ]]; then
    grep -q '^ESP_PATH="/boot"' /etc/limine-snapper-sync.conf || { echo "ERROR: ESP_PATH mismatch in /etc/limine-snapper-sync.conf" >&2; exit 1; }
    grep -q '^ROOT_SUBVOLUME_PATH="/@"' /etc/limine-snapper-sync.conf || { echo "ERROR: ROOT_SUBVOLUME_PATH mismatch" >&2; exit 1; }
    grep -q '^ROOT_SNAPSHOTS_PATH="/@snapshots"' /etc/limine-snapper-sync.conf || { echo "ERROR: ROOT_SNAPSHOTS_PATH mismatch" >&2; exit 1; }
    grep -q '^MAX_SNAPSHOT_ENTRIES=8' /etc/limine-snapper-sync.conf || { echo "ERROR: MAX_SNAPSHOT_ENTRIES mismatch" >&2; exit 1; }
fi

while IFS= read -r boot_rel_path; do
    if [[ ! -f "/boot${boot_rel_path}" ]]; then
        echo "ERROR: /boot/limine.conf references missing file: /boot${boot_rel_path}" >&2
        exit 1
    fi
done < <(grep -oE 'boot\(\):/[^[:space:]]+' /boot/limine.conf | sed 's|^boot():||')

echo "   [OK] /etc/fstab has @swap and /swap/swapfile"
echo "   [OK] /root (700) and /var/tmp (1777) permissions set"
echo "   [OK] Primary & fallback Limine UEFI binaries verified"
echo "   [OK] CachyOS theme header + atomic pacman persistence hook verified"
echo "   [OK] All kernel, initramfs, microcode & splash paths in /boot/limine.conf exist"
echo "   [OK] Snapshots submenu, limine-snapper-sync.conf & ${OVERLAY_HOOK} hook verified"
EOF

# ==============================================================================
#  10. Clean Unmount & Exit
# ==============================================================================
echo ""
echo "============================================================"
echo "  Installation & Verification Complete! Unmounting /mnt..."
echo "============================================================"
swapoff /mnt/swap/swapfile
umount -R /mnt
INSTALL_MOUNTED=0
rm -f "$CRED_TMP"
CRED_TMP=""

echo "Reboot into your new CachyOS system and run your apps script!"
