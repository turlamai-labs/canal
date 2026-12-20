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

Status: **workbench trace view live over the engine** — `public/` carries
the production shell (trace screen wired to the real routes: connect,
cursor poll, decode, DBC open/sample) and the first-verification numbers
below are measured on it in the real WebView. Prototypes stay in
`prototype/` as the design baseline (tokens are truth there;
`public/shared.css` is a verbatim copy, CI-enforced).

## Capture review candidate · issue #2

Open [Capture](prototype/index.html) locally. One selection drives trace,
scope and inspector. Cursor B snaps to the nearest matching frame. Set A
pins a time across filters. Values use the latest sample at or before
the cursor, expiring after one nominal period. A gap breaks the line.
The inspector compares bytes with the prior frame of the same ID and
physical values with A. No claim about the cause of a missing sample.

The capture is a bounded offline fixture. Its JSON is a review export,
not an engine replay log. It uses illustrative Intel field definitions
and does not parse DBC files. Live throughput measurements below belong
to the existing trace path only. Keep the monitor profile and isolate the
candidate palette and layout in capture.css until owner review. Shared
production tokens stay unchanged.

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

### Pre-measurement (browser harness, 2026-12-19)

Environment: ZCode in-app browser (WKWebView) hosting the prototype at
1280×720, page `visibilityState: visible`. **Measured limitation**: the
host clamps every JS timer to ~0.5–1 Hz regardless of visibility (probe: a
fresh 33 ms interval fired 6 times in 3 s, median gap 574 ms, max 998 ms;
requestAnimationFrame is throttled the same way). So the harness can verify
the architecture shape but not cadence; frame pacing is measurable only on
the real product surface. Numbers below are steady-state 1 s windows of the
rate ladder plus one synchronous benchmark.

- **Producer/commit split holds.** With the commit path decoupled, the
  producer sustained the configured rate at every rung — 20 020 msg/s at the
  20 000 rung. The previous inline-commit version stalled at ~998 msg/s
  there: the producer's own callback was carrying the whole DOM burst
  (measured then at ~320 ms per 20 k-row commit). Lesson, now a contract:
  the producer never touches the DOM; it only writes an in-memory
  latest-wins ring; a separate commit tick owns DOM writes with a fixed
  per-tick budget.
- **DOM row pool is stable.** Fixed 500 `<tr>` pool, zero DOM growth at
  every rung; fixed column widths mean data refresh causes no reflow jump
  (监控档).
- **Overload is sampled honestly.** At the 20 k rung the walk-through
  window read: pushed 19 760/s, trimmed 1 066 784 (counted, never silent),
  backlog pinned at 0, view stays on the newest frames. This mirrors the
  engine ring contract client-side.
- **DOM commit cost (synchronous, no timers, 20 k frames through the pool)**:
  pure mutation 2.2 µs/row (~456 k rows/s); with a forced layout every 256
  rows — the commit-tick shape — 20.9 µs/row (**~48 k rows/s**). The chosen
  budget of 256 rows × ~30 ticks/s = 7.7 k rows/s sits ~6× under the
  layout-inclusive ceiling.
- **Contract carried into the production trace view**: engine poll limit
  sized to the commit budget; the poll cursor loop feeds the same
  producer-ring → commit-tick pipeline; `skipped`/`dropped` from the engine
  ring surface in the same metrics strip.

Still pending (the actual gate): ~~real WebView measurement~~ — recorded
below.

### First-verification results (real WebView window, 2026-12-19)

Method: the family acceptance pattern, no human clicks. `verify.rkt` opens
the real system WebView, navigates to `index.html?connect=1` (the bootstrap
query the frontend understands), asserts from inside the engine that the
page's Connect action actually drove the session, waits for steady state,
captures the window and prints engine stats. The burst leg reruns the same
script with `CANAL_BOOT_DBC=examples/stress.dbc` (40 messages × 5 ms ≈
8 000 msg/s). Numbers below pair the page's own metrics strip (read from
the capture) with engine-side truth (printed by the script).

