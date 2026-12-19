# TownCompute macOS signing

Builds TownCompute from a tag in `forkcommons/towncompute`, signs the package
with our Developer ID certificates, notarizes it with Apple, staples the
notarization ticket, and uploads the signed `.pkg` plus `SHA256SUMS.txt`.

This repo holds no product code. The build runs from the TownCompute checkout:
`source/deploy/macos/build-hosted.sh <version> <out_dir>` builds the unsigned
package, and `sign-macos.sh` signs, notarizes and staples it.

## Run

```sh
gh workflow run macos-sign.yml -R scottconverse-apps/towncompute-macos-signing -f tag=v0.1.0
```

The version is the tag without the leading `v` (`v0.1.0` → `0.1.0`). The
workflow checks out `forkcommons/towncompute` at `refs/tags/<tag>` and refuses a
tag that does not start with `v`.

The run uploads the artifact `TownCompute-<version>-arm64-signed` (kept 60
days) containing:

- `TownCompute-<version>-arm64.pkg`
- `SHA256SUMS.txt`

## What `sign-macos.sh` does

1. Fails if any signing secret is empty (values are never printed).
2. Imports both `.p12` certificates into a temporary keychain under
   `$RUNNER_TEMP`, then adds it to the user keychain search list.
3. Expands the unsigned package, checks the payload (`towncompute-service`,
   `lucidd`, `llama-server`, the dashboard, `BUILD-PROVENANCE.txt`) and the
   preinstall/postinstall scripts against the tagged source.
4. Signs every Mach-O file inside-out with the Developer ID Application
   identity, hardened runtime and a timestamp. Bundles deepest first, `.app`
   last. No `--deep`, no entitlements.
5. Gate: re-scans every Mach-O in the payload and fails, listing every problem,
   if any file does not verify or lacks the authority, team ID or timestamp.
6. Rebuilds the package with `pkgbuild` using the same identifier
   (`org.towncompute.hub`), version, install location and scripts, then signs it
   with the Developer ID Installer identity via `productsign`.
7. Submits to Apple's notary service, waits up to 120 minutes, prints the log
   on failure, and requires `Accepted`.
8. Staples and validates the ticket, checks `pkgutil --check-signature` and
   `spctl -a -vvv -t install` (must say `source=Notarized Developer ID`), and
   writes `SHA256SUMS.txt`.

The temporary keychain, its search-list entry, and the decoded `.p12`/`.p8`
files are removed on exit, success or failure.

## Secrets

Organization secrets of `scottconverse-apps`, visible to public repos:
`MACOS_CERT_APP_P12_BASE64`, `MACOS_CERT_INSTALLER_P12_BASE64`,
`MACOS_CERT_P12_PASSWORD`, `APPLE_TEAM_ID`, `APPLE_API_KEY_P8_BASE64`,
`APPLE_API_KEY_ID`, `APPLE_API_ISSUER_ID`. They are passed only through the
`env:` of the signing step. Never commit a certificate or key: `.gitignore`
excludes `*.p12`, `*.p8`, `*.pkg` and `*.keychain*`.

## Linux release signature

`linux-sign.yml` signs a Linux release `SHA256SUMS.txt` with the RSA-4096
release key, checks the signature against the committed public key
`release-2026.pem`, and uploads the result as the artifact `SHA256SUMS.txt.sig`
(kept 14 days). Run it by hand:

```sh
gh workflow run linux-sign.yml -R scottconverse-apps/towncompute-macos-signing -f sums_base64=<base64 -w0 of SHA256SUMS.txt>
```

The signing key is the organization secret `LINUX_RELEASE_KEY_PEM_BASE64`,
limited to this repo. The `.sig` artifact is attached to the release by hand.
