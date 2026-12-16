#!/usr/bin/env bash
set -euo pipefail

HELPER_DST="/usr/local/libexec/touchbar-fanctl"
SUDOERS_DST="/etc/sudoers.d/touchbar-fanctl"

if [[ -x "$HELPER_DST" ]]; then
    sudo -n "$HELPER_DST" auto >/dev/null 2>&1 || true
fi

echo "Removing TouchBarCockpit fan helper and sudoers rule..."
sudo rm -f "$SUDOERS_DST" "$HELPER_DST"
echo "Removed cleanly. Fans are back on macOS Auto control."
