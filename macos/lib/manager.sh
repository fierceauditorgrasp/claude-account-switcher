#!/bin/bash
# The window: a native list dialog, refreshed after every action.
#
# macOS has no cheap self-contained GUI runtime, so this is AppleScript dialogs
# around the shell verbs. Same loop as the Windows window, no toolkit, no build.
set -u
APP_DIR="$1"
VERSION="$2"
. "$APP_DIR/lib/common.sh" "$APP_DIR"
. "$APP_DIR/lib/slots.sh"
. "$APP_DIR/lib/code.sh"

TMP="$DATA_HOME/picker.txt"
TEXT="$DATA_HOME/picker-text.txt"

quit_dialog() {
  osascript -e 'display dialog "No accounts yet. Turn the account Claude is signed into right now into a profile." buttons {"Quit", "Add current account"} default button 2 with title "Claude Accounts '"$VERSION"'"' -e 'return button returned of result' 2>/dev/null
}

# Fill the two files the AppleScript reads: one line per account for display,
# and the id per line beside it. Keeping the list on disk avoids quoting the
# whole thing into the script.
build_picker() {
  list_slots >"$TMP"
  awk -F'\t' '{ printf "%s (added %s) - %s\n", $2, $3, (code_status $1) }' "$TMP" >"$TEXT"
  [ -s "$TEXT" ]
}

choose_account() {
  osascript <<'APPLESCRIPT' 2>/dev/null
set theText to (read POSIX file (system attribute "CA_TEXT") as «class utf8»)
set theItems to paragraphs of theText
set chosen to choose from list theItems with prompt "Which account?" with title "Claude Accounts " & (system attribute "CA_VER") OK button name "Open" cancel button name "Quit"
if chosen is false then return "QUIT"
return item 1 of chosen
APPLESCRIPT
}


add_account() {
  local label id message
  label=$(osascript -e 'text returned of (display dialog "Name for this account (the email is enough):" default answer "" with title "Add account")' 2>/dev/null) || return 0
  [ -n "$label" ] || return 0
  if id=$(capture_current "$label"); then
    alert "Saved \"$label\" as a profile. It opens already signed in."
  else
    message="$id"
    alert "$message"
  fi
}

main() {
  log "manager start v$VERSION"
  mkdir -p "$DATA_HOME"
  if [ ! -x "$CLAUDE_BIN" ]; then
    alert "Claude Desktop was not found at:\n$CLAUDE_BIN\n\nInstall Claude from claude.ai/download, or start the launcher with CLAUDE_APP set to the app path."
  fi

  while true; do
    if ! build_picker; then
      case "$(quit_dialog)" in
        "Add current account") add_account ;;
        *) return 0 ;;
      esac
      continue
    fi

    export CA_TEXT="$TEXT" CA_VER="$VERSION"
    choice=$(choose_account)
    [ "$choice" = "QUIT" ] && return 0
    [ -n "$choice" ] || continue

    line=$(grep -n -F "$choice" "$TEXT" | head -1 | cut -d: -f1)
    [ -n "$line" ] || continue
    id=$(awk -F'\t' -v n="$line" 'NR == n {print $1}' "$TMP")
    label=$(awk -F'\t' -v n="$line" 'NR == n {print $2}' "$TMP")
    [ -n "$id" ] || continue

    export CA_LABEL="$label"
    action=$(osascript -e 'button returned of (display dialog (system attribute "CA_LABEL") & return & "Opening starts a separate Claude window. The Code buttons change which account Claude Code and the VS Code extension use, not the desktop app." buttons {"Remove", "Cancel", "Claude Code", "Open"} default button "Open" with title "Claude Accounts " & (system attribute "CA_VER"))' 2>/dev/null) || continue
    case "$action" in
      "Open")
        if ! message=$(open_slot "$id"); then alert "$message"; fi
        ;;
      "Claude Code")
        pick=$(osascript -e 'button returned of (display dialog "Claude Code buttons for \"'"$label"'\"" buttons {"Cancel", "Save current login", "Use for Claude Code"} default button "Use for Claude Code")' 2>/dev/null)
        case "$pick" in
          "Save current login")
            if out=$(code_save "$id"); then alert "Saved the Code login of $out to this account."; else alert "$out"; fi
            ;;
          "Use for Claude Code")
            if out=$(code_use "$id"); then
              [ "$out" = "already" ] && alert "That account already holds the Code login." || alert "Claude Code now uses this account. Restart claude or reopen the VS Code tab."
            else alert "$out"; fi
            ;;
        esac
        ;;
      "Remove")
        answer=$(osascript -e 'button returned of (display dialog "Remove \"'"$label"'\" and its saved profile?" buttons {"Cancel", "Remove"} default button "Remove" with icon caution)' 2>/dev/null)
        if [ "$answer" = "Remove" ]; then remove_slot "$id"; fi
        ;;
      *) ;;
    esac
  done
}

main
