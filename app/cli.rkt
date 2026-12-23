#lang racket/base

;; canal — the headless agent face: deterministic dump, record, replay.
;;
;;   racket app/cli.rkt dump   [--dbc <path>] [--duration-ms <ms>] [--limit <n>]
;;   racket app/cli.rkt record [--dbc <path>] --out <path> [--duration-ms <ms>] [--limit <n>]
;;   racket app/cli.rkt replay --log <path> [--dbc <path>] [--limit <n>]
;;
;; All three run the tick face (pure schedule/log events over a virtual
;; timeline — no threads, no clocks) and are byte-deterministic: the
;; same arguments produce the same bytes (the tests pin this across
;; process boundaries). dump prints canal.dump/1 JSON:
;;   { "schema": "canal.dump/1", "ok": true, "dbc": ..., "count": n,
;;     "dropped": n, "frames": [ {seq, ts, id, name?, data, signals?} ] }
;; record writes a canal.log/1 line log (the same format the workbench
;; records live) and prints a summary; replay reads one back through
;; the same decode path.
;;
;; Exit codes: 0 ok · 2 usage · 3 dbc/log/io error. Exit codes never lie.

(require json
         racket/file
         racket/list
         racket/match
         racket/path
         racket/port
         racket/runtime-path
         "../shared/engine/asc.rkt"
         "../shared/engine/bus.rkt"
         "../shared/engine/dbcview.rkt"
         "../shared/engine/frame.rkt"
         "../shared/engine/log.rkt")

;; One level up from app/ to the repo root — NOT two (the engine modules
;; sit deeper, their ../../ is correct; from here it is ../).
(define-runtime-path sample-dbc "../examples/demo.dbc")
(define-runtime-path self "cli.rkt")

;; Shared: one frame as dump JSON, decoded against db when the id is
;; known. dump and replay emit identical frame objects (the roundtrip
;; test pins this equality).
(define (frame-dump-jsexpr db f)
  (define base (frame->jsexpr f))
  (define decoded (and db
                       (session-decode db (frame-id f) (frame-extended? f)
                                       (frame-data f))))
  (if decoded
      (hash-set* base
                 ;; JSON strings, not symbols (jsexpr contract)
                 'name (symbol->string (hash-ref decoded 'message))
                 'signals (hash-ref decoded 'signals))
      base))