- **Demo leg (≈35 msg/s, the DBC cycle-time schedule):** bus 33/s,
  rendered 33/s (full fidelity, nothing lost at any layer), commit 28/s
  (real timer cadence in the app's WebView — no host clamping; the IAB
  harness cannot show this), skipped 0, trimmed 0, ring 190/8192. Engine:
  pushed 196 over the run, dropped 0.
- **Burst leg (≈8 000 msg/s):** bus 7504/s, rendered 5120/s — exactly the
  poll capacity (512 × 10 polls/s), trimmed 0; skipped 7 336 and engine
  dropped 36 248: the engine ring outran the poll by ~2.9 k/s and every
  frame the client could not take is counted, never silent. Ring full at
  8192/8192, view stays on the newest (varied Stress rows advancing).
- **Two real bugs the acceptance run caught that the unit suite could
  not** (why this gate exists):
  1. `schedule-describe` emitted the spec kind as a symbol VALUE —
     invalid jsexpr; the route unit tests never cross the bridge's JSON
     encoding, the real WebView invoke did. Regression anchor added
     (`jsexpr?` over the description in bus-test).
  2. The commit tick trimmed anything above its 256-row budget instead of
     leaving the rest for the next tick — with smooth prototype flow
     this never engaged, but the real poll delivers 512-frame bursts
     every 100 ms, so the tick ate half of every burst (rendered stalled
     at 2 304/s, trimmed 12 032). Fixed: the tick commits
     min(backlog, budget) and leaves the rest; overflow counting belongs
     to the ring alone (cap 8192, latest-wins). After the fix rendered
     reached the poll ceiling with trimmed 0.
- **Sizing now measured end-to-end:** poll limit 512 × 10/s = 5.1 k rows/s
  is the binding constraint by design; commit capacity 256 × ~28/s =
  7.2 k rows/s holds headroom over it; both sit far under the measured
  DOM ceiling (~48 k rows/s layout-inclusive). The push contract for this
  slice is cursor polling; the glaze event-bus/SSE alternative stays
  deferred until a workload shows the poll cadence binding on something
  other than its own limit.
- Environment note: the app window is not yet AX-visible to macOS
  automation (racket-CLI launch + custom run-loop shape; the family
  acceptance path needs no AX, but agent-driven interactive UI testing
  would benefit — recorded for the glaze line). The ZCode in-app browser
  clamps all timers to ~0.5–1 Hz regardless of visibility, so it can
  verify architecture but never cadence.

## 打磨记录

- 2026-12-19 · #2 · Owner requested a substantial redesign. First pass
  combined scope, trace and inspection to keep the timing context visible.
  Existing load harness moved to trace.html.
- Second pass separated per-ID cycle from B−A and marked changed bytes
  with an underline. All three series show units at the cursor.
- Third pass kept inspection pinned on empty results, disabled empty
  export and added a single action to recover the fault context.
  DOM smoke checked the 200 ms gap (nine missing samples), ID isolation,
  stepping, zoom, theme, empty results, stale samples and replay.
  Browser layout, pointer use, desktop integration and owner review remain
  open. See [review steps](README.md).

