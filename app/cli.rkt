#lang racket/base

;; canal — headless frame dump, the agent face's first tool.
;;
;;   racket app/cli.rkt dump [--dbc <path>] [--duration-ms <ms>] [--limit <n>]
;;
;; Runs the tick face of the virtual bus (pure schedule events over a
;; virtual timeline — no threads, no clocks) and prints deterministic
;; JSON to stdout:
;;   { "schema": "canal.dump/1", "ok": true, "dbc": ..., "count": n,
;;     "dropped": n, "frames": [ {seq, ts, id, name?, data, signals?} ] }
;;
;; Exit codes: 0 ok · 2 usage · 3 DBC error. Exit codes never lie; the
;; same arguments produce byte-identical output (the tests pin this
;; across process boundaries).

(require json
         racket/file
         racket/list
         racket/match
         racket/path
         racket/port
         racket/runtime-path
         "../shared/engine/bus.rkt"
         "../shared/engine/dbcview.rkt"
         "../shared/engine/frame.rkt")

;; One level up from app/ to the repo root — NOT two (the engine modules
;; sit deeper, their ../../ is correct; from here it is ../).
(define-runtime-path sample-dbc "../examples/demo.dbc")
(define-runtime-path self "cli.rkt")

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
    (define db
      (and dbc-path
           (load-dbc-bytes (path->string (file-name-from-path dbc-path))
                           (file->bytes dbc-path))))
    (define sched
      (if (and db (positive? (hash-count (session-cycle-times db))))
          (dbc-schedule db)
          default-schedule))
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
      (for/list ([f (in-list frames)])
        (define base (frame->jsexpr f))
        (define decoded (and db (session-decode db (frame-id f)
                                                (frame-extended? f)
                                                (frame-data f))))
        (if decoded
            (hash-set* base
                       ;; JSON strings, not symbols (jsexpr contract)
                       'name (symbol->string (hash-ref decoded 'message))
                       'signals (hash-ref decoded 'signals))
            base)))
    (cons 0
          (jsexpr->string
           (hasheq 'schema "canal.dump/1"
                   'ok #t
                   'dbc (and db (dbc-session-name db))
                   'durationMs duration-ms
                   'count (length frame-jsexprs)
                   'dropped (hash-ref stats 'dropped)
                   'frames frame-jsexprs)))))

(define (usage)
  (eprintf "usage: canal dump [--dbc <path>] [--duration-ms <ms>] [--limit <n>]\n"))

;; argv parsing stays hand-rolled and total: unknown flags or missing
;; values answer usage + exit 2; numbers must parse; everything else
;; flows through `dump`.
(define (main argv)
  (define (parse args dbc-path duration-ms limit)
    (cond
      [(null? args) (list dbc-path duration-ms limit)]
      [(equal? (car args) "--dbc")
       (unless (pair? (cdr args)) (usage) (exit 2))
       (parse (cddr args) (string->path (cadr args)) duration-ms limit)]
      [(equal? (car args) "--duration-ms")
       (unless (pair? (cdr args)) (usage) (exit 2))
       (define n (string->number (cadr args)))
       (unless n (usage) (exit 2))
       (parse (cddr args) dbc-path n limit)]
      [(equal? (car args) "--limit")
       (unless (pair? (cdr args)) (usage) (exit 2))
       (define n (string->number (cadr args)))
       (unless n (usage) (exit 2))
       (parse (cddr args) dbc-path duration-ms n)]
      [else (usage) (exit 2)]))
  (define args (vector->list argv))
  (cond
    [(null? args) (usage) (exit 2)]
    [(member (car args) '("--help" "-h")) (usage) (exit 0)]
    [(not (equal? (car args) "dump")) (usage) (exit 2)]
    [else
     (match-define (list dbc-path duration-ms limit)
       (parse (cdr args) #f 250 500))
     (define result (dump #:dbc-path dbc-path
                          #:duration-ms duration-ms
                          #:limit limit))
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
  (check-equal? text-bad ""))
