#!/usr/bin/env bash
set -euo pipefail

# Authenticate sudo once upfront and keep the timestamp alive until the script exits
sudo -v
while true; do
  sudo -n true
  sleep 60
  kill -0 "$$" 2>/dev/null || exit
done &
SUDO_KEEPALIVE_PID=$!

# Clean up both the sudo keep-alive background loop and temporary workspace on exit
TMP_DIR=$(mktemp -d)
cleanup() {
  kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

REPO_PKGS=(
  base-devel
  git
  curl
  unzip
  fontconfig
  gtk-update-icon-cache
  paru
  niri
  lsd
  bat
  zoxide
  fzf
  zsh
  neovim
  obs-studio
  telegram-desktop
  xdg-desktop-portal-gtk
  xdg-desktop-portal-gnome
  dux-shell
  matugen
  kitty
  loupe
  celluloid
  plymouth
  ncdu
)

AUR_PKGS=(
  luciole-git
  zen-twilight-bin
  bibata-cursor-theme-bin
  dux-greeter-bin
)

echo ":: Updating system and installing repository packages..."
sudo pacman -Syu --needed --noconfirm "${REPO_PKGS[@]}"

echo ":: Installing AUR packages..."
paru -S --needed --noconfirm "${AUR_PKGS[@]}"

# 1. Install Maple Mono NF CN from official GitHub release
echo ":: Installing Maple Mono NF CN..."
FONT_DIR="$HOME/.local/share/fonts/MapleMono-NF-CN"
mkdir -p "$FONT_DIR"
MAPLE_URL=$(curl -fsSL https://api.github.com/repos/subframe7536/maple-font/releases/latest |
  grep -oE 'https://[^"]+MapleMono-NF-CN-unhinted\.zip' | head -n 1)

if [[ -z "$MAPLE_URL" ]]; then
  echo "ERROR: Could not resolve latest MapleMono-NF-CN release URL." >&2
  exit 1
fi

curl -fL "$MAPLE_URL" -o "$TMP_DIR/MapleMono-NF-CN.zip"
unzip -oq "$TMP_DIR/MapleMono-NF-CN.zip" -d "$FONT_DIR"
fc-cache -fv "$FONT_DIR"

# 2. Install Tela Icon Theme from source
echo ":: Cloning and installing Tela Icon Theme from source..."
git clone --depth=1 https://github.com/vinceliuice/Tela-icon-theme.git "$TMP_DIR/Tela-icon-theme"
(
  cd "$TMP_DIR/Tela-icon-theme"
  ./install.sh
)

# 3. Remove Nautilus without breaking reverse dependencies (e.g., xdg-desktop-portal-gnome)
if pacman -Qi nautilus &>/dev/null; then
  echo ":: Removing nautilus..."
  sudo pacman -Rdd --noconfirm nautilus
else
  echo ":: nautilus is not installed, skipping removal."
fi

# 4. Clean up orphaned dependencies and unneeded packages
echo ":: Cleaning orphaned packages with paru -c..."
paru -c --noconfirm

echo ":: Setup and cleanup completed successfully!"
