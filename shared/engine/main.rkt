#lang racket/base

;; Canal engine — the typed API surface (glaze.rktd schema-module) and
;; the workbench session.
;;
;; Canal is an agent-native, vendor-neutral ECU bus workbench: observe,
;; simulate, diagnose, automate. This slice carries the P1 observe seed:
;; the virtual bus (bounded latest-wins ring, cursor polling, observable
;; overflow), the DBC view (load/decode/cycle-times) and the trace
;; routes. Diagnostics, real transports and the MCP face land with
;; their phases (see docs/PRODUCT.md).
;;
;; Every string-bearing route takes `lang` ("en" | "zh"); string tables
;; live in ../i18n. Engine errors carry stable keys with the raw cause
;; in `detail` (collapsible per the family design contract).

(require glaze
         glaze/api-macros
         glaze/types
         racket/file
         racket/format
         racket/list
         racket/path
         racket/runtime-path
         racket/symbol
         "../i18n/en.rkt"
         (prefix-in zh: "../i18n/zh.rkt")
         "bus.rkt"
         "dbcview.rkt"
         "frame.rkt"
         "updater.rkt")

(provide api
         canal-app-id
         app-version
         session-schedule
         load-sample-dbc
         ;; read face for acceptance scripts (verify.rkt): the live session
         current
         (struct-out session))

(define canal-app-id "com.turlamai.canal")
(define app-version "0.1.0")

;; ---- string tables ----------------------------------------------------------

(define en-strings strings)
(define zh-strings zh:strings)

(define (strings-for lang)
  (if (equal? lang "zh") zh-strings en-strings))

(define (s lang key)
  (hash-ref (strings-for lang) key (hash-ref en-strings key (symbol->string key))))

(define (norm-lang lang)
  (if (equal? lang "zh") "zh" "en"))

;; ---- engine errors ------------------------------------------------------------

