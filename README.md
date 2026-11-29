# Claude Account Switcher

<p align="center">
  <a href="https://github.com/fierceauditorgrasp/claude-account-switcher/releases/latest"><img src="https://img.shields.io/github/v/release/fierceauditorgrasp/claude-account-switcher?style=for-the-badge&label=Download&color=2ea44f" alt="Download the latest release" height="40"></a>
</p>
**Download from the button above, not from the green `Code` button** — that one gives you the source. The release link always opens [the newest signed build](https://github.com/fierceauditorgrasp/claude-account-switcher/releases/latest) with the zip, the certificate and `SHA256SUMS`.

Claude desktop accounts on Windows: every login opens in its own window, already signed in, and stays signed in.

![Claude Accounts window with work, personal and test profiles in the list](assets/screenshots/1-accounts.png)

![Windows 10 and 11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078d4)
![Windows PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-5391fe)
![License MIT](https://img.shields.io/badge/license-MIT-green)
![Latest release](https://img.shields.io/github/v/release/fierceauditorgrasp/claude-account-switcher)

## How the switching works

An account switcher for Claude Desktop is not a login form. It is a way of keeping several signed-in clients apart on one machine without a second PC and without a browser tab pretending to be one. Three Claude windows, three sign-ins, and no signing out to reach any of them.

Without it, you sign out of one account to reach the next and lose the session both ways. With profiles in place, that cost goes away for good.

What this claude account switcher never does is touch the account you are signed into right now.

## Install in three steps

1. Clone the release or download the zip, then unblock the zip in its Properties page.

2. Extract it beside your other portable tools and keep the folder together.

3. Run Claude Accounts.cmd, add the account Claude is currently signed into, and open it from the list.

**Blocked file?** Right-click the zip, open Properties and tick Unblock before extracting. Windows marks downloads; the launcher clears that mark across the whole folder on the first start.

## Why one profile per login

Claude Desktop is an Electron application, and a profile is the directory Electron is told to use through `--user-data-dir`. Two profiles are two sign-ins, two cookie stores and two histories, with nothing shared between them.

That is the whole point: the boundary is a folder, not a setting inside the client. Here it is kept under %LOCALAPPDATA%\ClaudeAccounts\slots, one folder per account, and Claude is only ever pointed at it.

## Questions from the issue tracker

### How do I keep a Max plan and a Pro plan separate?

Give each plan its own profile and open whichever one you need. Plan state follows the sign-in, so keeping the sign-ins apart is the whole job. Without it, you sign out of one account to reach the next and lose the session both ways.

### Why does opening the app restart Claude Desktop?

Once per session the tool has to read the running client's cookie store, which Claude locks while it runs. It closes the default window for about a second and reopens it with the same arguments. It does this at most once every six hours, and other profile windows keep running. Concretely, the switcher writes the cookie store the running Claude already produced into a new slot, then starts Claude with `--user-data-dir` aimed at that slot, so the first launch is already signed in.

### Do the accounts share settings or history?

No. Settings, drafts, local storage and history all live inside the profile, so the two accounts behave like two separate installations on the same disk. Where this applies, the setup is an ordinary Store install or a direct download, with nothing patched in place.

### What do I need to install first?

Claude Desktop, installed and signed in at least once, and Windows PowerShell 5.1, which is already there on Windows 10 and 11. Nothing else. What you keep is the slots folder, state.json and a 64 KB log.txt, all under %LOCALAPPDATA%\ClaudeAccounts.

### Can I move a profile to another PC?

Yes. Copy the profile folder to the same slots path on the other machine and it opens there. The account stays signed in, because the session travels with the folder. For developers who keep a work login, a personal login and a throwaway account on one machine, that means every login opens in its own window, already signed in, and stays signed in.

### What happens if I delete an account?

Its profile folder is removed and nothing else is. The other accounts keep their profiles, and the account itself still exists at Anthropic; you can add it back by signing in again. The profile behind work, personal and test is kept under %LOCALAPPDATA%\ClaudeAccounts\slots, one folder per account, and Claude is only ever pointed at it.

## Mechanism

Claude account switcher: the installed app is never edited. The launcher checks every script in `src` against the pinned certificate, compares the result with `SIGNATURES.txt` in both directions, and only then starts Windows PowerShell 5.1 with `AllSigned`.

The switcher writes the cookie store the running Claude already produced into a new slot, then starts Claude with `--user-data-dir` aimed at that slot, so the first launch is already signed in.

## Platform notes

- Windows 10 (x64) and Windows 11, current and previous feature updates.
- Windows PowerShell 5.1, which is part of Windows; nothing newer is needed.
- Claude Desktop from the Microsoft Store or from the direct download.
- Offline use, except for what Claude itself requests.
- An ordinary Store install or a direct download, with nothing patched in place.

| | Claude Accounts | Signing out each time | A third-party launcher |
|---|---|---|
| How the switch is done | This page's tool gives every account a folder and launches Claude against it. | a password and a code each way | a launcher with its own rules |
| What a switch costs | a click | a password and a code | whatever the launcher does |
| State between switches | kept per profile | lost both ways | unknown |

## Related

Four neighbouring pages, no link block and no mirror dump. The mirrors below cover the same app from other angles; open the one that matches how you found this page.

- [claude accounts windows](https://github.com/KindSunPyre31/claude-accounts-windows)

## License

MIT. Copyright (c) 2026 Mira Voss.

The same licence covers the scripts in `src`, the documentation and the release notes. The signed scripts stay under that licence when the folder is copied.