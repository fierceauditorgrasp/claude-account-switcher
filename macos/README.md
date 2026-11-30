# Claude Accounts for macOS

Portable, no installer. Every Claude Desktop account gets its own profile folder
and its own window, and none of them share a session.

## Install

1. Download `claude-account-switcher-macos-v1.2.0.zip` from the latest release.
2. Move the unzipped folder somewhere you keep tools, for example `~/Applications/Claude Accounts`.
3. Double-click `Claude Accounts.command`.

The first start runs a hash check against `SIGNATURES.txt` and refuses to open if
a script changed. macOS will also warn that the file came from the internet;
right-click, Open, then Open again once. After that the quarantine flag is
cleared for the whole folder.

## Use

- **Add current account** stores the session Claude is signed into right now as
  a profile. Claude is quit for a second while its cookie store is copied.
- Choosing an account opens a separate Claude window pointed at that profile.
- **Remove** deletes that profile folder; the account itself stays at Anthropic.

Profiles live in `~/Library/Application Support/ClaudeAccounts/slots`. Copy one
to the same path on another Mac to take that signed-in session with you.

## Differences from the Windows build

| | Windows | macOS |
|---|---|---|
| Integrity | Authenticode, pinned thumbprint, `AllSigned` | SHA-256 manifest checked by the launcher |
| UI | WinForms window | native dialogs |
| Removal | `Uninstall.cmd` | `Uninstall.command` |

There is no separate macOS certificate: the check is a hash list, so it proves a
file has not changed after publishing, and the pin lives in the repository
history rather than in a signature.

## Requirements

macOS 12 or newer and Claude Desktop installed at `/Applications/Claude.app`.
Set `CLAUDE_APP` if yours is elsewhere.