(struct exn:fail:canal exn:fail (key data) #:transparent)

(define (raise-canal-error key #:detail [detail #f])
  (raise (exn:fail:canal (format "canal: ~a" key) (current-continuation-marks)
                         key detail)))

(define (guard lang thunk)
  (with-handlers
      ([exn:fail:canal?
        (lambda (e)
          (hasheq 'ok #f
                  'blocked #t
                  'error-key (exn:fail:canal-key e)
                  'error (s lang (exn:fail:canal-key e))
                  'detail (exn:fail:canal-data e)))])
    (thunk)))

;; ---- session -------------------------------------------------------------------

;; One workbench session: the virtual bus plus the loaded DBC database
;; (dbc is #f until a database loads; unknown ids are normal, decode
;; answers known #f). Boot loads the synthetic sample so the first run
;; has a story to tell (family pattern: sample boots with the app).
;;
;; CANAL_BOOT_DBC points the boot database at another fixture (the
;; acceptance script loads examples/stress.dbc for the burst gate); the
;; sample stays the default so the first run always tells the demo story.
(define-runtime-path demo-dbc-path "../../examples/demo.dbc")

(struct session (bus dbc) #:transparent)

(define (boot-dbc-path)
  (define override (getenv "CANAL_BOOT_DBC"))
  (if (and override (file-exists? override))
      (string->path override)
      demo-dbc-path))

(define (load-sample-dbc)
  (define path (boot-dbc-path))
  (load-dbc-bytes (path->string (file-name-from-path path))
                  (file->bytes path)))

(define (boot)
  (session (make-vbus)
           (with-handlers ([exn:fail? (lambda (_) #f)])
             (load-sample-dbc))))

(define state-box (box #f))
(define state-lock (make-semaphore 1))

(define (current)
  (or (unbox state-box)
      (call-with-semaphore state-lock
        (lambda ()
          (or (unbox state-box)
              (let ([s (boot)])
                (set-box! state-box s)
                s))))))

(define (update! f)
  (call-with-semaphore state-lock
    (lambda ()
      (define next (f (unbox state-box)))
      (set-box! state-box next)
      next)))

;; ---- schedule ----------------------------------------------------------------

;; The live schedule: DBC cycle times when the database declares them,
;; otherwise the built-in demo traffic.
(define (session-schedule s)
  (define db (session-dbc s))
  (if (and db (positive? (hash-count (session-cycle-times db))))
      (dbc-schedule db)
      default-schedule))

;; ---- routes -------------------------------------------------------------------
;; POST everywhere (invoke style), matching the family's bridge contract.

(define-api-routes api
  [(GET "api/health" #:returns (grecord "Health" "ok" GString
                                         "version" GString))
   (health)
   (hasheq 'ok #t 'version app-version)]

  [(POST "api/app/meta" #:returns GValue)
   (app-meta [lang GString "en"])
   (hasheq 'name (s (norm-lang lang) 'app-name) 'version app-version)]

  [(POST "api/i18n/strings" #:returns GValue)
   (i18n-strings [lang GString "en"])
   (strings-for (norm-lang lang))]

  [(POST "api/app/update-check" #:returns GValue)
   (app-update-check [lang GString "en"])
   (let ([l (norm-lang lang)])
     ;; Family notify-and-open semantics: a failed check degrades to
     ;; "up to date", never to a less-verified claim.
     (define candidate (check-update-signed app-version))
     (if candidate
         (hasheq 'ok #t 'update-available #t
                 'version (hash-ref candidate 'version)
                 'url (hash-ref candidate 'url)
                 'phrase (format (s l 'update-available)
                                 (hash-ref candidate 'version)))
         (hasheq 'ok #t 'update-available #f
                 'phrase (s l 'update-uptodate))))]

  ;; ---- bus ------------------------------------------------------------

  [(POST "api/bus/interfaces" #:returns GValue)
   (bus-interfaces [lang GString "en"])
   (let ([l (norm-lang lang)])
     (hasheq 'ok #t
            'interfaces
            (list (hasheq 'id "virtual"
                          'kind "virtual"
                          'label (s l 'bus-virtual-label)
                          'connected (vbus-running? (session-bus (current)))))))]

  [(POST "api/bus/connect" #:returns GValue)
   (bus-connect [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       ;; NB: the local is `sess` — a local `s` would shadow the i18n
       ;; accessor used below (caught by the route test).
       (define sess (current))
       (define sched (session-schedule sess))
       (define bus (session-bus sess))
       ;; Fresh session semantics: the ring (and its sequence) resets so
       ;; the trace starts from the connection, not before it.
       (vbus-clear! bus)
       (vbus-start! bus sched)
       (hasheq 'ok #t
               'running #t
               'cleared #t
               'schedule (schedule-describe sched)
               'phrase (s l 'phrase-connected)
               'stats (vbus-stats bus))))]

  [(POST "api/bus/stop" #:returns GValue)
   (bus-stop [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define bus (session-bus (current)))
       (vbus-stop! bus)
       (hasheq 'ok #t
               'running (vbus-running? bus)
               'phrase (s l 'phrase-stopped)
               'stats (vbus-stats bus))))]

  ;; ---- trace ----------------------------------------------------------

  ;; The observe loop: poll by cursor, newest frames after the last one
  ;; seen, bounded by limit; skipped > 0 means the ring outran the
  ;; client (frames older than the oldest retained are gone — the
  ;; response says so instead of pretending continuity).
  [(POST "api/trace/poll" #:returns GValue)
   (trace-poll [cursor GInt64 0] [limit GInt64 200] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define bus (session-bus (current)))
       (define-values (frames next skipped) (vbus-poll bus cursor limit))
       (hasheq 'ok #t
               'frames (map frame->jsexpr frames)
               'nextCursor next
               'skipped skipped
               'running (vbus-running? bus)
               'stats (vbus-stats bus))))]

  [(POST "api/trace/clear" #:returns GValue)
   (trace-clear [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (vbus-clear! (session-bus (current)))
       (hasheq 'ok #t 'phrase (s l 'phrase-cleared))))]

  ;; ---- dbc ------------------------------------------------------------

  [(POST "api/dbc/state" #:returns GValue)
   (dbc-state [lang GString "en"])
   (let ([db (session-dbc (current))])
     (if db
         (session-summary db)
         (hasheq 'loaded #f 'name #f 'messages 0 'signals 0 'cycleTimes 0)))]

  [(POST "api/dbc/open" #:returns GValue)
   (dbc-open [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (unless (dialog-supported?) (raise-canal-error 'err-no-dialog))
       (define path
         (pick-file #:title (s l 'dialog-open-dbc)
                    #:filters (list (list (s l 'filter-dbc) "*.dbc"))))
       (cond
         [(not path) (hasheq 'ok #t 'cancelled #t)]
         [else
          (define data
            (with-handlers ([exn:fail? (lambda (e) (raise-canal-error 'err-dbc-parse #:detail (exn-message e)))])
              (file->bytes path)))
          (define db
            (with-handlers ([exn:fail? (lambda (e) (raise-canal-error 'err-dbc-parse #:detail (exn-message e)))])
              (load-dbc-bytes (path->string (file-name-from-path path)) data)))
          (update! (lambda (s) (session (session-bus s) db)))
          (hasheq 'ok #t 'cancelled #f
                  'phrase (s l 'phrase-dbc-loaded)
                  'dbc (session-summary db))])))]

  [(POST "api/dbc/load-sample" #:returns GValue)
   (dbc-load-sample [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define db
         (with-handlers ([exn:fail? (lambda (e) (raise-canal-error 'err-dbc-parse #:detail (exn-message e)))])
           (load-sample-dbc)))
       (update! (lambda (s) (session (session-bus s) db)))
       (hasheq 'ok #t
               'phrase (s l 'phrase-dbc-loaded)
               'dbc (session-summary db))))]

  ;; ---- decode ---------------------------------------------------------

  ;; Decode one frame against the loaded database. Unknown ids answer
  ;; known #f with a note (never an error); bad hex is an error.
  [(POST "api/trace/decode" #:returns GValue)
   (trace-decode [id GInt64] [ext GInt64 0] [data GString] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define extended? (> ext 0))
       (define payload (hex->bytes data))
       (unless payload (raise-canal-error 'err-bad-hex))
       (define db (session-dbc (current)))
       (define decoded (and db (session-decode db id extended? payload)))
       (if decoded
           (hasheq 'ok #t 'known #t
                   'id id 'ext extended?
                   ;; JSON strings, not symbols (jsexpr contract)
                   'message (symbol->string (hash-ref decoded 'message))
                   'dlc (hash-ref decoded 'dlc)
                   'signals (hash-ref decoded 'signals))
           (hasheq 'ok #t 'known #f
                   'id id 'ext extended?
                   'note (s l 'note-unknown-id)))))]

  )

(module+ test
    (require rackunit)
    ;; Health, meta and the string-table contract, no display needed.
    (check-equal? (hash-ref (health) 'ok) #t)
    (check-equal? (hash-ref (health) 'version) app-version)
    (check-equal? (hash-ref (app-meta "en") 'name) "Canal")
    (check-equal? (hash-ref (app-meta "en") 'version) "0.1.0")
    ;; Key parity: en and zh carry the same keys (中英同源).
    (check-equal? (sort (hash-keys en-strings) symbol<?)
                  (sort (hash-keys zh-strings) symbol<?))
    ;; Boot: the synthetic sample database is loaded (3 messages, 6
    ;; signals, 3 cycle times).
    (check-true (dbc-session? (session-dbc (current))))
    (define summary (session-summary (session-dbc (current))))
    (check-equal? (hash-ref summary 'name) "demo.dbc")
    (check-equal? (hash-ref summary 'messages) 3)
    (check-equal? (hash-ref summary 'signals) 7)
    (check-equal? (hash-ref summary 'cycleTimes) 3)
    ;; Connect restarts cleanly; polling observes frames by cursor.
    (check-true (hash-ref (bus-connect "en") 'ok))
    (check-true (hash-ref (bus-connect "en") 'ok))
    (sleep 0.30)
    (define first-poll (trace-poll 0 200 "en"))
    (check-true (hash-ref first-poll 'ok))
    (define frames (hash-ref first-poll 'frames))
    (check-true (pair? frames))
    (check-true (andmap (lambda (f) (if (member (hash-ref f 'id) '(100 202 513)) #t #f))
                        frames))
    (define cursor (hash-ref first-poll 'nextCursor))
    (check-true (hash-ref first-poll 'running))
    ;; Polling by cursor never replays what was seen.
    (sleep 0.10)
    (define second-poll (trace-poll cursor 200 "en"))
    (for ([f (in-list (hash-ref second-poll 'frames))])
      (check-true (> (hash-ref f 'seq) cursor)))
    ;; Stop keeps the trace; running reports #f.
    (check-true (hash-ref (bus-stop "en") 'ok))
    (check-false (hash-ref (trace-poll 0 200 "en") 'running))
    ;; Decode against the sample: EngineSpeed raw 100 -> 25.0 rpm, and
    ;; IgnitionOn (bit 31 = byte 3 bit 7) resolves through its VAL_ table.
    (define decoded (trace-decode 100 0 "64000080" "en"))
    (check-true (hash-ref decoded 'known))
    (check-equal? (hash-ref decoded 'message) "EngineState")
    (define signals (hash-ref decoded 'signals))
    (check-equal? (hash-ref signals 'EngineSpeed) 25.0)
    (check-equal? (hash-ref signals 'IgnitionOn) "on")
    ;; Unknown id: known #f with a note, never an error.
    (define unknown (trace-decode 999 0 "0102" "en"))
    (check-false (hash-ref unknown 'known))
    ;; Bad hex and bad DBC text surface as stable error keys through the
    ;; guard (raw cause rides in detail).
    (check-equal? (hash-ref (trace-decode 100 0 "XYZ" "en") 'error-key) 'err-bad-hex)
    (define bad-dbc
      (with-handlers ([exn:fail:canal? values])
        (raise-canal-error 'err-dbc-parse #:detail "boom")))
    (check-equal? (exn:fail:canal-key bad-dbc) 'err-dbc-parse)
    (define bad-parse
      (guard "en" (lambda ()
        (with-handlers ([exn:fail? (lambda (e) (raise-canal-error 'err-dbc-parse #:detail (exn-message e)))])
          (load-dbc-text "bad" "THIS IS NOT A DBC")))))
    (check-equal? (hash-ref bad-parse 'error-key) 'err-dbc-parse)
    ;; Reset for other tests.
    (vbus-stop! (session-bus (current)))
    (vbus-clear! (session-bus (current))))
