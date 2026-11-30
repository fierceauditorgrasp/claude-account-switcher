#!/bin/bash
# Claude Accounts for macOS - launcher.
#
# Double-click in Finder. Verifies every script against SIGNATURES.txt, then
# opens the account list. Nothing is installed and nothing is edited.
set -u

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="1.2.0"

bash "$APP_DIR/lib/verify.sh" "$APP_DIR" >/tmp/claude-accounts-verify.txt 2>&1
if [ $? -ne 0 ]; then
  DETAIL=$(tail -4 /tmp/claude-accounts-verify.txt | tr '\n' ' ')
  osascript -e "display dialog \"The scripts failed the hash check, so they were not started.\n\n$DETAIL\" buttons {\"OK\"} default button 1 with title \"Claude Accounts $VERSION\" with icon caution" >/dev/null 2>&1
  exit 3
fi

# A downloaded zip is quarantined; clear it once the scripts are proven, so the
# warning does not come back on every file in the folder.
xattr -dr com.apple.quarantine "$APP_DIR" >/dev/null 2>&1

exec bash "$APP_DIR/lib/manager.sh" "$APP_DIR" "$VERSION"
