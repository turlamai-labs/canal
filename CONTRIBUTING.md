# Contributing to Canal

Canal follows the TurLamAI family workflow:

- **Interface changes start in the prototype.** `design/prototype/` is the
  UI truth source; production UI and engine API land after the prototype
  is accepted (`design/DESIGN.md` records the contract).
- **API changes are schema-checked.** Run `raco glaze schema check --json`
  before merging any change to `shared/engine/`.
- **Verification floor.** `raco test shared/engine/` and
  `bash scripts/check-release-version.sh` must pass; CI runs both on
  every push and pull request.
- **Synthetic samples only.** Every bus frame, signal, database and
  diagnostic sequence in this repository is synthetic — no
  company/project-identifiable material, ever.
- **Bilingual docs.** Public default is English; complete Chinese paths
  live in `*.zh-CN.md` with reciprocal links.

License: AGPL-3.0. By contributing you agree your contributions are
licensed under it.
