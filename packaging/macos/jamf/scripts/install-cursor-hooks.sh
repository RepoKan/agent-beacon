#!/bin/sh
set -eu

BEACON_BIN="${BEACON_BIN:-/opt/beacon/bin/beacon}"
HOOK_HARNESSES="${BEACON_HOOK_HARNESSES:-${4:-cursor}}"
HOOK_LEVEL="${BEACON_HOOK_LEVEL:-${5:-user}}"
HOOK_LOG_PATH="${BEACON_HOOK_LOG_PATH:-${6:-/var/log/beacon-agent/runtime.jsonl}}"
# `stat -f` is the macOS spelling. GNU stat writes a filesystem report to stdout and exits
# nonzero, so `|| echo ""` would capture that report as if it were the console user's name.
# Probe the format first and stop rather than guess.
require_macos_stat() {
  if ! stat -f %Lp /dev/null >/dev/null 2>&1; then
    echo "stat -f is unavailable; this script requires macOS." >&2
    exit 1
  fi
}

require_macos_stat
CONSOLE_USER="$(stat -f %Su /dev/console 2>/dev/null || true)"

if [ -z "$CONSOLE_USER" ] || [ "$CONSOLE_USER" = "root" ] || [ "$CONSOLE_USER" = "loginwindow" ]; then
  echo "No interactive console user found for Cursor hook installation." >&2
  exit 1
fi

HOME_DIR="$(dscl . -read "/Users/$CONSOLE_USER" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
if [ -z "$HOME_DIR" ] || [ ! -d "$HOME_DIR" ]; then
  echo "Unable to resolve home directory for $CONSOLE_USER." >&2
  exit 1
fi

exec sudo -u "$CONSOLE_USER" HOME="$HOME_DIR" "$BEACON_BIN" endpoint hooks install \
  --harness "$HOOK_HARNESSES" \
  --level "$HOOK_LEVEL" \
  --log-path "$HOOK_LOG_PATH"
