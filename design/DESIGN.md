# Exit conditions

1. [ ] Core screens complete: workspace shell, Trace view, Signals & graphs view, Adapters view, Diagnostics console (P3), Automation view. Prototypes exist in `prototype/`; final user acceptance remains open.
2. [ ] Interaction logic frozen: trace streaming contract (pause / filter / virtual scrolling), adapter lifecycle, decode pipeline, deterministic JSON surfaces. Freezing requires the P1 first-verification slice results below.
3. [ ] HIG checklist passes: content first, direct manipulation, immediate feedback, error prevention, keyboard access, non-color feedback, consistent navigation. Final review remains open.
4. [ ] User is satisfied. Only the user can close this condition.

# canal design contract

## Brief

Project identifier: `canal`. Brand in prose: **Canal**. An agent-native,
vendor-neutral ECU bus workbench: observe, simulate, diagnose, automate.
Built on a Racket engine and system WebView through glaze. The prototype
is the editable first UI baseline, not a marketing site. Product business
logic belongs in the Racket engine; local JavaScript demonstrates the
interaction contract for typed RPC integration.

Status: **prototype not started** — the interactive prototype lands with the
next design slice (`prototype/`, ahead of any production UI). This file
currently owns the planned screen inventory and the verification gates.

## Planned core screens

- **Workspace shell** — multi-pane workbench layout, density and theme
  control, keyboard map for the whole tool.
- **Trace view** — the daily surface: high-rate frame stream, DBC-decoded
  signals, pause/filter, virtual scrolling, detail inspection.
- **Signals & graphs view** — signal selection, live charts, gauges.
- **Adapters view** — bus interfaces (virtual, SocketCAN, vendor USB),
  connection lifecycle, honest capability reporting per interface.
- **Diagnostics console** (P3) — UDS request/response with structured
  decode, sessions, security access, DID/DTC views.
- **Automation view** — scenario plans and scripted runs over the same
  engine the CLI and MCP expose.

## First-verification slice (P1 gate)

Glaze WebView sustained trace-rendering throughput under burst frame rates,
with engine-side throttling and virtual scrolling. The measured ceiling and
the chosen push contract are recorded here when the slice runs; the trace
interaction cannot be frozen before that measurement exists.

## Family alignment

- Design truth source: `tlai-product` `references/design-standard.md` —
  this repo records only Canal-specific decisions, never a copy of family
  rules or token tables.
- Token/geometry truth (once the prototype lands): `prototype/shared.css`,
  light/dark paired; this file records semantic names, purpose and
  decisions only.
- Exceptions to family rules are recorded back into this contract.
