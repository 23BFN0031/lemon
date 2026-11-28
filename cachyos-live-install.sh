#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "ERROR: Run this script as root inside the CachyOS Live ISO." >&2
  exit 1
fi

if [[ ! -d /sys/firmware/efi/efivars ]]; then
  echo "ERROR: System is not booted in UEFI mode. Limine UEFI setup requires UEFI." >&2
  exit 1
fi

echo "============================================================"
echo "  CachyOS Bare-Metal Installer (Limine + Btrfs + Snapper)"
echo "============================================================"
echo ""

# 1. Interactive Disk Selection
lsblk -d -p -n -o NAME,SIZE,MODEL,TRAN | grep -vE "loop|sr0|zram"
echo ""
read -rp "Enter target disk (e.g., /dev/nvme0n1 or /dev/sda): " DISK

if [[ ! -b "$DISK" ]]; then
  echo "ERROR: '$DISK' is not a valid block device." >&2
  exit 1
fi

echo ""
lsblk "$DISK"
echo ""
read -rp "WARNING: ALL DATA ON $DISK WILL BE WIPED! Type YES to continue: " CONFIRM
if [[ "$CONFIRM" != "YES" ]]; then
  echo "Aborted."
  exit 1
fi

# 2. Interactive System & User Configuration
echo ""
read -rp "Enter hostname [cachyos]: " HOSTNAME_INPUT
HOSTNAME_INPUT=${HOSTNAME_INPUT:-cachyos}

read -rp "Enter timezone [Asia/Kolkata]: " TIMEZONE_INPUT
TIMEZONE_INPUT=${TIMEZONE_INPUT:-Asia/Kolkata}
if [[ ! -f "/usr/share/zoneinfo/$TIMEZONE_INPUT" ]]; then
  echo "ERROR: Invalid timezone '/usr/share/zoneinfo/$TIMEZONE_INPUT'." >&2
  exit 1
fi

read -rp "Enter locale [en_US.UTF-8]: " LOCALE_INPUT
LOCALE_INPUT=${LOCALE_INPUT:-en_US.UTF-8}

read -rp "Enter username: " USERNAME
if [[ -z "$USERNAME" ]]; then
  echo "ERROR: Username cannot be empty." >&2
  exit 1
fi

while true; do
  read -rsp "Enter ROOT password: " ROOT_PASS
  echo
  read -rsp "Confirm ROOT password: " ROOT_PASS_CONFIRM
  echo
  [[ "$ROOT_PASS" == "$ROOT_PASS_CONFIRM" && -n "$ROOT_PASS" ]] && break
  echo "Passwords did not match or were empty. Try again."
done

while true; do
  read -rsp "Enter password for $USERNAME: " USER_PASS
  echo
  read -rsp "Confirm password for $USERNAME: " USER_PASS_CONFIRM
  echo
  [[ "$USER_PASS" == "$USER_PASS_CONFIRM" && -n "$USER_PASS" ]] && break
  echo "Passwords did not match or were empty. Try again."
done

# 3. Partitioning (4 GiB EFI + Remaining Btrfs Root)
echo ""
echo ":: Wiping and partitioning $DISK..."
umount -R /mnt 2>/dev/null || true
sgdisk --zap-all "$DISK"
sgdisk -n 1:0:+4G -t 1:ef00 -c 1:"EFI" "$DISK"
sgdisk -n 2:0:0 -t 2:8300 -c 2:"CachyOS" "$DISK"
partprobe "$DISK"
udevadm settle

# Handle NVMe/MMC partition naming (p1/p2) vs SATA/SCSI (1/2)
if [[ "$DISK" =~ (nvme|mmcblk) ]]; then
  EFI_PART="${DISK}p1"
  ROOT_PART="${DISK}p2"
else
  EFI_PART="${DISK}1"
  ROOT_PART="${DISK}2"
fi

echo ":: Formatting partitions ($EFI_PART -> FAT32, $ROOT_PART -> Btrfs)..."
mkfs.fat -F32 -n EFI "$EFI_PART"
mkfs.btrfs -f -L CachyOS "$ROOT_PART"

