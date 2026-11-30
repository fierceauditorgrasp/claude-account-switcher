#!/bin/bash
# Shared paths, state and logging for the macOS build.
set -u

APP_DIR="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
DATA_HOME="${CLAUDE_ACCOUNTS_HOME:-$HOME/Library/Application Support/ClaudeAccounts}"
SLOT_DIR="$DATA_HOME/slots"
STATE_FILE="$DATA_HOME/state.tsv"
LOG_FILE="$APP_DIR/log.txt"
CLAUDE_APP="${CLAUDE_APP:-/Applications/Claude.app}"
CLAUDE_BIN="$CLAUDE_APP/Contents/MacOS/Claude"

mkdir -p "$SLOT_DIR"

log() {
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >>"$LOG_FILE"
}

alert() {
  osascript -e "display dialog \"$1\" buttons {\"OK\"} default button 1 with title \"Claude Accounts\"" >/dev/null 2>&1
}

# One line per slot: id <tab> label <tab> created <tab> last opened. Written whole
# each time; the file is small and a torn write costs one refresh, not a profile.
state_read() {
  [ -f "$STATE_FILE" ] || return 0
  grep -v '^#' "$STATE_FILE" 2>/dev/null
}

state_write() {
  {
    printf '# id\tlabel\tcreated\tlast_opened\n'
    cat
  } >"$STATE_FILE.tmp" && mv "$STATE_FILE.tmp" "$STATE_FILE"
}

slot_ids() {
  state_read | awk -F'\t' 'NF {print $1}'
}

slot_label() {
  state_read | awk -F'\t' -v id="$1" '$1 == id {print $2; exit}'
}

slot_exists() {
  [ -n "$1" ] && [ -d "$SLOT_DIR/$1" ]
}

new_id() {
  base=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -c 'a-z0-9' '-' | cut -c1-16 | sed 's/^-*//; s/-*$//')
  [ -n "$base" ] || base='account'
  id="$base-$(date +%s | tail -c 5)"
  while slot_exists "$id"; do id="$id-1"; done
  printf '%s' "$id"
}

claude_running() {
  command -v pgrep >/dev/null 2>&1 || return 1
  pgrep -qf "$CLAUDE_BIN" 2>/dev/null
}

claude_version() {
  if [ -f "$CLAUDE_APP/Contents/Info.plist" ]; then
    /usr/bin/defaults read "$CLAUDE_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo unknown
  else
    echo missing
  fi
}
