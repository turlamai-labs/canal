#lang racket/base

;; Canal desktop entry: glaze runs the shared engine behind the system
;; WebView. Window behavior stays here; product logic stays in
;; shared/engine/ (see AGENTS.md ownership routing).

(require glaze
         racket/runtime-path
         "shared/engine/main.rkt")

(define-runtime-path public "public")

(module+ main
  (run-app #:public-dir public
           #:api api
           #:title "Canal"
           #:width 1440
           #:height 900
           #:app-id canal-app-id
           #:window-state #t))

(provide api canal-app-id public)
