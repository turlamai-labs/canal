#lang racket/base

;; The LIN workbench face: the virtual master runs the LDF schedule at
;; its declared cadence, frames land in the ring with verifiable
;; checksums, the trace cursor discipline matches the CAN ring, and
;; stopping freezes the bus.

(module+ test
  (require racket/list
           rackunit
           "ldf.rkt"
           "lin.rkt"
           "linface.rkt")

  (test-case "the sample session runs its schedule"
    (define s (make-lin-session))
    ;; Bounded wait for one full round (3 frames): CI runners starve
    ;; threads past any fixed sleep.
    (define-values (frames next skipped)
      (let retry ([n 0])
        (define-values (f nx sk) (lin-session-frames s -1))
        (if (or (> (length f) 2) (>= n 40))
            (values f nx sk)
            (begin (sleep 0.1) (retry (add1 n))))))
    (define-values (_f2 _n2 _s2) (lin-session-frames s next))
    ;; The 100/100/50 ms table cycles: at least one full round by 350 ms.
    (check-true (> (length frames) 2))
    (check-true (>= next 2))
    (check-true (>= _n2 next))
    (check-equal? skipped 0)
    ;; Every frame's checksum verifies against its own pid and kind.
    (for ([f frames])
      (check-true
       (lin-checksum-ok? (lin-id->protected (lin-frame-id f))
                         (lin-frame-data f)
                         (lin-frame-checksum f)
                         'enhanced)))
    (stop-lin-session! s))

  (test-case "frames arrive at the declared cadence"
    (define s (make-lin-session))
    (sleep 0.05)
    (define n1 (hash-ref (lin-session-stats s) 'nextSeq))
    (sleep 1.0)
    (define n2 (hash-ref (lin-session-stats s) 'nextSeq))
    ;; Three slots summing to 250 ms per round => ~12 frames/s
    ;; nominal. CI runners starve threads (macos especially): accept
    ;; 2..24 in the 1 s window — the schedule advances and nothing
    ;; runs away, precision lives in the deterministic unit tests.
    (check-true (<= 2 (- n2 n1) 24)
                (format "~a frames in 1s" (- n2 n1)))
    (stop-lin-session! s))

  (test-case "trace cursor discipline"
    (define s (make-lin-session))
    (sleep 0.3)
    ;; First page of 2, then continue from the returned cursor. The
    ;; second page waits (bounded) for the schedule to advance — a
    ;; starved CI runner may not have pushed new frames yet.
    (define-values (page1 c1 _s1) (lin-session-trace s -1 2))
    (check-equal? (length page1) 2)
    (define-values (page2 c2 _s2)
      (let retry ([n 0])
        (define-values (p c sk) (lin-session-trace s c1 2))
        (if (or (pair? p) (>= n 40))
            (values p c sk)
            (begin (sleep 0.1) (retry (add1 n))))))
    (check-true (pair? page2))
    (check-true (> c2 c1))
    ;; No frame repeats across pages.
    (define seqs
      (append (map (lambda (r) (hash-ref r 'seq)) page1)
              (map (lambda (r) (hash-ref r 'seq)) page2)))
    (check-equal? (length (remove-duplicates seqs)) (length seqs))
    (stop-lin-session! s))

  (test-case "stop freezes the ring"
    (define s (make-lin-session))
    (sleep 0.15)
    (stop-lin-session! s)
    (define n (hash-ref (lin-session-stats s) 'nextSeq))
    (sleep 0.2)
    (check-equal? (hash-ref (lin-session-stats s) 'nextSeq) n))

  (test-case "summary reports the LDF honestly"
    (define s (make-lin-session))
    (define sum (lin-session-summary s))
    (check-equal? (hash-ref sum 'schedule) "MotorScheduler")
    (check-equal? (hash-ref sum 'checksumKind) "enhanced")
    (define ldf (hash-ref sum 'ldf))
    (check-equal? (hash-ref ldf 'master) "CEM")
    (check-equal? (hash-ref ldf 'signals) 3)
    (check-equal? (hash-ref ldf 'frames) 3)
    (stop-lin-session! s))

  (test-case "an explicit 1.3 LDF runs classic checksums"
    (define old-ldf
      (string->bytes/utf-8
       (string-append
        "LIN_description_file;\n"
        "LIN_protocol_version = \"1.3\";\n"
        "LIN_speed = 9600;\n"
        "Signals { A: 8, 5, P, S ; }\n"
        "Frames { F: 4, P, 1 { A, 0 ; } }\n"
        "Schedule_tables { T { F delay 20 ms ; } }\n")))
    (define s (make-lin-session old-ldf))
    (sleep 0.1)
    (check-equal? (hash-ref (lin-session-summary s) 'checksumKind)
                  "classic")
    (define-values (frames _c _s) (lin-session-frames s -1 5))
    (check-true (pair? frames))
    (for ([f frames])
      (check-true
       (lin-checksum-ok? (lin-id->protected (lin-frame-id f))
                         (lin-frame-data f)
                         (lin-frame-checksum f)
                         'classic)))
    (stop-lin-session! s))

  (test-case "init values pack LSB-first at their offsets"
    ;; A: 8 bits, init 5, at offset 0 -> the single data byte is 0x05.
    (define one-sig
      (string->bytes/utf-8
       (string-append
        "LIN_description_file;\n"
        "LIN_protocol_version = \"2.2\";\n"
        "Signals { A: 8, 5, P, S ; B: 4, 10, P, S ; }\n"
        "Frames { F: 4, P, 2 { A, 0 ; B, 8 ; } }\n"
        "Schedule_tables { T { F delay 20 ms ; } }\n")))
    (define s (make-lin-session one-sig))
    (sleep 0.08)
    (define-values (frames _c _s) (lin-session-frames s -1 3))
    (check-true (pair? frames))
    ;; byte0 = 0x05 (A); byte1 low nibble = 10 (B at bit offset 8).
    (check-equal? (first (lin-frame-data (first frames))) #x05)
    (check-equal? (second (lin-frame-data (first frames))) #x0A)
    (stop-lin-session! s)))
