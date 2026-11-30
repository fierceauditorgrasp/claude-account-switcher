#!/bin/bash
# Profile slots: create from the running session, open, remove.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/common.sh" "$APP_DIR"

# The live profile is a Chromium profile like on Windows, but the folder differs
# per packaging: a sandboxed build keeps it inside its container. Everything is
# tried and the one that really holds `Local State` wins, so a sandboxed install
# is not mistaken for a missing one.
live_profile_candidates() {
  if [ -n "${CLAUDE_ACCOUNTS_PROFILE_ROOTS:-}" ]; then
    printf '%s\n' "$CLAUDE_ACCOUNTS_PROFILE_ROOTS" | tr ';' '\n'
  fi
  printf '%s\n' \
    "$HOME/Library/Containers/com.anthropic.claudefordesktop/Data/Library/Application Support/Claude" \
    "$HOME/Library/Application Support/Claude" \
    "$HOME/Library/Application Support/Claude-Data"
}

find_live_profile() {
  local candidate
  while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    [ -f "$candidate/Local State" ] && { printf '%s' "$candidate"; return 0; }
  done <<EOF
$(live_profile_candidates)
EOF
  return 1
}

touch_last_opened() {
  local id="$1" stamp="$2" out=""
  while IFS=$'\t' read -r sid label created last; do
    [ -n "$sid" ] || continue
    if [ "$sid" = "$id" ]; then
      out+="$sid"$'\t'"$label"$'\t'"$created"$'\t'"$stamp"$'\n'
    else
      out+="$sid"$'\t'"$label"$'\t'"$created"$'\t'"$last"$'\n'
    fi
  done < <(state_read)
  printf '%s' "$out" | state_write
}

# Copy the session Claude already produced into a fresh slot, so the first open
# of that slot is already signed in. The client has to be quit first: otherwise
# the cookie database is locked and half-flushed.
capture_current() {
  local label="$1" CLAUDE_SUPPORT
  if ! CLAUDE_SUPPORT=$(find_live_profile); then
    printf 'no Claude profile found in %s - start Claude once and sign in, then try again' "$(live_profile_candidates | tr '\n' ' ')"
    return 1
  fi
  if claude_running 2>/dev/null; then
    osascript -e 'tell application "Claude" to quit' >/dev/null 2>&1
    for _ in $(seq 1 20); do claude_running || break; sleep 0.25; done
    if claude_running 2>/dev/null; then
      printf 'Claude did not quit; close it and try again'
      return 1
    fi
  fi

  local id dir part
  id=$(new_id "$label")
  dir="$SLOT_DIR/$id"
  mkdir -p "$dir" && chmod 700 "$dir"
  for part in "Cookies" "Cookies-journal" "Preferences" "Local State" "Local Storage" "Session Storage" "Network"; do
    [ -e "$CLAUDE_SUPPORT/$part" ] && cp -R "$CLAUDE_SUPPORT/$part" "$dir/" 2>/dev/null
  done
  # A slot without these two is not a profile that can start signed in.
  for need in "Local State" "Cookies"; do
    if [ ! -e "$dir/$need" ]; then
      rm -rf "$dir"
      printf 'the live profile at %s has no %s, so it is not a usable profile' "$CLAUDE_SUPPORT" "$need"
      return 1
    fi
  done
  printf '%s\n' "$label" >"$dir/label"

  {
    state_read
    printf '%s\t%s\t%s\t\n' "$id" "$label" "$(date '+%Y-%m-%d %H:%M')"
  } | state_write
  log "captured $id ($label)"
  printf '%s' "$id"
}

open_slot() {
  local id="$1"
  slot_exists "$id" || { printf 'that profile is gone'; return 1; }
  [ -x "$CLAUDE_BIN" ] || { printf 'Claude is not at %s; set CLAUDE_APP to the .app' "$CLAUDE_BIN"; return 1; }
  "$CLAUDE_BIN" --user-data-dir="$SLOT_DIR/$id" >/dev/null 2>&1 &
  touch_last_opened "$id" "$(date '+%Y-%m-%d %H:%M')"
  log "opened $id"
}

remove_slot() {
  local id="$1"
  slot_exists "$id" || { printf 'that profile is gone'; return 1; }
  rm -rf "$SLOT_DIR/$id"
  state_read | grep -v "^$id"$'\t' | state_write
  log "removed $id"
}

# id<TAB>label<TAB>created, one line per existing account, for the picker.
list_slots() {
  state_read | while IFS=$'\t' read -r id label created last; do
    [ -n "$id" ] || continue
    slot_exists "$id" || continue
    printf '%s\t%s\t%s\n' "$id" "${label:-unnamed}" "${created:-?}"
  done
}
