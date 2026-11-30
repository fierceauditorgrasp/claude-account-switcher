#!/bin/bash
# Claude Code and the VS Code extension on macOS.
#
# Both read the one Claude Code login, and on macOS that login lives in the
# Keychain (service "Claude Code-credentials"), with the matching identity in
# ~/.claude.json. So parity means keeping a copy of each account's Code login and
# swapping the live one - the two callers themselves are not patched.
set -u
. "$(dirname "${BASH_SOURCE[0]}")/common.sh" "$APP_DIR"

CODE_SERVICE="Claude Code-credentials"
CODE_HOME="$HOME/.claude"
CODE_CREDENTIAL="$CODE_HOME/.credentials.json"
GLOBAL_CONFIG="$HOME/.claude.json"

code_store_dir() { printf '%s' "$SLOT_DIR/$1/code"; }
code_saved() { [ -f "$(code_store_dir "$1")/credentials.txt" ]; }

# identity of a config file: "email<TAB>org", empty when unset
code_identity_of() {
  [ -f "$1" ] || return 0
  /usr/bin/python3 - "$1" <<'PY' 2>/dev/null
import json, sys
try:
    account = (json.load(open(sys.argv[1])) or {}).get("oauthAccount") or {}
except Exception:
    raise SystemExit(0)
email = account.get("emailAddress") or ""
if email:
    print(f"{email}\t{account.get('organizationUuid') or ''}")
PY
}

code_live_identity() { code_identity_of "$GLOBAL_CONFIG"; }

code_saved_identity() { code_identity_of "$(code_store_dir "$1")/account.json"; }

# Reads the live credential: Keychain first, file fallback.
code_read_live() {
  local value
  value=$(/usr/bin/security find-generic-password -s "$CODE_SERVICE" -w 2>/dev/null) || value=""
  if [ -n "$value" ]; then
    printf '%s' "$value"
    return 0
  fi
  [ -f "$CODE_CREDENTIAL" ] && cat "$CODE_CREDENTIAL"
}

# Copies the current Code login into the account's slot.
code_save() {
  local id="$1" value identity
  slot_exists "$id" || { printf 'that profile is gone'; return 1; }
  value=$(code_read_live)
  [ -n "$value" ] || { printf 'Claude Code is not logged in; run `claude` and sign in first'; return 1; }
  identity=$(code_live_identity)
  [ -n "$identity" ] || { printf 'the Code login cannot be named from ~/.claude.json'; return 1; }

  local dir
  dir=$(code_store_dir "$id")
  mkdir -p "$dir" && chmod 700 "$dir"
  printf '%s' "$value" >"$dir/credentials.txt"
  /usr/bin/python3 - "$GLOBAL_CONFIG" "$dir/account.json" <<'PY' 2>/dev/null
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    raise SystemExit(0)
json.dump({"oauthAccount": data.get("oauthAccount")}, open(sys.argv[2], "w"))
PY
  chmod 600 "$dir/credentials.txt" "$dir/account.json"
  log "code login saved for $id"
  printf '%s' "$identity" | cut -f1
}

# Writes a stored login into the live store. Prints "switched" or "already".
code_use() {
  local id="$1" force="${2:-}" stored current
  code_saved "$id" || { printf 'this account has no saved Code login'; return 1; }
  stored=$(code_saved_identity "$id")
  current=$(code_live_identity)
  if [ -z "$force" ] && [ -n "$stored" ] && [ "$stored" = "$current" ]; then
    printf 'already'
    return 0
  fi

  # Claude Code's own refresh locks, in its order. Holding them across the write
  # makes a refresh already in flight re-read the new credential and stand down.
  local primary="$CODE_HOME/.oauth_refresh.lock" legacy="$HOME/.claude.lock" waited=0
  while ! mkdir "$primary" 2>/dev/null; do
    [ "$waited" -ge 120 ] && { printf 'Claude Code is refreshing its token; try again'; return 1; }
    sleep 0.1
    waited=$((waited + 1))
  done
  while ! mkdir "$legacy" 2>/dev/null; do
    [ "$waited" -ge 200 ] && { rmdir "$primary" 2>/dev/null; printf 'the Code lock is held; try again'; return 1; }
    sleep 0.1
    waited=$((waited + 1))
  done

  local value
  value=$(cat "$(code_store_dir "$id")/credentials.txt")
  mkdir -p "$CODE_HOME"
  printf '%s' "$value" >"$CODE_CREDENTIAL"
  /usr/bin/security add-generic-password -s "$CODE_SERVICE" -a "$USER" -U -w "$value" >/dev/null 2>&1

  if [ -f "$(code_store_dir "$id")/account.json" ]; then
    /usr/bin/python3 - "$GLOBAL_CONFIG" "$(code_store_dir "$id")/account.json" <<'PY' 2>/dev/null
import json, os, sys
path = sys.argv[1]
data = {}
if os.path.exists(path):
    try:
        data = json.load(open(path)) or {}
    except Exception:
        data = {}
account = json.load(open(sys.argv[2])).get("oauthAccount")
if account:
    data["oauthAccount"] = account
json.dump(data, open(path, "w"), indent=2)
PY
  fi

  rmdir "$legacy" 2>/dev/null
  rmdir "$primary" 2>/dev/null
  log "code login switched to $id"
  printf 'switched'
}

code_status() {
  code_saved "$1" || { printf 'no Code login'; return 0; }
  if [ "$(code_saved_identity "$1")" = "$(code_live_identity)" ]; then
    printf 'active for Code'
  else
    printf 'Code login saved'
  fi
}
