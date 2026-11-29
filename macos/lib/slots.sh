#!/bin/bash
# Profile slots: create from the running session, open, remove.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/common.sh" "$APP_DIR"

CLAUDE_SUPPORT="$HOME/Library/Application Support/Claude"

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
  local label="$1"
  if [ ! -d "$CLAUDE_SUPPORT" ]; then
    printf 'no Claude profile found - start Claude once and sign in, then try again'
    return 1
  fi
  if claude_running; then
    osascript -e 'tell application "Claude" to quit' >/dev/null 2>&1
    for _ in $(seq 1 20); do claude_running || break; sleep 0.25; done
    if claude_running; then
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
