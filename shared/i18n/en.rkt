#lang racket/base

;; English strings. Keys are stable identifiers; UI truth = design/prototype/.
;; Explanatory copy is a product asset, not a comment — keep it at teaching
;; quality and mirror every key in zh.rkt.

(provide strings)

(define strings
  (hasheq
   ;; ---- app ----
   'app-name "Canal"
   'tagline "Agent-native, vendor-neutral ECU bus workbench"

   ;; ---- bus and trace phrases ----
   'bus-virtual-label "Virtual bus (in-process, synthetic traffic)"
   'bus-socketcan-label "SocketCAN: ~a (Linux native)"
   'phrase-connected-iface "Bus connected: ~a."
   'err-iface "This bus interface is not available on this machine."
   'phrase-connected "Virtual bus running with the demo schedule."
   'phrase-stopped "Bus stopped. The trace keeps what it holds."
   'phrase-cleared "Trace cleared."
   'phrase-dbc-loaded "Database loaded."
   'note-unknown-id "No message with this id in the loaded database."
   'filter-dbc "DBC database"
   'dialog-open-dbc "Open a DBC database"
   'dialog-save-log "Save bus log"
   'dialog-open-log "Open a bus log"
   'filter-log "Canal bus log"
   'note-sampling "The ring outran the client; skipped frames are counted and the view stays on the newest."
   'status-idle "Idle. Connect to start the virtual bus."
   'phrase-record-started "Recording bus traffic to ~a."
   'phrase-record-stopped "Recording stopped: ~a frames, ~a gap markers, ~a frames skipped."
   'phrase-replay-started "Replaying log: ~a frames."
   'phrase-sent "Frame ~a sent (~a bytes)."
   'phrase-restbus-toggled "Message ~a: ~a."
   'rb-on "sending"
   'rb-off "muted"
   'rb-note-virtual "Muting keeps the ring and the clock; only the muted id goes quiet."
   'rb-note-other "Restbus drives the virtual schedule — current face: ~a."

   ;; ---- workbench controls ----
   'btn-connect "Connect"
   'btn-stop "Stop"
   'btn-pause "Pause view"
   'btn-resume "Resume view"
   'btn-clear "Clear"
   'btn-record "Record"
   'btn-stop-record "Stop record"
   'btn-replay "Replay…"
   'btn-load-sample "Load sample"
   'btn-open-dbc "Open…"
   'nav-trace "Trace"
   'nav-signals "Signals"
   'nav-adapters "Adapters"
   'nav-simulate "Simulate"
   'chip-nodbc "No database loaded"
   'lbl-bus "bus"
   'lbl-rendered "rendered"
   'lbl-commit "commit"
   'lbl-skipped "skipped"
   'lbl-trimmed "trimmed"
   'lbl-ring "ring"

   ;; ---- simulate view ----
   'sim-restbus-head "Restbus — scheduled messages"
   'sim-stim-head "Stimulus — send a frame"
   'lbl-period "period"
   'btn-mute "Mute"
   'btn-unmute "Resume"
   'sim-signals-note "Raw values or VAL_ names — the encode face accepts both."
   'sim-pick-none "Pick a message…"
   'btn-send "Send"
   'sim-raw-head "Raw frame"
   'sim-data "Data (hex)"
   'sim-ext "29-bit extended"
   'sim-fd "CAN FD"
   'lbl-kind "Kind"
   'kind-classic "CAN classic"
   'kind-fd "CAN FD"

   ;; ---- signals & adapters views ----
   'sig-head "Live values"
   'sig-nodbc-note "No database loaded — load a DBC and values decode here."
   'sig-nothing "No frames flowing. Connect the bus and the newest frame per message lands here."
   'sig-chart-none "—"
   'ad-iface-head "Bus interfaces"
   'ad-virtual-desc "In-process, synthetic traffic; the no-hardware path every platform shares."
   'ad-socketcan-desc "Linux native — real CAN sockets through the kernel (vcan for CI)."
   'ad-usb-name "Vendor USB (PCAN · Kvaser)"
   'ad-usb-desc "macOS / Windows via vendor libraries through C bindings. Support rows appear only after hardware-in-loop measurement."
   'st-connected "running"
   'st-idle "stopped"
   'st-planned "planned"
   'ad-dbc-head "Database"
   'ad-rec-head "Recorder"
   'rec-idle "Not recording."
   'kv-file "File"
   'kv-messages "Messages"
   'kv-signals "Signals"
   'kv-cycle "Cycle times"
   'kv-path "Path"
   'kv-frames "Frames"
   'kv-gaps "Gap markers"
   'kv-skipped "Frames skipped"

   ;; ---- update check ----
   'update-available "Version ~a is available."
   'update-uptodate "Up to date."

   ;; ---- errors (deterministic keys; detail carries the cause) ----
   'err-dbc-parse "This file is not a readable DBC database."
   'err-bad-hex "Data must be whole bytes in hex (for example 01 A5 7C)."
   'err-no-dialog "File dialogs need the desktop app; use the CLI in a terminal."
   'err-unexpected "Something failed inside the engine."
   'err-log-parse "This file is not a readable canal.log/1 log."
   'err-encode "Encoding failed: check the signal names and values."
   'err-not-running "The bus is not running — connect first."
   'err-bad-id "The id does not fit the frame format (11-bit, or 29-bit extended)."
   'err-bad-dlc "Classic CAN carries at most 8 bytes."
   'err-bad-dlc-fd "CAN FD carries at most 64 bytes."))
