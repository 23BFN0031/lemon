
#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Arch Linux / CachyOS Setup Script
# ============================================================

# ------------------------------------------------------------
# Temporary workspace and cleanup
# ------------------------------------------------------------

TMP_DIR="$(mktemp -d)"
SUDO_KEEPALIVE_PID=""

cleanup() {
    if [[ -n "$SUDO_KEEPALIVE_PID" ]]; then
        kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
        wait "$SUDO_KEEPALIVE_PID" 2>/dev/null || true
    fi

    rm -rf -- "$TMP_DIR"
}

on_error() {
    local exit_code=$?
    echo
    echo ":: ERROR: Script failed at line ${BASH_LINENO[0]} (exit code: $exit_code)." >&2
    exit "$exit_code"
}

trap cleanup EXIT
trap on_error ERR
trap 'exit 130' INT
trap 'exit 143' TERM

# ------------------------------------------------------------
# Sudo authentication
# ------------------------------------------------------------

echo ":: Authenticating sudo..."
sudo -v

(
    while sleep 50; do
        sudo -n -v || exit
    done
) &

SUDO_KEEPALIVE_PID=$!

# ------------------------------------------------------------
# Repository packages
# ------------------------------------------------------------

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

# ------------------------------------------------------------
# AUR packages
# ------------------------------------------------------------

AUR_PKGS=(
    luciole-git
    zen-twilight-bin
    bibata-cursor-theme-bin
    dux-greeter-bin
)

# ------------------------------------------------------------
# Install repository packages
# ------------------------------------------------------------

echo
echo ":: Updating system and installing repository packages..."

sudo pacman -Syu --needed --noconfirm "${REPO_PKGS[@]}"

# ------------------------------------------------------------
# Install AUR packages
# ------------------------------------------------------------

echo
echo ":: Installing AUR packages..."

paru -S --needed "${AUR_PKGS[@]}"

# ------------------------------------------------------------
# Install Maple Mono NF CN
# ------------------------------------------------------------

echo
echo ":: Installing Maple Mono NF CN..."

FONT_DIR="$HOME/.local/share/fonts/MapleMono-NF-CN"
MAPLE_ARCHIVE="$TMP_DIR/MapleMono-NF-CN.zip"

MAPLE_URL="https://github.com/subframe7536/maple-font/releases/latest/download/MapleMono-NF-CN-unhinted.zip"

mkdir -p "$FONT_DIR"

curl \
    --fail \
    --location \
    --silent \
    --show-error \
    --retry 3 \
    --retry-delay 2 \
    "$MAPLE_URL" \
    --output "$MAPLE_ARCHIVE"

unzip -oq "$MAPLE_ARCHIVE" -d "$FONT_DIR"

fc-cache -f "$FONT_DIR"

echo ":: Maple Mono NF CN installed."

# ------------------------------------------------------------
# Install Tela Icon Theme (Standard only)
# ------------------------------------------------------------

echo
echo ":: Installing Tela Icon Theme (Standard)..."

git clone \
    --depth=1 \
    https://github.com/vinceliuice/Tela-icon-theme.git \
    "$TMP_DIR/Tela-icon-theme"

(
    cd "$TMP_DIR/Tela-icon-theme"
    ./install.sh standard
)

echo ":: Standard Tela Icon Theme installed."

# ------------------------------------------------------------
# Force-remove Nautilus
# ------------------------------------------------------------

echo
echo ":: Force-removing Nautilus..."

if pacman -Qq nautilus &>/dev/null; then
    sudo pacman -Rdd --noconfirm nautilus
    echo ":: Nautilus removed."
else
    echo ":: Nautilus is not installed. Skipping."
fi

# ------------------------------------------------------------
# Clean orphaned packages
# ------------------------------------------------------------

echo
echo ":: Cleaning orphaned packages..."

paru -c --noconfirm

echo ":: Orphan cleanup completed."

# ------------------------------------------------------------
# Finished
# ------------------------------------------------------------

echo
echo "============================================================"
echo " Installation completed successfully!"
echo "============================================================"
echo
echo " Installed:"
echo "  - Repository packages"
echo "  - AUR packages"
echo "  - Maple Mono NF CN"
echo "  - Standard Tela Icon Theme"
echo
echo " Removed:"
echo "  - Nautilus (if installed)"
echo "  - Orphaned dependencies"
echo
