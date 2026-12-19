#lang racket/base

;; DBC-view contract tests against the synthetic sample database in
;; examples/demo.dbc (messages, signals, cycle times, decode semantics
;; anchored to the family dbc package's cantools-validated arithmetic).

(require rackunit
         racket/file
         racket/list
         racket/runtime-path
         "bus.rkt"
         "dbcview.rkt")

(define-runtime-path demo-dbc "../../examples/demo.dbc")

(define db (load-dbc-bytes "demo.dbc" (file->bytes demo-dbc)))

;; ---- summary -------------------------------------------------------------------

(define summary (session-summary db))
(check-equal? (hash-ref summary 'loaded) #t)
(check-equal? (hash-ref summary 'name) "demo.dbc")
(check-equal? (hash-ref summary 'messages) 3)
(check-equal? (hash-ref summary 'signals) 7)
(check-equal? (hash-ref summary 'cycleTimes) 3)

;; ---- cycle times: the Vector-standard BA_ attributes --------------------------

(check-equal? (hash-ref (session-cycle-times db) 100) 100)
(check-equal? (hash-ref (session-cycle-times db) 202) 50)
(check-equal? (hash-ref (session-cycle-times db) 513) 200)

;; ---- decode --------------------------------------------------------------------

;; EngineSpeed 0|16@1+ (0.25,0): raw 100 -> 25.0 rpm; IgnitionOn
;; resolves through its VAL_ table; short payloads are zero-padded.
(define d1 (session-decode db 100 #f (bytes 100 0)))
(check-equal? (hash-ref d1 'message) 'EngineState)
(check-equal? (hash-ref d1 'dlc) 8)
(define sig1 (hash-ref d1 'signals))
(check-equal? (hash-ref sig1 'EngineSpeed) 25.0)
(check-equal? (hash-ref sig1 'IgnitionOn) "off")
(check-equal? (hash-ref sig1 'CoolantTempC) -40.0)

;; One-flip payload: IgnitionOn is bit 31, which in Intel numbering is
;; byte 3 bit 7 -> "on".
(define d2 (session-decode db 100 #f (bytes 100 0 0 128 0 0 0 0)))
(check-equal? (hash-ref (hash-ref d2 'signals) 'IgnitionOn) "on")

;; SpeedKph 0|16@1+ (0.01,0): raw 1234 -> 12.34 kph; OdometerKm
;; 16|24@1+ (0.1,0): raw 4567 -> 456.7 km.
(define d3 (session-decode db 202 #f (bytes #xD2 #x04 #xD7 #x11 0 0 0 0)))
(define sig3 (hash-ref d3 'signals))
(check-equal? (hash-ref sig3 'SpeedKph) 12.34)
(check-equal? (hash-ref sig3 'OdometerKm) 456.7)

;; Short payload (1 byte) decodes after zero padding.
(define d4 (session-decode db 100 #f (bytes 100)))
(check-equal? (hash-ref (hash-ref d4 'signals) 'EngineSpeed) 25.0)

;; Unknown id: #f, never an error.
(check-false (session-decode db 999 #f (bytes 1 2 3)))
;; Extended flag is part of the namespace.
(check-false (session-decode db 100 #t (bytes 100 0)))

;; ---- parse failure surfaces as exn:fail ----------------------------------------

(check-exn exn:fail?
           (lambda () (load-dbc-text "bad" "THIS IS NOT A DBC")))

;; ---- burst stress fixture (first-verification slice) ---------------------------
;; examples/stress.dbc is the measurement database for the WebView burst
;; gate: 40 messages at a 5 ms GenMsgCycleTime (~8 000 msg/s). The anchors
;; pin its validity so the fixture cannot rot silently: 40 messages, 40
;; cycle times, all 5 ms, and the derived schedule carries one 5 ms spec
;; per message id.

(define-runtime-path stress-dbc "../../examples/stress.dbc")

(define sdb (load-dbc-bytes "stress.dbc" (file->bytes stress-dbc)))
(define ssummary (session-summary sdb))
(check-equal? (hash-ref ssummary 'loaded) #t)
(check-equal? (hash-ref ssummary 'name) "stress.dbc")
(check-equal? (hash-ref ssummary 'messages) 40)
(check-equal? (hash-ref ssummary 'signals) 40)
(check-equal? (hash-ref ssummary 'cycleTimes) 40)

(define stimes (session-cycle-times sdb))
(check-true (andmap (lambda (ms) (= ms 5))
                    (hash-values stimes)))

(define ssched (dbc-schedule sdb))
(check-equal? (length (schedule-specs ssched)) 40)
(check-true (andmap (lambda (s) (= (spec-period-ms s) 5))
                    (schedule-specs ssched)))
;; The tick face pins the arithmetic: 40 specs x 200 emissions in 1 s of
;; virtual time (5 ms period, first tick after one period).
(check-equal? (length (schedule-events ssched 1000)) 8000)
