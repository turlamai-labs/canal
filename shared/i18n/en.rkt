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

   ;; ---- workbench controls ----
   'btn-connect "Connect"
   'btn-stop "Stop"
   'btn-pause "Pause view"
   'btn-resume "Resume view"
   'btn-clear "Clear"
   'btn-load-sample "Load sample"
   'btn-open-dbc "Open…"
   'nav-trace "Trace"
   'nav-signals "Signals"
   'nav-adapters "Adapters"
   'chip-nodbc "No database loaded"
   'lbl-bus "bus"
   'lbl-rendered "rendered"
   'lbl-commit "commit"
   'lbl-skipped "skipped"
   'lbl-trimmed "trimmed"
   'lbl-ring "ring"

   ;; ---- update check ----
   'update-available "Version ~a is available."
   'update-uptodate "Up to date."

   ;; ---- errors (deterministic keys; detail carries the cause) ----
   'err-dbc-parse "This file is not a readable DBC database."
   'err-bad-hex "Data must be whole bytes in hex (for example 01 A5 7C)."
   'err-no-dialog "File dialogs need the desktop app; use the CLI in a terminal."
   'err-unexpected "Something failed inside the engine."
   'err-log-parse "This file is not a readable canal.log/1 log."
   'err-encode "Encoding failed: check the signal names and values."))
