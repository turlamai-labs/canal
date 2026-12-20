#lang racket/base

;; Virtual-bus contract tests: ring overflow is latest-wins and counted,
;; cursor polling never replays, and the tick face is a pure function —
;; the deterministic contract behind the live thread face.

(require rackunit
         racket/list
         json
         "bus.rkt"
         "frame.rkt")

;; ---- tick face: pure and deterministic ---------------------------------------

(define demo (make-schedule
              (list (spec 100 #f 100 'counter 8 "A")
                    (spec 202 #f 50 'counter 8 "B"))))

;; ---- JSON face: descriptions are jsexpr data -----------------------------------
;; The bridge encodes route results as jsexpr; a symbol VALUE fails there
;; (first-run acceptance caught 'kind as a symbol). Pin the whole
;; description encodes.
(check-true (jsexpr? (schedule-describe demo)))
(check-equal? (hash-ref (first (schedule-describe demo)) 'kind) "counter")

;; First emission lands after one period; ties keep spec order; two
;; identical calls produce identical events (the CLI relies on this).
(check-equal? (schedule-events demo 120)
              (list (list 50 (spec 202 #f 50 'counter 8 "B") 1)
                    (list 100 (spec 100 #f 100 'counter 8 "A") 1)
                    (list 100 (spec 202 #f 50 'counter 8 "B") 2)))
(check-equal? (schedule-events demo 120) (schedule-events demo 120))
;; Until 0: silent bus, no emissions.
(check-equal? (schedule-events demo 0) '())

;; Counter payloads carry the emission count little-endian.
(define counter-spec (spec 7 #f 10 'counter 8 "C"))
(check-equal? (spec-payload counter-spec 1) (bytes 1 0 0 0 0 0 0 0))
(check-equal? (spec-payload counter-spec 258) (bytes 2 1 0 0 0 0 0 0))
;; Const payloads are the fixed 0xA5 pattern.
(check-equal? (spec-payload (spec 9 #f 10 'const 3 "D") 5) (bytes #xA5 #xA5 #xA5))

;; ---- ring: push, seq, overflow -------------------------------------------------

(define (small-bus) (make-vbus #:capacity 4))

;; ---- latest-per-id face (the signals data source) --------------------------

;; Empty bus: no live values.
(check-equal? (vbus-latest (make-vbus #:capacity 4)) '())

;; Alternating ids: one entry per id, each the newest of its kind.
(define lb (make-vbus #:capacity 16))
(for ([i (in-range 1 7)])
  (vbus-push! lb (if (even? i) 100 202) (bytes i 0 0 0 0 0 0 0) #:ts i))
(check-equal? (length (vbus-latest lb)) 2)
(check-equal? (frame-ts (findf (lambda (f) (= (frame-id f) 100)) (vbus-latest lb))) 6)
(check-equal? (frame-ts (findf (lambda (f) (= (frame-id f) 202)) (vbus-latest lb))) 5)
;; A scan window of 1 sees only the newest entry.
(check-equal? (map frame-ts (vbus-latest lb 1)) '(6))

;; Empty bus: nothing to poll, cursor unchanged.
(let-values ([(frames next skipped) (vbus-poll (small-bus) 0 100)])
  (check-equal? frames '())
  (check-equal? next 0)
  (check-equal? skipped 0))

;; Seq is monotonic from 1; poll returns oldest-first.
(define b1 (small-bus))
(for ([i (in-range 1 4)])
  (check-equal? (vbus-push! b1 i (bytes i)) i))
(let-values ([(frames next skipped) (vbus-poll b1 0 100)])
  (check-equal? (map frame-seq frames) '(1 2 3))
  (check-equal? (map frame-id frames) '(1 2 3))
  (check-equal? next 3)
  (check-equal? skipped 0))

;; Overflow at capacity: oldest sacrificed, counted, latest-wins.
(define b2 (small-bus))
(for ([i (in-range 1 11)])
  (vbus-push! b2 i (bytes i)))
(let-values ([(frames next skipped) (vbus-poll b2 0 100)])
  ;; capacity 4 -> only seq 7..10 are retained.
  (check-equal? (map frame-seq frames) '(7 8 9 10))
  (check-equal? skipped 6))
(let ([stats (vbus-stats b2)])
  (check-equal? (hash-ref stats 'pushed) 10)
  (check-equal? (hash-ref stats 'dropped) 6)
  (check-equal? (hash-ref stats 'held) 4)
  (check-equal? (hash-ref stats 'oldestSeq) 7))

;; A lagging cursor is told what it lost and resumes from the oldest.
(define b3 (small-bus))
(for ([i (in-range 1 11)])
  (vbus-push! b3 i (bytes i)))
(let-values ([(frames next skipped) (vbus-poll b3 2 100)])
  (check-equal? (map frame-seq frames) '(7 8 9 10))
  (check-equal? skipped 4)
  (check-equal? next 10))
;; A caught-up cursor sees nothing new.
(let-values ([(frames next skipped) (vbus-poll b3 10 100)])
  (check-equal? frames '())
  (check-equal? next 10)
  (check-equal? skipped 0))

;; Limit truncation: polling continues where it stopped.
(define b4 (make-vbus #:capacity 16))
(for ([i (in-range 1 9)])
  (vbus-push! b4 i (bytes i)))
(let-values ([(f1 c1 s1) (vbus-poll b4 0 3)])
  (check-equal? (map frame-seq f1) '(1 2 3))
  (check-equal? c1 3)
  (check-equal? s1 0)
  (let-values ([(f2 c2 s2) (vbus-poll b4 c1 3)])
    (check-equal? (map frame-seq f2) '(4 5 6))
    (check-equal? c2 6)
    (let-values ([(f3 c3 s3) (vbus-poll b4 c2 3)])
      (check-equal? (map frame-seq f3) '(7 8))
      (check-equal? c3 8))))

;; Extended ids and ts ride through the frame model.
(define b5 (small-bus))
(vbus-push! b5 #x1F00315 (bytes 1 2 3) #:extended? #t #:ts 12.5)
(let-values ([(frames _next _skipped) (vbus-poll b5 0 10)])
  (define f (car frames))
  (check-true (frame-extended? f))
  (check-equal? (frame-id f) #x1F00315)
  (check-equal? (frame-ts f) 12.5))

;; Clear resets seq and drops; stats agree.
(vbus-clear! b5)
(let ([stats (vbus-stats b5)])
  (check-equal? (hash-ref stats 'pushed) 0)
  (check-equal? (hash-ref stats 'dropped) 0)
  (check-equal? (hash-ref stats 'held) 0))

;; ---- wall-clock face: start, observe, stop -----------------------------------

;; The thread face delivers the same ids the schedule declares; stop
;; freezes the count. Deliberately generous sleeps — this asserts the
;; delivery contract, not timing precision (the tick face owns that).
(define b6 (small-bus))
(vbus-start! b6 demo)
(check-true (vbus-running? b6))
(sleep 0.35)
(vbus-stop! b6)
(check-false (vbus-running? b6))
(let-values ([(frames cursor _) (vbus-poll b6 0 100)])
  (check-true (pair? frames))
  (check-true (andmap (lambda (f) (if (member (frame-id f) '(100 202)) #t #f))
                      frames))
  ;; After stop no new traffic arrives.
  (let-values ([(frames2 _next2 _skipped2) (vbus-poll b6 cursor 100)])
    (check-equal? frames2 '())))
;; Restart is idempotent (no duplicate threads, no error).
(vbus-start! b6 demo)
(vbus-start! b6 demo)
(sleep 0.15)
(vbus-stop! b6)
(check-false (vbus-running? b6))

;; ---- statistics face: per-id counts over the newest window ---------------
;; Empty bus: nothing counted, span 0.
(let-values ([(rows total span) (vbus-counts (make-vbus #:capacity 16))])
  (check-equal? total 0)
  (check-equal? span 0)
  (check-equal? (hash-count rows) 0))
;; Mixed kinds, per-id counting: 3 of id 100, 2 of id 202, 1 FD frame.
;; Rows key on (list ch id extended?) — the channel rides the stats.
(define cb (make-vbus #:capacity 32))
(for ([i (in-range 1 4)]) (vbus-push! cb 100 (bytes i) #:ts (* 10 i)))
(for ([i (in-range 1 3)]) (vbus-push! cb 202 (bytes i) #:ts (+ 30 (* 10 i))))
(vbus-push! cb #x77 (make-bytes 20 7) #:ts 60 #:kind 'fd)
(let-values ([(rows total span) (vbus-counts cb)])
  (check-equal? total 6)
  (check-true (>= span 50))
  (check-equal? (first (hash-ref rows (list 0 100 #f))) 3)
  (check-equal? (second (hash-ref rows (list 0 100 #f)))
                (* 3 (+ 47 8)))    ; three 1-byte classic frames
  (check-equal? (first (hash-ref rows (list 0 202 #f))) 2)
  (check-equal? (first (hash-ref rows (list 0 #x77 #f))) 1)
  (check-equal? (second (hash-ref rows (list 0 #x77 #f)))
                (+ 67 (* 8 20))))   ; FD 20-byte frame: 67 + 8*20
;; Channel separation: the same id on two channels is two rows.
(vbus-push! cb 100 (bytes 9) #:ts 70 #:ch 2)
(let-values ([(rows total _) (vbus-counts cb)])
  (check-equal? total 7)
  (check-true (hash-has-key? rows (list 2 100 #f)))
  (check-true (hash-has-key? rows (list 0 100 #f)))
  ;; The latest face keys per channel too: both survive as distinct.
  (define latest (vbus-latest cb))
  (check-true (>= (length latest) 2)))

;; ---- cross-custodian stop (regression anchor) -----------------------------
;; Each glaze request runs under its own custodian; kill-thread demands
;; the CALLER's custodian solely manage the thread, so stopping a bus
;; started in an earlier request used to raise and leak the generators
;; pushing forever (the three-view acceptance run caught it over the
;; real bridge). Threads live under per-start custodians and stop shuts
;; them down — from any context, foreign included.
(define b7 (small-bus))
(define foreign-cust (make-custodian))
(parameterize ([current-custodian foreign-cust])
  (vbus-start! b7 demo))
(sleep 0.15)
(vbus-stop! b7)                       ; outside the owning custodian
(check-false (vbus-running? b7))
(let-values ([(f7 c7 _) (vbus-poll b7 0 100)])
  (check-true (pair? f7))
  (sleep 0.30)
  ;; The ring is frozen after the stop: nothing new arrives.
  (let-values ([(f8 c8 _) (vbus-poll b7 c7 100)])
    (check-equal? f8 '())))
(custodian-shutdown-all foreign-cust)

;; ---- preserve-clock restart (restbus toggle semantics) -------------------
;; Restarting the generators while running keeps the relative clock:
;; new frames' ts never jump backwards. Without the flag, started-at
;; resets and the trace's time column would run backwards on a mute.
(define b8 (small-bus))
(vbus-start! b8 demo)
(sleep 0.30)
(let-values ([(f8 c8 _) (vbus-poll b8 0 100)])
  (check-true (pair? f8))
  (define max-ts (for/fold ([m 0]) ([f (in-list f8)])
                   (max m (frame-ts f))))
  (vbus-start! b8 demo #:preserve-clock? #t)
  (sleep 0.30)
  (let-values ([(f9 _c9 _) (vbus-poll b8 c8 100)])
    (check-true (pair? f9))
    (for ([f (in-list f9)])
      (check-true (>= (frame-ts f) max-ts))))
  (vbus-stop! b8))
