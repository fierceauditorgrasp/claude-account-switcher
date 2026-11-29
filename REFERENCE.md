# Reference page

This repository is the canonical copy. Every other repository in the set is a
mirror of this one: same signed scripts, same certificate, same update channel,
different documentation angle.

- variant id: `r1`
- cluster: `c1`
- flavour: A1 (canonical)
- certificate: `code-signing.cer`, pinned by thumbprint in `SIGNATURES.txt`

## The release contract

1. `src\*.ps1` are Authenticode-signed and timestamped; `SIGNATURES.txt` lists
   each file with its signer thumbprint and its SHA-256.
2. The launcher verifies the whole set against the pinned thumbprint before it
   starts, and refuses to run `AllSigned` when a file is missing, changed or
   signed by another certificate.
3. `SHA256SUMS` carries the digest of the published zip.
4. The zip is a portable folder. There is no installer, no service and no
   registry write.

## Documentation rules

- the README stays between 700 and 1100 words;
- the H1 is the query this repository answers;
- the FAQ answers are the questions users actually type;
- comparisons name two alternatives and one factual difference each;
- trust claims are limited to signed, timestamped, portable, offline.

Mirrors exist for search coverage. Anything that changes how the app runs lands
here first.

_Last documentation pass: 2026._
