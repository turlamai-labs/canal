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
   'phrase-connected "Virtual bus running with the demo schedule."
   'phrase-stopped "Bus stopped. The trace keeps what it holds."
   'phrase-cleared "Trace cleared."
   'phrase-dbc-loaded "Database loaded."
   'note-unknown-id "No message with this id in the loaded database."
   'filter-dbc "DBC database"
   'dialog-open-dbc "Open a DBC database"
   'note-sampling "The ring outran the client; skipped frames are counted and the view stays on the newest."
   'status-idle "Idle. Connect to start the virtual bus."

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
   'err-unexpected "Something failed inside the engine."))
