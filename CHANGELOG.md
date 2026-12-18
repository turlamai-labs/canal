# Changelog

All notable changes to Canal are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are
semver. The signed update feed (update-manifest.json) is produced from
this file's release section.

## [0.1.0]

Unreleased project skeleton — established at 立项 (project initiation).

### Added

- Project skeleton and initiation decision record (`docs/PRODUCT.md`):
  positioning, family boundaries, declared platforms, tech line
  (Racket engine + C adapter bindings + Glaze desktop), phased roadmap
  (P1 observe, P2 simulate, P3 diagnose, P4 formats/automation surface)
  and the pending-verification list (Glaze WebView trace throughput,
  adapter FFI hardware-in-loop, vcan CI determinism).
- Racket engine skeleton (`shared/engine/`): typed Glaze API surface
  with health / app-meta / i18n / update-check routes, bilingual string
  tables (`shared/i18n/`, en + zh, key-aligned), and the Ed25519
  update-manifest verifier (`updater.rkt`) with its trust-chain tests.
- Release pipeline: `release.yml` builds the family asset set (Linux
  x64/arm64 deb/rpm/AppImage/Flatpak/tar.gz, macOS arm64/x64 DMG/zip,
  Windows x64 MSI/zip), unified SHA256SUMS, fail-closed signed update
  feed, build provenance attestations. Version consistency gate
  (`scripts/check-release-version.sh`) runs in CI on every push.
- Update-signing key scripts (`scripts/update-keys.sh`,
  `scripts/make-update-manifest.sh`) following the family no-lingering
  key discipline (vault-only private key storage).
- Flatpak manifest and desktop entry (`flatpak/`).
- Design contract placeholder (`design/DESIGN.md`): planned core
  screens and exit conditions. The interactive prototype lands with the
  next design slice, ahead of any production UI.
