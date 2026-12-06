#!/bin/bash

flatpak_apps=(
    net.ankiweb.Anki
    org.gimp.GIMP
    org.telegram.desktop 
    org.torproject.torbrowser-launcher
    md.obsidian.Obsidian
    org.signal.Signal
    com.bitwarden.desktop
    com.brave.Browser
    com.transmissionbt.Transmission
    com.mattjakeman.ExtensionManager
    io.bassi.Amberol
    org.gnome.World.PikaBackup
    org.mozilla.thunderbird
    de.haeckerfelix.Shortwave
    net.pcsx2.PCSX2
    org.libretro.RetroArch
    org.DolphinEmu.dolphin-emu
    dev.vencord.Vesktop
)

# Add Flathub remote to user scope
if ! flatpak remote-list --user | grep -q "flathub"; then
    flatpak --user remote-add --if-not-exists flathub https://flathub.org/repo/flathub.flatpakrepo
fi

for app in "${flatpak_apps[@]}"; do
    flatpak install --user -y flathub "$app"
done
