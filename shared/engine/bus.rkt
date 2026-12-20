#lang racket/base

;; The virtual bus: a bounded latest-wins ring of frames with a global
;; sequence, cursor-based polling and observable overflow. Overflow drops
;; the OLDEST retained frame (CAN is latest-wins — the same semantics as
;; the family SocketCAN transport's receive queue), and every drop is
;; counted, never silent.
;;
;; Determinism split (why the generator has two faces):
;;   - (schedule-events schedule until-ms) is a pure function over a
;;     virtual timeline — no threads, no clocks. Tests, CI and the CLI
;;     consume this face; it is the contract.
;;   - vbus-start! wraps the same schedule in one wall-clock thread per
;;     spec for the live workbench. One generator, two clocks.

(require racket/list
         "frame.rkt")

(provide make-schedule
         schedule
         schedule?
         schedule-specs
         spec
         spec?
         spec-id
         spec-extended?
         spec-period-ms
         spec-dlc
         spec-name
         default-schedule
         schedule-events
         spec-payload
         schedule-describe
         make-vbus
         vbus?
         vbus-push!
         vbus-poll
         vbus-latest
         vbus-clear!
         vbus-stats
         vbus-counts
         vbus-oldest-seq
         vbus-start!
         vbus-play-start!
         vbus-register-thread!
         vbus-stop!
         vbus-started-at
         vbus-running?)

;; ---- schedule ----------------------------------------------------------------

;; One periodic message: id, 11/29-bit flag, period in ms, payload kind
;; and dlc. kind 'counter fills the first four bytes with the emission
;; count (little-endian, visibly alive and reproducible); 'const sends a
;; fixed 0xA5 pattern. name is the trace label (DBC message name when
;; the schedule came from a database).
(struct spec (id extended? period-ms kind dlc name) #:transparent)

(struct schedule (specs) #:transparent)

(define (make-schedule specs) (schedule specs))

;; The built-in demo traffic (used when no DBC is loaded).
(define default-schedule
  (schedule
   (list (spec 100 #f 100 'counter 8 "EngineState")
         (spec 202 #f 50 'counter 8 "VehicleSpeed")
         (spec 513 #f 200 'const 8 "DoorStatus"))))

;; Emissions of one spec on [0, until-ms]: the first tick lands after one
;; period (a bus that starts silent, then ticks), matching the thread
;; face. Each event is (list ts spec k) with k the emission count.
(define (spec-events s until-ms)
  (let loop ([k 1] [acc '()])
    (define ts (* k (spec-period-ms s)))
    (if (> ts until-ms)
        (reverse acc)
        (loop (add1 k) (cons (list ts s k) acc)))))

;; Pure tick face: every emission the schedule makes, ordered by time
;; (stable — ties keep spec order).
(define (schedule-events schedule until-ms)
  (sort (append* (for/list ([s (in-list (schedule-specs schedule))])
                   (spec-events s until-ms)))
        < #:key car))

(define (spec-payload s k)
  (define dlc (spec-dlc s))
  (case (spec-kind s)
    [(counter)
     (define b (make-bytes dlc 0))
     (for ([i (in-range 0 (min 4 dlc))])
       (bytes-set! b i (bitwise-and (arithmetic-shift k (* -8 i)) #xFF)))
     b]
    [(const) (make-bytes dlc #xA5)]
    [else (make-bytes dlc 0)]))

;; JSON description for the adapters/connect UI. Values must be jsexpr
;; data: kinds are strings (a symbol value would fail bridge encoding —
;; caught by the first-run acceptance run, not the route unit tests).
(define (schedule-describe schedule)
  (for/list ([s (in-list (schedule-specs schedule))])
    (hasheq 'id (spec-id s)
            'ext (spec-extended? s)
            'periodMs (spec-period-ms s)
            'kind (format "~a" (spec-kind s))
            'dlc (spec-dlc s)
            'name (spec-name s))))

;; ---- ring ---------------------------------------------------------------------

(struct vbus (sema vec cap head count next-seq dropped started-at threads custs)
  #:transparent
  #:mutable)

(define (make-vbus #:capacity [capacity 8192])
  (vbus (make-semaphore 1) (make-vector capacity #f) capacity 0 0 1 0 0 '() '()))

;; Seq of the oldest retained frame.
(define (vbus-oldest-seq b)
  (- (vbus-next-seq b) (vbus-count b)))

;; Push one frame; returns its seq. When the ring is full the oldest
;; retained frame is sacrificed and counted.
(define (vbus-push! b id data #:extended? [extended? #f] #:ts [ts 0.0]
                    #:kind [kind 'classic] #:brs [brs #f] #:esi [esi #f]
                    #:ch [ch 0])
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (define seq (vbus-next-seq b))
      (when (= (vbus-count b) (vbus-cap b))
        (set-vbus-head! b (modulo (add1 (vbus-head b)) (vbus-cap b)))
        (set-vbus-count! b (sub1 (vbus-count b)))
        (set-vbus-dropped! b (add1 (vbus-dropped b))))
      (define idx (modulo (+ (vbus-head b) (vbus-count b)) (vbus-cap b)))
      (vector-set! (vbus-vec b) idx
                   (frame seq id extended? (bytes-length data) data ts
                          kind brs esi ch))
      (set-vbus-count! b (add1 (vbus-count b)))
      (set-vbus-next-seq! b (add1 seq))
      seq)))

;; Frames with seq > cursor, oldest first, at most limit. Returns
;; (frames next-cursor skipped): skipped > 0 means the ring passed the
;; client by (frames older than the oldest retained are gone; the client
;; resumes from the oldest retained frame).
(define (vbus-poll b cursor [limit 500])
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (define oldest (vbus-oldest-seq b))
      (define next (vbus-next-seq b))
      (cond
        [(>= (add1 cursor) next) (values '() cursor 0)]
        [else
         (define start (max (add1 cursor) oldest))
         (define skipped (max 0 (- start (add1 cursor))))
         (define end (min next (+ start limit)))
         (define frames
           (for/list ([seq (in-range start end)])
             (vector-ref (vbus-vec b)
                         (modulo (+ (vbus-head b) (- seq oldest)) (vbus-cap b)))))
         (values frames (sub1 end) skipped)]))))

;; Reset the ring and the sequence (the UI resets its cursor with the
;; trace/clear route in the same breath).
;; The newest retained frame per distinct (ch, id, extended?) within
;; the last `scan` entries — the signals face reads the live value of
;; every message without a cursor. Scanning stops early once every
;; distinct id in the window has been seen.
(define (vbus-latest b [scan 512])
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (define count (vbus-count b))
      (define n (min scan count))
      (define seen (make-hash))
      (define out '())
      (for ([i (in-range 0 n)])
        (define idx (modulo (+ (vbus-head b) (- count 1 i)) (vbus-cap b)))
        (define f (vector-ref (vbus-vec b) idx))
        (define key (list (frame-ch f) (frame-id f) (frame-extended? f)))
        (unless (hash-has-key? seen key)
          (hash-set! seen key #t)
          (set! out (cons f out))))
      out)))

(define (vbus-clear! b)
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (vector-fill! (vbus-vec b) #f)
      (set-vbus-head! b 0)
      (set-vbus-count! b 0)
      (set-vbus-next-seq! b 1)
      (set-vbus-dropped! b 0))))

(define (vbus-stats b)
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (hasheq 'pushed (sub1 (vbus-next-seq b))
              'dropped (vbus-dropped b)
              'held (vbus-count b)
              'capacity (vbus-cap b)
              'oldestSeq (vbus-oldest-seq b)
              'nextSeq (vbus-next-seq b)))))

;; Per-(channel, id) statistics over the newest `scan` retained entries
;; — the statistics face. Returns (values rows total span-ms): rows is
;; an equal-hash of (list ch id extended?) -> (list count bits) where
;; bits is the estimated on-wire size (classic ~47 overhead bits + 8
;; per data byte; FD ~67 + 8 — estimates, the caller says so); total is
;; the frames scanned; span-ms is the covered ts distance (the rate and
;; load denominators).
(define (vbus-counts b [scan 1024])
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (define count (vbus-count b))
      (define n (min scan count))
      (define rows (make-hash))
      (define oldest-ts #f)
      (define newest-ts #f)
      (for ([i (in-range 0 n)])
        (define idx (modulo (+ (vbus-head b) (- count 1 i)) (vbus-cap b)))
        (define f (vector-ref (vbus-vec b) idx))
        (define key (list (frame-ch f) (frame-id f) (frame-extended? f)))
        (define bits
         (+ (if (eq? (frame-kind f) 'fd) 67 47) (* 8 (frame-dlc f))))
        (define row (hash-ref rows key (list 0 0)))
        (hash-set! rows key
                   (list (add1 (first row)) (+ bits (second row))))
        (when (or (not oldest-ts) (< (frame-ts f) oldest-ts))
          (set! oldest-ts (frame-ts f)))
        (when (or (not newest-ts) (> (frame-ts f) newest-ts))
          (set! newest-ts (frame-ts f))))
      (values rows n
              (if (and oldest-ts newest-ts)
                  (max 0 (- newest-ts oldest-ts))
                  0)))))

;; ---- wall-clock face ----------------------------------------------------------

;; Thread lifecycle across API requests: every start creates a dedicated
;; custodian and raises its threads under it; vbus-stop! shuts the
;; custodian down. kill-thread demands the CALLER's custodian solely
;; manage the thread — a later glaze request (each handler runs under its
;; own custodian) cannot satisfy that, so a re-connect over the real
;; bridge raised and leaked the previous generators pushing into the
;; ring forever (the three-view acceptance run caught it; in-process
;; tests share one custodian and could not). custodian-shutdown-all
;; terminates from any context.
;;
;; Register an externally-managed source thread (a transport reader, e.g.
;; the SocketCAN loop) together with the custodian that owns it: vbus-stop!
;; reaps it exactly like the built-in generators, and vbus-running? reports
;; the bus as live while it runs.
(define (vbus-register-thread! b thd [cust #f])
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (set-vbus-threads! b (cons thd (vbus-threads b)))
      (when cust (set-vbus-custs! b (cons cust (vbus-custs b)))))))

;; One thread per spec; the first tick lands one period after start.
;; Restartable: vbus-start! stops any running generators first.
;; #:preserve-clock? keeps the relative clock counting across a restart
;; while the bus is already running (the restbus toggle semantics: the
;; trace's time column stays monotone when the schedule changes).
;; #:payload-hook overrides payload generation PER EMISSION: the hook
;; (spec k -> bytes) is consulted live on every tick, so shaping state
;; changes take effect without restarting anything (the restbus
;; waveform face). #f answers fall back to spec-payload.
;; #:ch is the channel every generated frame is tagged with (the
;; multichannel connect face runs the schedule on the first virtual
;; channel; 0 is the single-channel default).
(define (vbus-start! b schedule #:preserve-clock? [preserve-clock? #f]
                     #:payload-hook [hook #f] #:ch [ch 0])
  (define was-running (vbus-running? b))
  (vbus-stop! b)
  (define started
    (if (and preserve-clock? was-running)
        (vbus-started-at b)
        (current-inexact-milliseconds)))
  (call-with-semaphore (vbus-sema b)
    (lambda () (set-vbus-started-at! b started)))
  (define (payload-for s k)
    (or (and hook (hook s k)) (spec-payload s k)))
  (define cust (make-custodian))
  (define threads
    (parameterize ([current-custodian cust])
      (for/list ([s (in-list (schedule-specs schedule))])
        (thread
         (lambda ()
           (let loop ([k 1])
             (define due (+ started (* k (spec-period-ms s))))
             (define now (current-inexact-milliseconds))
             (when (< now due) (sleep (/ (- due now) 1000.0)))
             (vbus-push! b (spec-id s) (payload-for s k)
                         #:extended? (spec-extended? s)
                         #:ts (- (current-inexact-milliseconds) started)
                         #:ch ch)
             (loop (add1 k))))))))
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (set-vbus-threads! b threads)
      (set-vbus-custs! b (list cust))))
  threads)

;; Replay wall face: one thread walking a recorded frame sequence,
;; sleeping to each frame's recorded ts (re-based to the first frame, so
;; a log plays back from its first frame with its original inter-frame
;; timing). The recorded ts rides through unchanged. Same lifecycle as
;; the generators: restartable, and vbus-stop! reaps the thread.
(define (vbus-play-start! b frames)
  (vbus-stop! b)
  (define cust (make-custodian))
  (define threads
    (if (null? frames)
        '()
        (let ([base (frame-ts (first frames))])
          (parameterize ([current-custodian cust])
            (list
             (thread
              (lambda ()
                (define started (current-inexact-milliseconds))
                (for ([f (in-list frames)])
                  (define due (+ started (- (frame-ts f) base)))
                  (define now (current-inexact-milliseconds))
                  (when (< now due) (sleep (/ (- due now) 1000.0)))
                  (vbus-push! b (frame-id f) (frame-data f)
                              #:extended? (frame-extended? f)
                              #:ts (frame-ts f)
                              #:kind (frame-kind f)
                              #:brs (frame-brs f)
                              #:esi (frame-esi f)
                              #:ch (frame-ch f))))))))))
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (set-vbus-threads! b threads)
      (set-vbus-custs! b (if (null? threads) '() (list cust)))))
  threads)

(define (vbus-stop! b)
  (call-with-semaphore (vbus-sema b)
    (lambda ()
      (define custs (vbus-custs b))
      (set-vbus-threads! b '())
      (set-vbus-custs! b '())
      (for ([c (in-list custs)]) (custodian-shutdown-all c)))))

(define (vbus-running? b)
  (call-with-semaphore (vbus-sema b)
    (lambda () (pair? (vbus-threads b)))))
