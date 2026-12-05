#!/usr/bin/env bash
set -euo pipefail

# Gruvbox GTK theme installer for Fedora/GNOME.
# Covers GTK3 legacy apps, GTK4/libadwaita apps (e.g. Nautilus), and Flatpak.

REPO_URL="https://github.com/Fausto-Korpsvart/Gruvbox-GTK-Theme.git"
CLONE_DIR="$HOME/.cache/gruvbox-gtk-theme-src"
THEME_NAME="Gruvbox"

ICON_REPO_URL="https://github.com/SylEleuth/gruvbox-plus-icon-pack.git"
ICON_CLONE_DIR="$HOME/.cache/gruvbox-plus-icon-pack-src"
ICON_THEME_NAME="Gruvbox-Plus-Dark"   # or Gruvbox-Plus-Light

# 1. Dependencies
	sudo dnf install -y gtk-murrine-engine sassc 

# 2. Fetch theme source
if [ -d "$CLONE_DIR" ]; then
    git -C "$CLONE_DIR" pull
else
    git clone --depth 1 "$REPO_URL" "$CLONE_DIR"
fi

# 3. Install GTK3 + link GTK4/libadwaita (-l)
cd "$CLONE_DIR"
./themes/install.sh -l -n "$THEME_NAME"

# 4. Apply GTK3 theme (legacy apps) via gsettings
gsettings set org.gnome.desktop.interface gtk-theme "$THEME_NAME"

# 4a. Icon theme: fetch and link into ~/.local/share/icons
mkdir -p "$HOME/.local/share/icons"
if [ -d "$ICON_CLONE_DIR" ]; then
    git -C "$ICON_CLONE_DIR" pull
else
    git clone --depth 1 "$ICON_REPO_URL" "$ICON_CLONE_DIR"
fi
ln -sfn "$ICON_CLONE_DIR/Gruvbox-Plus-Dark" "$HOME/.local/share/icons/Gruvbox-Plus-Dark"
ln -sfn "$ICON_CLONE_DIR/Gruvbox-Plus-Light" "$HOME/.local/share/icons/Gruvbox-Plus-Light"
mkdir -p "$HOME/.icons"
ln -sfn "$ICON_CLONE_DIR/Gruvbox-Plus-Dark" "$HOME/.icons/Gruvbox-Plus-Dark"
ln -sfn "$ICON_CLONE_DIR/Gruvbox-Plus-Light" "$HOME/.icons/Gruvbox-Plus-Light"
gtk-update-icon-cache -f "$HOME/.local/share/icons/$ICON_THEME_NAME" 2>/dev/null || true
gsettings set org.gnome.desktop.interface icon-theme "$ICON_THEME_NAME"

# 5. Flatpak overrides
sudo flatpak override --filesystem="$HOME/.themes" || true
sudo flatpak override --filesystem="$HOME/.icons" || true
flatpak override --user --filesystem=xdg-config/gtk-4.0 || true

# 6. Verify GTK4 override files landed
GTK4_DIR="$HOME/.config/gtk-4.0"
for f in gtk.css gtk-dark.css assets; do
    if [ ! -e "$GTK4_DIR/$f" ]; then
        echo "WARNING: $GTK4_DIR/$f missing — GTK4/libadwaita apps (Files, Settings) will not be themed." >&2
    fi
done

# 7. Restart Nautilus so it picks up the new gtk-4.0 files
nautilus -q 2>/dev/null || true

echo "Done. Theme name: $THEME_NAME"
echo "If any GTK4 app still looks unthemed, close and reopen it."
