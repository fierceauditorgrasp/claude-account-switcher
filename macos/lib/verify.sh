#!/bin/bash
# Hash check for the macOS build.
#
# macOS has no Authenticode, so integrity is pinned by SIGNATURES.txt: every
# listed file must exist and hash the same, and no unlisted script may sit in
# the folder. Exit 0 only when all of that holds.
set -u
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MANIFEST="$ROOT/SIGNATURES.txt"
FAIL=0

if command -v shasum >/dev/null 2>&1; then
  hash_of() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  hash_of() { sha256sum "$1" | awk '{print $1}'; }
fi

if [ ! -f "$MANIFEST" ]; then
  echo "SIGNATURES.txt is missing"
  exit 2
fi

LISTED=0
while IFS= read -r line; do
  case "$line" in ''|'#'*) continue ;; esac
  expected="${line%%  *}"
  rel="${line#*  }"
  case "$expected" in
    [0-9a-f]*) ;;
    *) continue ;;
  esac
  LISTED=$((LISTED + 1))
  if [ ! -f "$ROOT/$rel" ]; then
    echo "missing: $rel"
    FAIL=1
    continue
  fi
  if [ "$(hash_of "$ROOT/$rel")" != "$expected" ]; then
    echo "changed: $rel"
    FAIL=1
  fi
done <"$MANIFEST"

if [ "$LISTED" -lt 5 ]; then
  echo "SIGNATURES.txt lists only $LISTED files"
  exit 2
fi

for file in "$ROOT"/*.command "$ROOT"/lib/*.sh; do
  [ -e "$file" ] || continue
  rel=${file#"$ROOT"/}
  grep -q "  $rel\$" "$MANIFEST" || { echo "unlisted: $rel"; FAIL=1; }
done

if [ "$FAIL" -eq 0 ]; then
  echo "ok: $LISTED files match"
fi
exit "$FAIL"
