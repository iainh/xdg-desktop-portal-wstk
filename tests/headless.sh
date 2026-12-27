#!/bin/sh
set -eu
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
unset DISPLAY WAYLAND_DISPLAY WAYLAND_SOCKET WAYSTEP_SOCKET
unset XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_CACHE_HOME
export HOME="$tmp" XDG_RUNTIME_DIR="$tmp" XDG_CONFIG_DIRS=/nonexistent
export CHECK="$1" BACKEND="$2"
timeout 30 dbus-run-session -- waystep --headless 900x670 --system-fontconfig \
    --no-xwayland --no-dock --no-clip --no-autolaunch \
    -s 'python3 "$CHECK" "$BACKEND" && touch "$HOME/passed"; waystepctl quit'
test -f "$tmp/passed"