- 2026-12-20 — the P2.5 measurement batch landed in two waves. First
  wave: the Statistics panel (per-message rates and an estimated load
  over the engine's ring window, 1 Hz pooled rows) and the trace head
  filter — a VIEW-side substring over id/name/data with a `filtered`
  counter that reports what the eye did not see; the ring, the
  recorder and the statistics never learn about the filter (a filter
  that edited the record would be a lie). The MCP stdio server
  (family FlashPilot pattern) exposes the same route procedures the
  GUI drives — one engine, one truth; the ASC import is the read-only
  migration face: classic lines parse, FD and unknown lines are
  counted with a first sample, never silently dropped. Second wave
  (multichannel, P2.5 close-out): `ch` became a first-class frame
  field, `api/bus/connect-channels` takes a comma list where mixed
  virtual/socketcan rigs are the point (generators on the first
  virtual channel, one socket per socketcan entry, frames tagged at
  birth), and the trace/stats tables grew a Ch column. Honesty
  anchors from this batch: connect-channels validates BEFORE it tears
  down (a bad channel list never kills a running session — the
  module test caught the teardown-order bug); the MCP boundary needed
  a json-safe conversion (route error-key symbols are not JSON — the
  channel test drove the first error-key response over stdio and the
  encoder refused it); replay now preserves frame kind/brs/ch (a
  pre-existing gap the ch roundtrip test exposed).

- 2026-12-20 — the Signals and Adapters screens landed as the third
  production view over the same session (one window, three views; the
  trace pipeline never stops while another view is visible). Signals
  samples `api/signals/live` — the engine's newest-retained-frame-per-id
  face (`vbus-latest`, no cursor to keep) — at 10 Hz into a fixed
  240-point ring with the prototype's strip-chart draw (the line moves
  because the data moves); the live-values table keeps one pooled row per
  message. Adapters renders the engine's own interface inventory with
  per-row lifecycle (connect/stop over the same routes the strip uses)
  plus the database and recorder state; the vendor USB row stays an
  honest `planned` pill until hardware-in-loop measurement. Bootstrap
  query extended: `?view=trace|signals|adapters` drives the screens
  without a human click; `verify.rkt` asserts all three legs (six
  verdicts) on the demo and burst fixtures.
  The three-leg acceptance run caught a third real bug the unit suite
  could not see: `kill-thread` across glaze request custodians is
  refused ("the current custodian does not solely manage the specified
  thread"), so a re-connect over the real bridge raised and LEAKED the
  previous generators pushing forever — the production Stop path had
  the same landmine. Threads now live under per-start custodians and
  `vbus-stop!` shuts them down (works from any context); regression
  anchor added (cross-custodian stop). The run also surfaced missing
  i18n keys (`btn-record`/`btn-replay`/`btn-stop-record` had been
  showing as raw key names on the buttons) — fixed en+zh.
  Post-fix legs: status "Virtual bus running with the demo schedule.",
  bus 34/s, decoded values live; burst leg ALL PASS at the measured
  ceiling with honest overflow counters. Environment note: the installed
  `keel` package lagged the glaze dependency chain (`keel/semver`
  missing → stale compiled-cache linklet mismatch); resolved by
  `raco pkg update --auto keel` + `raco make` rebuild.
- 2026-12-20 — the Simulate view landed as the fourth workbench
  screen (restbus rows + stimulus form over `api/restbus` and the
  encode→send chain). Restbus is per-message mute/resume with a
  preserved relative clock: the ring, cursor and sequence survive the
  restart, so muting is a live surgery on the schedule, never a
  context reset — the honest restbus semantics (a real ECU bench also
  silences one node without clearing the scope). The stimulus form
  closes the P2 round-trip: decode's choice names encode back
  (VAL_ reverse-lookup), and the form chains encode→send over the
  same routes an agent drives. verify.rkt now carries four legs (six
  → eight verdicts) on both fixtures; the simulate capture shows the
  demo schedule's three rows all "sending" with mute buttons.
  Environment note: the glaze family repo moved under us mid-session
  twice (export variants of `select-update`) — stale compiled caches
  surface as linklet mismatches; `raco make` on the entry points
  resolves each time.
- 2026-12-19 — first-verification closed on the real product surface:
  production trace view wired to the engine, measured in the real WebView
  (demo leg full fidelity, burst leg sampling honestly at the poll
  ceiling). The acceptance run caught two real bugs the unit suite could
  not (symbol-as-jsexpr-value across the bridge; commit-budget trimming
  eating poll bursts) — both fixed with regression anchors. Bootstrap
  query `?connect=1` is the automation affordance; `verify.rkt` is the
  non-interactive acceptance gate. Owner review round 1 pending per
  family design-standard §10 (evidence screenshots delivered in chat).
- 2026-12-19 — prototype three screens landed with the monitor-profile
  token set; first-verification pre-measurement recorded above (architecture
  verified in-harness; cadence deferred to the real WebView). Evidence
  screenshots delivered in chat for the owner's design pass.

## Family alignment

- Design truth source: `tlai-product` `references/design-standard.md` —
  this repo records only Canal-specific decisions, never a copy of family
  rules or token tables.
- Token/geometry truth (once the prototype lands): `prototype/shared.css`,
  light/dark paired; this file records semantic names, purpose and
  decisions only.
- Exceptions to family rules are recorded back into this contract.
