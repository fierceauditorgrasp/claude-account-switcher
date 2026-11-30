#!/bin/bash
# Version check against the release channel. Silent when offline or current.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/common.sh" "$APP_DIR"

REPO="fierceauditorgrasp/claude-accounts-releases"
CURRENT="$1"

latest=$(curl -fsS -m 8 -H 'Accept: application/vnd.github+json' \
  "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null |
  sed -n 's/.*"tag_name": *"v\{0,1\}\([0-9.]*\)".*/\1/p' | head -1)

[ -n "$latest" ] || exit 0
[ "$latest" = "$CURRENT" ] && exit 0

# Compare dotted versions without sort -V (BSD sort lacks it).
newer=$(printf '%s\n%s\n' "$CURRENT" "$latest" | awk -F. '{ if (NR==1) {c=$0} else {l=$0} } END { split(c,a,"."); split(l,b,"."); for (i=1;i<=3;i++) { if (b[i]+0 > a[i]+0) { print "yes"; exit } if (b[i]+0 < a[i]+0) { print "no"; exit } } print "no" }')
[ "$newer" = "yes" ] || exit 0

if osascript -e "button returned of (display dialog \"Version $latest is available (you have $CURRENT).\" buttons {\"Later\", \"Open release page\"} default button \"Open release page\")" >/dev/null 2>&1; then
  open "https://github.com/$REPO/releases/latest"
fi
log "update offered: $latest"
