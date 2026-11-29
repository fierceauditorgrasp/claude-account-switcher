# Where things live

Everything is a plain file in two places: the folder you extracted, and one folder per account under `%LOCALAPPDATA%\ClaudeAccounts`.

## In the app folder

| Path | What it is |
|---|---|
| `Claude Accounts.cmd` | the launcher; it verifies the scripts, then starts the app |
| `src\verify.ps1` | the verification step on its own, usable by hand |
| `src\manager.ps1` | the window and the account list |
| `src\slots.ps1`, `src\profiles.ps1` | profile folders, opening and closing |
| `src\cookies.ps1` | reading the session the running client produced |
| `src\sync.ps1`, `src\persist.ps1` | optional sync and the login helper |
| `src\update.ps1` | the update check |
| `src\uninstall.ps1` | removal and cleanup |
| `SIGNATURES.txt` | every script with its signer thumbprint and its SHA-256 |
| `code-signing.cer` | the certificate the scripts are signed with |
| `state.json`, `log.txt` | created on first start, next to the app |

The repository carries exactly the scripts the zip ships, so you can read them here before downloading anything.

## In the profiles folder

`%LOCALAPPDATA%\ClaudeAccounts\slots\<id>\` is one Claude profile: cookies, local storage, history. The `<id>` is what the Profile column shows.

- Copying a profile to the same path on another PC moves that account with its session.
- Deleting a profile removes the account from the list and nothing else.
- `log.txt` never contains a password or a token.

## Verifying by hand

```powershell
Get-Content .\SIGNATURES.txt
Get-AuthenticodeSignature .\src\manager.ps1
```

Every file in `SIGNATURES.txt` must carry a valid signature from the thumbprint listed there, and the file list must match the folder exactly. The launcher does the same check before it starts and stops on a mismatch.

The certificate is self-signed, so the thumbprint is pinned instead of being introduced by an authority. Download the zip, its `SHA256SUMS` and the certificate from [the releases page](https://github.com/fierceauditorgrasp/claude-account-switcher/releases).

_2026._
