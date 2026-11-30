#!/bin/bash
# Removal: the profiles are the only state, so this is mostly a courtesy.
set -u
APP_DIR="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
. "$APP_DIR/lib/common.sh" "$APP_DIR"

ANSWER=$(osascript -e 'button returned of (display dialog "Remove Claude Accounts and every saved profile?\n\nThe app folder is left for you to delete." buttons {"Cancel", "Remove"} default button 2 with icon caution)' 2>/dev/null)
[ "$ANSWER" = "Remove" ] || exit 0

pkill -f "$CLAUDE_BIN" 2>/dev/null
rm -rf "$DATA_HOME"
rm -f "$LOG_FILE"
echo "removed $DATA_HOME"
