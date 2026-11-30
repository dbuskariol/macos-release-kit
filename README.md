# macos-release-kit

Shared, fail-closed CI and release pipeline for `dbuskariol` native macOS 26 apps (full apps and menu-bar apps).

Instead of copy-pasting signing, notarization, DMG packaging, and Sparkle 2 appcast scripts into every repository, each app calls the reusable GitHub Actions workflows in this repo.

## What It Provides

- **`.github/workflows/ci-macos.yml`** — Runs XcodeGen (if `project.yml` exists), executes the Debug test suite, checks `git diff --check`, and verifies an unsigned universal (`arm64` + `x86_64`) Release build.
- **`.github/workflows/release-macos.yml`** — Imports your Developer ID certificate into an ephemeral keychain, builds a signed universal Release `.app` with Hardened Runtime + secure timestamp, notarizes & staples via `notarytool` (App Store Connect API key `.p8`), packages & signs Sparkle 2 `.zip` + `appcast.xml`, creates & notarizes & mount-verifies a `.dmg`, writes `SHA256SUMS` + `release.json`, uploads dSYMs/notarization logs as artifacts, publishes the GitHub Release, and destroys all temporary credentials.
- **`.github/workflows/release-please.yml`** — Optional one-click Release PR automation using Conventional Commits.
- **`templates/`** — Standardized 15-line `ci.yml`, `release.yml`, and local dev `Makefile`.

## Required GitHub Secrets (in `release` environment)

| Secret | Purpose |
| :--- | :--- |
| `DEVELOPER_ID_P12_BASE64` | Base64-encoded Developer ID Application `.p12` |
| `DEVELOPER_ID_P12_PASSWORD` | Password for the `.p12` |
| `APPLE_DEVELOPMENT_TEAM` | 10-character Apple Team ID |
| `APP_STORE_CONNECT_KEY_P8_BASE64` | Base64-encoded App Store Connect API `.p8` key |
| `APP_STORE_CONNECT_KEY_ID` | App Store Connect API Key ID |
| `APP_STORE_CONNECT_ISSUER_ID` | App Store Connect API Issuer ID |
| `SPARKLE_PRIVATE_KEY_BASE64` | Base64-encoded Sparkle 2 EdDSA private key (optional if `enable-sparkle: false`) |

## Cutting a Release

1. Update version (`MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`) and `Documentation/RELEASE_NOTES.md` (or merge the `release-please` PR).
2. Tag and push:
   ```sh
   git tag v1.2.3
   git push origin v1.2.3
   ```
3. GitHub Actions builds, signs, notarizes, packages, verifies, and publishes the release automatically.

## Local Dev Interface

Copy `templates/Makefile.template` to each app repo so every project supports the same 4 commands:

```sh
make build   # Debug build for host arch
make test    # Unit tests (no signing required)
make run     # Build and open the Debug .app
make verify  # Tests + git diff --check + unsigned universal Release build
```
