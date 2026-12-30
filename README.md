# Canal

**An agent-native, vendor-neutral ECU bus workbench — observe, simulate, diagnose, automate.**

**English** · [简体中文](README.zh-CN.md)

[![CI](https://github.com/turlamai-labs/canal/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai-labs/canal/actions/workflows/ci.yml) [![Racket](https://img.shields.io/badge/Racket-9F1D20?logo=racket&logoColor=white)](https://racket-lang.org/) [![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

> **Development preview — first loop runs.** The P1 observe seed is live and CI-verified: a virtual-bus engine (bounded latest-wins ring, counted overflow, cursor polling), DBC decode through the family codec, a workbench trace view over the real routes in the desktop window, and a headless deterministic CLI. First-run acceptance runs against the real WebView (`verify.rkt`; burst leg at 8 000 msg/s). No installers are published yet; hardware adapters, diagnostics and the MCP face land with the phased slices below.

## Why Canal?

The daily seat of vehicle-bus engineering belongs to a closed, seat-licensed, Windows-locked toolchain whose automation surface is a GUI driven through a COM API and whose scripting language is a niche proprietary dialect. The open ecosystem has excellent parts — signal databases, bus transports, protocol codecs — but nobody has assembled them into a product an engineer (or an agent) can sit in all day. Canal's bet:

- **Vendor-neutral by construction.** Any adapter: SocketCAN first, vendor USB interfaces through thin C bindings. Any database: DBC first, then the rest of the open-format family. Any automation host: a headless CLI and an MCP server running the same Racket engine as the desktop workbench.
- **Agent-native, not agent-flattered.** Deterministic JSON, exit codes that never lie, bounded failure evidence — and a built-in virtual bus with simulated ECUs, so the full loop runs and CI-tests without any hardware on the bench.
- **No second proprietary language.** Domain scripting is Racket; configurations are declarative JSON documents that humans and agents can both read, write and diff. The workbench serves humans; the same engine serves agents.
- **Racket + C.** Domain logic lives in pure Racket (the family's protocol codecs are bit-exact and FFI-free); vendor libraries are reached through thin, auditable C shims.

## Status

| Phase | Scope | State |
| --- | --- | --- |
| P0 | Skeleton: engine surface, release pipeline, design contract | done |
| P1 | Observe — virtual bus + SocketCAN, DBC decode, trace/graph, log & replay, headless CLI | in progress — engine, CLI, trace view, first-verification measured; SocketCAN, log/replay next |
| P2 | Simulate — restbus from DBC, interactive stimulus, scenario plans | pending |
| P3 | Diagnose — UDS console over ISO-TP/DoIP, sessions, security access, DIDs, DTCs | pending |
| P4 | Formats & automation — ARXML/LDF/ODX import, log-format compatibility, MCP server, test generation | pending |

Declared platforms: Linux (the deep path — SocketCAN and `vcan` CI), macOS and Windows (vendor adapters through C bindings). All platforms share the virtual-bus, no-hardware path. The support matrix only grows by measured evidence, never by ambition.

## Install

No release assets are published yet. Build and run the skeleton from source (Racket, then glaze and crypto):

```bash
git clone https://github.com/turlamai-labs/canal.git
cd canal
raco pkg install --auto --no-docs --skip-installed \
  git+https://github.com/turlamai-labs/glaze.git#e2731a3a1440c9cf705f2c0e77b945a3dec05e79
raco pkg install --auto --no-docs --skip-installed crypto
raco make main.rkt
racket main.rkt
```

When releases exist, each tag ships the family asset set (Linux `deb/rpm/AppImage/flatpak/tar.gz` ×2 architectures, macOS `DMG/zip` (Apple Silicon), Windows `MSI/zip`) plus a single aggregate `SHA256SUMS` and an Ed25519-signed `update-manifest.json` verified by the built-in updater.

## Documentation languages

English is the public default; complete Chinese paths live in `*.zh-CN.md` with reciprocal links.

## License

AGPL-3.0 — see [LICENSE](LICENSE).