# 4. Create CachyOS Standard Btrfs Subvolumes (+ @swap)
echo ":: Creating Btrfs subvolumes..."
mount "$ROOT_PART" /mnt
for subvol in @ @home @root @srv @cache @log @tmp @snapshots @swap; do
  btrfs subvolume create "/mnt/$subvol"
done
umount /mnt

# 5. Mount Subvolumes with Zstd Compression, @swap without CoW, & EFI at /mnt/boot
BTRFS_OPTS="rw,noatime,compress=zstd:3,ssd,discard=async,space_cache=v2"
SWAP_OPTS="rw,noatime,nodatacow,compress=no,ssd,discard=async,space_cache=v2"

mount -o "${BTRFS_OPTS},subvol=@" "$ROOT_PART" /mnt
mkdir -p /mnt/{home,root,srv,var/cache,var/log,var/tmp,.snapshots,swap,boot}

mount -o "${BTRFS_OPTS},subvol=@home" "$ROOT_PART" /mnt/home
mount -o "${BTRFS_OPTS},subvol=@root" "$ROOT_PART" /mnt/root
mount -o "${BTRFS_OPTS},subvol=@srv" "$ROOT_PART" /mnt/srv
mount -o "${BTRFS_OPTS},subvol=@cache" "$ROOT_PART" /mnt/var/cache
mount -o "${BTRFS_OPTS},subvol=@log" "$ROOT_PART" /mnt/var/log
mount -o "${BTRFS_OPTS},subvol=@tmp" "$ROOT_PART" /mnt/var/tmp
mount -o "${BTRFS_OPTS},subvol=@snapshots" "$ROOT_PART" /mnt/.snapshots
mount -o "${SWAP_OPTS},subvol=@swap" "$ROOT_PART" /mnt/swap
mount "$EFI_PART" /mnt/boot

# Create 8 GiB Btrfs Swapfile inside @swap
echo ":: Creating 8 GiB Btrfs swapfile in /mnt/swap/swapfile..."
btrfs filesystem mkswapfile --size 8g --uuid clear /mnt/swap/swapfile
swapon /mnt/swap/swapfile

# 6. Refresh Live ISO Repo Databases & Install Base CachyOS System via pacstrap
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

# 7. Generate /etc/fstab (captures @swap mount + /swap/swapfile), Copy Pacman Config & Splash
echo ":: Generating /etc/fstab and copying CachyOS splash asset..."
genfstab -U /mnt >>/mnt/etc/fstab
cp /etc/pacman.conf /mnt/etc/pacman.conf

if [[ -f /run/archiso/bootmnt/boot/limine-splash.png ]]; then
  cp /run/archiso/bootmnt/boot/limine-splash.png /mnt/boot/limine-splash.png
else
  WALLPAPER_SRC=$(find /mnt/usr/share/wallpapers/cachyos -type f \( -iname "cachyos-dark.png" -o -iname "cachyos.png" -o -iname "*.png" \) 2>/dev/null | head -n 1)
  if [[ -n "$WALLPAPER_SRC" ]]; then
    cp "$WALLPAPER_SRC" /mnt/boot/limine-splash.png
  fi
fi

# 8. Configure System Inside arch-chroot
echo ":: Configuring system inside chroot..."
ROOT_UUID=$(blkid -s UUID -o value "$ROOT_PART")

arch-chroot /mnt /usr/bin/env \
  DISK="$DISK" \
  ROOT_UUID="$ROOT_UUID" \
  TIMEZONE_INPUT="$TIMEZONE_INPUT" \
  LOCALE_INPUT="$LOCALE_INPUT" \
  HOSTNAME_INPUT="$HOSTNAME_INPUT" \
  USERNAME="$USERNAME" \
  ROOT_PASS="$ROOT_PASS" \
  USER_PASS="$USER_PASS" \
  /bin/bash -euo pipefail <<'EOF'

# Timezone & Hardware Clock
ln -sf "/usr/share/zoneinfo/${TIMEZONE_INPUT}" /etc/localtime
hwclock --systohc

# Locale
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

# Root Password & User Creation (wheel + sudo + zsh)
printf 'root:%s\n' "$ROOT_PASS" | chpasswd
useradd -m -G wheel,audio,video,storage,input -s /usr/bin/zsh "${USERNAME}"
printf '%s:%s\n' "$USERNAME" "$USER_PASS" | chpasswd
sed -i 's/^# %wheel ALL=(ALL:ALL) ALL/%wheel ALL=(ALL:ALL) ALL/' /etc/sudoers