;; Load a DBC (or #f for none) and the schedule it implies — the shared
;; front of dump and record. Errors propagate to the command's handler.
(define (load-dbc-or-false dbc-path)
  (and dbc-path
       (load-dbc-bytes (path->string (file-name-from-path dbc-path))
                       (file->bytes dbc-path))))

(define (schedule-for db)
  (if (and db (positive? (hash-count (session-cycle-times db))))
      (dbc-schedule db)
      default-schedule))

;; The whole dump in one function — callable from tests without argv.
;; Returns (cons exit-code json-string).
(define (dump #:dbc-path dbc-path
              #:duration-ms duration-ms
              #:limit limit)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (cons 3 (jsexpr->string
                   (hasheq 'schema "canal.dump/1"
                           'ok #f
                           'error "dbc"
                           'detail (exn-message e)))))])
    (define db (load-dbc-or-false dbc-path))
    (define sched (schedule-for db))
    ;; The ring holds at most `limit` frames — overflow is observable in
    ;; `dropped`, never silent.
    (define bus (make-vbus #:capacity limit))
    (for ([event (in-list (schedule-events sched duration-ms))])
      (define ts (first event))
      (define sp (second event))
      (define k (third event))
      (vbus-push! bus (spec-id sp) (spec-payload sp k)
                  #:extended? (spec-extended? sp)
                  #:ts ts))
    (define-values (frames _next _skipped) (vbus-poll bus 0 limit))
    (define stats (vbus-stats bus))
    (define frame-jsexprs
      (for/list ([f (in-list frames)]) (frame-dump-jsexpr db f)))
    (cons 0
          (jsexpr->string
           (hasheq 'schema "canal.dump/1"
                   'ok #t
                   'dbc (and db (dbc-session-name db))
                   'durationMs duration-ms
                   'count (length frame-jsexprs)
                   'dropped (hash-ref stats 'dropped)
                   'frames frame-jsexprs)))))

;; record: the tick face of the schedule written to a canal.log/1 file —
;; the same format the workbench records live, minus wall timing.
;; Overflow past `limit` lands in the log as a counted gap marker (never
;; silent). Returns (cons exit-code json-string) like dump.
(define (cli-record #:dbc-path dbc-path
                    #:out out-path
                    #:duration-ms duration-ms
                    #:limit limit)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (cons 3 (jsexpr->string
                   (hasheq 'schema "canal.record/1"
                           'ok #f
                           'error "dbc-or-io"
                           'detail (exn-message e)))))])
    (define db (load-dbc-or-false dbc-path))
    (define sched (schedule-for db))
    (define bus (make-vbus #:capacity limit))
    (for ([event (in-list (schedule-events sched duration-ms))])
      (define ts (first event))
      (define sp (second event))
      (define k (third event))
      (vbus-push! bus (spec-id sp) (spec-payload sp k)
                  #:extended? (spec-extended? sp)
                  #:ts ts))
    (define-values (frames _next _skipped) (vbus-poll bus 0 limit))
    (define dropped (hash-ref (vbus-stats bus) 'dropped))
    (define writer (open-log-writer out-path
                                    #:dbc-name (and db (dbc-session-name db))))
    (for ([f (in-list frames)]) (log-write-frame! writer f))
    (when (positive? dropped) (log-write-gap! writer dropped))
    (define stats (close-log-writer! writer))
    (cons 0
          (jsexpr->string
           (hasheq 'schema "canal.record/1"
                   'ok #t
                   'path (hash-ref stats 'path)
                   'dbc (and db (dbc-session-name db))
                   'frames (hash-ref stats 'frames)
                   'gaps (hash-ref stats 'gaps)
                   'skipped (hash-ref stats 'skipped))))))

;; replay: read a canal.log (or an imported .asc) back through the same
;; decode path dump uses — the roundtrip half of the record contract.
;; ASC is the read-only migration face: FD lines and anything
;; unrecognized are counted in the result, never silently dropped.
;; Errors reading answer error "log" (never a bad parse silently
;; accepted).
(define (cli-replay #:log-path log-path
                    #:dbc-path dbc-path
                    #:limit limit)
  (with-handlers
      ([exn:fail?
        (lambda (e)
          (cons 3 (jsexpr->string
                   (hasheq 'schema "canal.dump/1"
                           'ok #f
                           'error "log"
                           'detail (exn-message e)))))])
    (define db (load-dbc-or-false dbc-path))
    (define asc? (regexp-match? #rx"\\.asc$" (path->string log-path)))
    (define-values (meta frames)
      (if asc? (read-asc log-path) (read-log log-path)))
    (define kept (take frames (min limit (length frames))))
    (define frame-jsexprs
      (for/list ([f (in-list kept)]) (frame-dump-jsexpr db f)))
    (cons 0
          (jsexpr->string
           (hasheq 'schema "canal.dump/1"
                   'ok #t
                   'source (if asc? "asc" "log")
                   'dbc (hash-ref meta 'dbc #f)
                   'count (length frame-jsexprs)
                   'log (hasheq 'frames (hash-ref meta 'frames)
                                'gaps (hash-ref meta 'gaps 0)
                                'skipped (hash-ref meta 'skipped))
                   'frames frame-jsexprs)))))

(define (usage)
  (eprintf
   "usage: canal dump   [--dbc <path>] [--duration-ms <ms>] [--limit <n>]\n")
  (eprintf
   "       canal record [--dbc <path>] --out <path> [--duration-ms <ms>] [--limit <n>]\n")
  (eprintf
   "       canal replay --log <path> [--dbc <path>] [--limit <n>]\n"))

;; The CLI half of the agent operation table (app/operations.rkt).
(define CLI-COMMANDS '("dump" "record" "replay"))
(provide CLI-COMMANDS main)

;; argv parsing stays hand-rolled and total: unknown flags or missing
;; values answer usage + exit 2; numbers must parse; per-command required
;; flags are enforced before the command runs.
(define (parse-flags args)
  (let loop ([args args] [acc '()])
    (cond
      [(null? args) (reverse acc)]
      [(and (pair? args) (pair? (cdr args)) (regexp-match? #rx"^--" (car args)))
       (loop (cddr args) (cons (cons (substring (car args) 2) (cadr args)) acc))]
      [else (usage) (exit 2)])))

(define (flag flags key)
  (cond [(assoc key flags) => cdr] [else #f]))

(define (require-flag flags key)
  (define v (flag flags key))
  (unless v (usage) (exit 2))
  v)

(define (flag-num flags key default)
  (define v (flag flags key))
  (cond
    [(not v) default]
    [(string->number v) => values]
    [else (usage) (exit 2)]))

(define (opt-path v) (and v (string->path v)))

(define (main argv)
  (define args (vector->list argv))
  (cond
    [(null? args) (usage) (exit 2)]
    [(member (car args) '("--help" "-h")) (usage) (exit 0)]
    [else
     (define flags (parse-flags (cdr args)))
     (define result
       (case (car args)
         [("dump")
          (dump #:dbc-path (opt-path (flag flags "dbc"))
                #:duration-ms (flag-num flags "duration-ms" 250)
                #:limit (flag-num flags "limit" 500))]
         [("record")
          (cli-record #:dbc-path (opt-path (flag flags "dbc"))
                      #:out (string->path (require-flag flags "out"))
                      #:duration-ms (flag-num flags "duration-ms" 250)
                      #:limit (flag-num flags "limit" 500))]
         [("replay")
          (cli-replay #:log-path (string->path (require-flag flags "log"))
                      #:dbc-path (opt-path (flag flags "dbc"))
                      #:limit (flag-num flags "limit" 500))]
         [else (usage) (exit 2)]))
     (displayln (cdr result))
     (exit (car result))]))

(module+ main
  (main (current-command-line-arguments)))

(module+ test
  (require rackunit)
  ;; Determinism: the same arguments produce byte-identical output.
  (define d1 (dump #:dbc-path sample-dbc #:duration-ms 120 #:limit 100))
  (define d2 (dump #:dbc-path sample-dbc #:duration-ms 120 #:limit 100))
  (check-equal? (car d1) 0)
  (check-equal? (cdr d1) (cdr d2))
  ;; The tick face owns the numbers: 120 ms of the demo schedule emits
  ;; exactly 3 events — 202@50, 202@100, 100@100 (513 ticks at 200 ms).
  (check-equal? (hash-ref (string->jsexpr (cdr d1)) 'count) 3)
  ;; Decoded names ride along, as JSON strings.
  (define frames (hash-ref (string->jsexpr (cdr d1)) 'frames))
  (check-true (andmap (lambda (f) (hash-has-key? f 'name)) frames))
  (check-true (andmap (lambda (f) (hash-has-key? f 'signals)) frames))
  ;; Overflow is observable: limit 2 keeps the newest frames, drops 1.
  (define d3 (dump #:dbc-path #f #:duration-ms 120 #:limit 2))
  (check-equal? (hash-ref (string->jsexpr (cdr d3)) 'count) 2)
  (check-equal? (hash-ref (string->jsexpr (cdr d3)) 'dropped) 1)
  ;; No DBC: raw frames without name/signals, default schedule.
  (check-false (hash-has-key? (car (hash-ref (string->jsexpr (cdr d3)) 'frames)) 'name))
  ;; Bad DBC path: exit 3 with the error key (codes never lie).
  (define bad (dump #:dbc-path (string->path "/nonexistent/x.dbc")
                    #:duration-ms 10 #:limit 10))
  (check-equal? (car bad) 3)
  (check-equal? (hash-ref (string->jsexpr (cdr bad)) 'error) "dbc")
  ;; Subprocess smoke: argv wiring, exit code, stdout shape and
  ;; byte-determinism across process boundaries.
  (define (run-dump)
    (define-values (sp out in err)
      (subprocess #f #f #f (find-executable-path "racket")
                  (path->string self)
                  "dump" "--dbc" (path->string sample-dbc)
                  "--duration-ms" "120" "--limit" "50"))
    (close-output-port in)
    (define text (port->string out))
    (close-input-port out)
    (close-input-port err)
    ;; Status is only meaningful after the wait: without it the answer can
    ;; still be 'running (CI caught the race the local fast path hid).
    (subprocess-wait sp)
    (cons (subprocess-status sp) text))
  (define run1 (run-dump))
  (define run2 (run-dump))
  (check-equal? (car run1) 0)
  (check-equal? (cdr run1) (cdr run2))
  (check-equal? (hash-ref (string->jsexpr (cdr run1)) 'schema) "canal.dump/1")
  (check-equal? (hash-ref (string->jsexpr (cdr run1)) 'count) 3)
  ;; Usage errors answer exit 2 with empty stdout.
  (define-values (sp-bad out-bad in-bad err-bad)
    (subprocess #f #f #f (find-executable-path "racket")
                (path->string self) "nonsense"))
  (close-output-port in-bad)
  (define text-bad (port->string out-bad))
  (close-input-port out-bad)
  (close-input-port err-bad)
  (subprocess-wait sp-bad)
  (check-equal? (subprocess-status sp-bad) 2)
  (check-equal? text-bad "")

  ;; ---- record -> replay: the log roundtrip -----------------------------
  (define tmp-dir (make-temporary-file "canal-cli-~a" 'directory))
  (define log-file (build-path tmp-dir "demo.log"))
  (define log-file-2 (build-path tmp-dir "demo2.log"))
  (define rec1 (cli-record #:dbc-path sample-dbc #:out log-file
                           #:duration-ms 120 #:limit 50))
  (define rec2 (cli-record #:dbc-path sample-dbc #:out log-file-2
                           #:duration-ms 120 #:limit 50))
  (check-equal? (car rec1) 0)
  (check-true (file-exists? log-file))
  ;; Byte determinism: the same arguments write identical log files.
  (check-equal? (file->bytes log-file) (file->bytes log-file-2))
  (define rec-meta (string->jsexpr (cdr rec1)))
  (check-equal? (hash-ref rec-meta 'frames) 3)
  (check-equal? (hash-ref rec-meta 'gaps) 0)
  ;; The log reads back with integrity intact.
  (define-values (meta log-frames) (read-log log-file))
  (check-equal? (hash-ref meta 'frames) 3)
  (check-equal? (hash-ref meta 'dbc) "demo.dbc")
  ;; Replay emits exactly the frames a direct dump of the same schedule
  ;; reports (same frame objects, decode and all).
  (define rep (cli-replay #:log-path log-file #:dbc-path sample-dbc #:limit 50))
  (check-equal? (car rep) 0)
  (define rep-j (string->jsexpr (cdr rep)))
  (check-equal? (hash-ref rep-j 'count) 3)
  (define d-direct
    (string->jsexpr (cdr (dump #:dbc-path sample-dbc #:duration-ms 120
                               #:limit 50))))
  (check-equal? (hash-ref rep-j 'frames) (hash-ref d-direct 'frames))
  ;; A bad log answers exit 3, error "log" — never a silent accept.
  (define bad-rep (cli-replay #:log-path (build-path tmp-dir "nope.log")
                              #:dbc-path #f #:limit 5))
  (check-equal? (car bad-rep) 3)
  (check-equal? (hash-ref (string->jsexpr (cdr bad-rep)) 'error) "log")
  ;; record without --out answers usage exit 2 (codes never lie).
  (define-values (sp-rec out-rec in-rec err-rec)
    (subprocess #f #f #f (find-executable-path "racket")
                (path->string self) "record"))
  (close-output-port in-rec)
  (define text-rec (port->string out-rec))
  (close-input-port out-rec)
  (close-input-port err-rec)
  (subprocess-wait sp-rec)
  (check-equal? (subprocess-status sp-rec) 2)
  (check-equal? text-rec "")
  ;; ASC import through the replay face: hex ids parse, the source key
  ;; says where the frames came from, and the FD line is counted as
  ;; skipped — never silently dropped.
  (define asc-path (build-path tmp-dir "sample.asc"))
  (call-with-output-file asc-path #:exists 'truncate
    (lambda (p)
      (display "date Mon Dec 20\nbase hex timestamps relative\n" p)
      (display "   0.000000 1  100 Rx   d 8 64 00 00 80 00 00 00 00\n" p)
      (display "   0.004000 1  1ABCDEFx Tx  d 2 55 AA\n" p)
      (display "CANFD 0.008000 1  400 Rx F 64 00 00\n" p)))
  (define asc-run (cli-replay #:log-path asc-path #:dbc-path #f #:limit 10))
  (check-equal? (car asc-run) 0)
  (define asc-j (string->jsexpr (cdr asc-run)))
  (check-equal? (hash-ref asc-j 'source) "asc")
  (check-equal? (hash-ref asc-j 'count) 2)
  (define asc-f1 (first (hash-ref asc-j 'frames)))
  (check-equal? (hash-ref asc-f1 'id) #x100)
  ;; The ASC channel number rides through as given (files number from 1).
  (check-equal? (hash-ref asc-f1 'ch) 1)
  (check-equal? (hash-ref (hash-ref asc-j 'log) 'skipped) 1)
  (delete-directory/files tmp-dir))
