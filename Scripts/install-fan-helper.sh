#!/usr/bin/env bash
set -euo pipefail

# Installs the opt-in, locked-down AppleSMC fan control helper for TouchBarCockpit.
# Source code: Sources/TouchBarFanCtl/main.c (only allows status, auto, max, or rpm clamped to [F0Mn, F0Mx]).

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
HELPER_DST="/usr/local/libexec/touchbar-fanctl"
SUDOERS_DST="/etc/sudoers.d/touchbar-fanctl"
TARGET_USER="${SUDO_USER:-$(id -un)}"

BUNDLED_BIN="$ROOT_DIR/build/TouchBarCockpit.app/Contents/Helpers/touchbar-fanctl"
TMP_BIN=""

if [[ -x "$BUNDLED_BIN" ]]; then
    SRC_BIN="$BUNDLED_BIN"
else
    TMP_BIN="$(mktemp /tmp/touchbar-fanctl.XXXXXX)"
    clang -O2 -Wall -Wextra -framework IOKit -framework CoreFoundation \
        "$ROOT_DIR/Sources/TouchBarFanCtl/main.c" -o "$TMP_BIN"
    SRC_BIN="$TMP_BIN"
fi

cleanup() {
    [[ -n "$TMP_BIN" && -f "$TMP_BIN" ]] && rm -f "$TMP_BIN"
}
trap cleanup EXIT

echo "Installing locked-down fan helper to ${HELPER_DST} (requires admin password once)..."
sudo mkdir -p /usr/local/libexec
sudo install -o root -g wheel -m 0755 "$SRC_BIN" "$HELPER_DST"

TMP_SUDOERS="$(mktemp /tmp/touchbar-fanctl-sudoers.XXXXXX)"
printf '%s ALL=(root) NOPASSWD: %s\n' "$TARGET_USER" "$HELPER_DST" > "$TMP_SUDOERS"
chmod 0440 "$TMP_SUDOERS"

if ! sudo visudo -cf "$TMP_SUDOERS"; then
    rm -f "$TMP_SUDOERS"
    echo "Error: generated sudoers entry failed validation." >&2
    exit 1
fi

sudo install -o root -g wheel -m 0440 "$TMP_SUDOERS" "$SUDOERS_DST"
rm -f "$TMP_SUDOERS"

echo "Verified fan helper:"
sudo -n "$HELPER_DST" status
echo "Done! Fan Control can now be toggled from the TouchBarCockpit menu bar."
