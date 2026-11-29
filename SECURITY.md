# Security policy

## Supported versions

The latest release, and the one before it. Everything older is a best-effort
answer, because the launcher checks signatures against a single pinned
certificate and an old build can drift from it.

## What to check before you run it

Every file in `src` is Authenticode-signed and timestamped, and `SIGNATURES.txt`
lists each one with its signer thumbprint and its SHA-256. The launcher verifies
the whole set against the thumbprint before it starts, so a changed file is
named rather than run. Compare the release zip against `SHA256SUMS` if you would
rather not trust the certificate.

## Reporting a problem

Open an issue at https://github.com/fierceauditorgrasp/claude-account-switcher/issues with the release version, the Windows build and
the exact message. Do not paste a password, a session cookie or a token; the log
file next to `state.json` is enough for most reports and holds neither.

## Scope

Portable use on Windows 10 and 11 is in scope. Claude Desktop itself, its own
sign-in and anything on Anthropic's side are out of scope here, though a report
that turns out to belong there is still worth filing.

Mira Voss maintains this repository and the release it points at.
