#!/usr/bin/env bash
# Lightweight hook script for Antigravity (agy), Claude Code, and Codex.
# Flashes TouchBarCockpit gentle amber for 3s when the agent finishes and waits for user input.
set -u

AGENT="${1:-Agent}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_BIN="$ROOT_DIR/build/TouchBarCockpit.app/Contents/MacOS/TouchBarCockpit"

# Drain stdin (required by agy/claude hook contracts) and skip flash if user manually canceled
PAYLOAD=""
if [[ ! -t 0 ]]; then
    PAYLOAD="$(cat 2>/dev/null || true)"
fi

if [[ "$PAYLOAD" != *"USER_CANCELED"* ]]; then
    if [[ -x "$APP_BIN" ]]; then
        "$APP_BIN" --flash "$AGENT" >/dev/null 2>&1 &
    fi
fi

# Only agy expects {"decision":"allow"}; Claude Code Stop hooks reject decision:"allow" (exit 0 + empty stdout allows cleanly)
case "$AGENT" in
    agy|agy*) printf '{"decision":"allow"}\n' ;;
esac
exit 0