# Enable NetworkManager & Btrfs Trim
systemctl enable NetworkManager
systemctl enable fstrim.timer

# Configure Snapper for Root (/) against @snapshots
umount /.snapshots
rmdir /.snapshots
snapper -c root create-config /
btrfs subvolume delete /.snapshots
mkdir -p /.snapshots
mount /.snapshots

snapper -c root set-config \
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

# Add btrfs-overlayfs hook to mkinitcpio for booting read-only snapshots
if ! grep -q 'btrfs-overlayfs' /etc/mkinitcpio.conf; then
    sed -i 's/\(filesystems\)/\1 btrfs-overlayfs/' /etc/mkinitcpio.conf
fi

# Remove any stale "CachyOS (Limine)" NVRAM boot entries and register fresh entry
for bootnum in $(efibootmgr | awk '/CachyOS \(Limine\)/ {gsub(/[^0-9A-Fa-f]/,"",$1); print $1}'); do
    efibootmgr -b "$bootnum" -B || true
done

mkdir -p /boot/EFI/limine
cp /usr/share/limine/BOOTX64.EFI /boot/EFI/limine/BOOTX64.EFI
efibootmgr --create --disk "${DISK}" --part 1 --label "CachyOS (Limine)" --loader '\EFI\limine\BOOTX64.EFI' --unicode

# Write Exact Stock CachyOS Limine Theme Header into /boot/limine.conf
cat <<'LIMINE_HEAD' > /boot/limine.conf
term_palette: 1e1e2e;f38ba8;a6e3a1;f9e2af;89b4fa;f5c2e7;94e2d5;cdd6f4
term_palette_bright: 585b70;f38ba8;a6e3a1;f9e2af;89b4fa;f5c2e7;94e2d5;cdd6f4
term_background: ffffffff
term_foreground: cdd6f4
term_background_bright: ffffffff
term_foreground_bright: cdd6f4
interface_branding:
wallpaper: boot():/limine-splash.png
wallpaper_style: stretched
LIMINE_HEAD

# Configure /etc/default/limine (used by limine-mkinitcpio-hook)
mkdir -p /etc/default
cat <<LIMINE_DEF > /etc/default/limine
TARGET_OS_NAME="CachyOS"
ESP_PATH="/boot"
KERNEL_CMDLINE[default]="root=UUID=${ROOT_UUID} rootflags=subvol=/@ rw quiet splash"
BOOT_ORDER="*, *fallback, Snapshots"
LIMINE_DEF

# Configure limine-snapper-sync
if [[ -f /etc/limine-snapper-sync.conf ]]; then
    sed -i 's|^#*ESP_PATH=.*|ESP_PATH="/boot"|' /etc/limine-snapper-sync.conf
    sed -i 's|^#*ROOT_SUBVOLUME_PATH=.*|ROOT_SUBVOLUME_PATH="/@"|' /etc/limine-snapper-sync.conf
    sed -i 's|^#*ROOT_SNAPSHOTS_PATH=.*|ROOT_SNAPSHOTS_PATH="/@snapshots"|' /etc/limine-snapper-sync.conf
    sed -i 's|^#*MAX_SNAPSHOT_ENTRIES=.*|MAX_SNAPSHOT_ENTRIES=8|' /etc/limine-snapper-sync.conf
fi

if systemctl list-unit-files | grep -q 'limine-snapper-sync.service'; then
    systemctl enable limine-snapper-sync.service
fi

# Build initramfs & append CachyOS + Snapshots boot entries to /boot/limine.conf
mkinitcpio -P

# Create initial baseline snapshot and sync it to Limine menu
snapper -c root create --description "Fresh CachyOS Install"
if command -v limine-snapper-sync &>/dev/null; then
    limine-snapper-sync
fi
EOF

echo ""
echo "============================================================"
echo "  Installation Complete! Unmounting /mnt..."
echo "============================================================"
swapoff /mnt/swap/swapfile
umount -R /mnt
echo "Reboot into your new CachyOS system and run your apps script!"
