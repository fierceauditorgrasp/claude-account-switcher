#!/bin/bash
# Regenerates SIGNATURES.txt for the macOS build.
#
# Windows pins Authenticode signatures; here the pinned thing is a hash list, so
# this file is the trust root of the macOS build and has to be rebuilt whenever a
# script changes.
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

if command -v shasum >/dev/null 2>&1; then
  hash_of() { shasum -a 256 "$1" | awk '{print $1}'; }
else
  hash_of() { sha256sum "$1" | awk '{print $1}'; }
fi

{
  echo '# SHA-256 of every script in this folder. Checked by lib/verify.sh before'
  echo '# the app starts; nothing may run that is not listed here.'
  for file in *.command lib/*.sh; do
    [ -e "$file" ] || continue
    printf '%s  %s\n' "$(hash_of "$file")" "$file"
  done
} >SIGNATURES.txt

echo "wrote SIGNATURES.txt"
