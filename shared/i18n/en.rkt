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

   ;; ---- update check ----
   'update-available "Version ~a is available."
   'update-uptodate "Up to date."))
