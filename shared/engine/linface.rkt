#lang racket/base

;; The LIN workbench face: a virtual master running an LDF schedule
;; table over its own bounded ring — the same latest-wins cursor and
;; overflow discipline as the CAN ring, on a separate bus (a LIN is not
;; a CAN). Without an LDF the built-in sample schedule runs (family
;; pattern: the sample boots with the app). Real LIN transport (serial
;; TTY) lands with its hardware slice; the ring face stays.

;; One workbench seat, one LIN session at a time: opening again
;; replaces (the same seat rule as the diagnostic console). The
;; session is INDEPENDENT of the CAN bus lifecycle — it owns its ring,
;; so CAN reconnects do not reap it.

(require racket/list
         racket/match
         racket/string
         "lin.rkt"
         "ldf.rkt")

(provide make-lin-session
         lin-session?
         stop-lin-session!
         lin-session-summary
         lin-session-trace
         lin-session-frames
         lin-session-stats
         sample-ldf-bytes)

;; db: the parsed LDF (never #f — the sample fills in); ring: the frame
;; ring; runner: (list custodian thread); checksum-kind: enhanced for
;; LIN 2.x protocol, classic for 1.x; sched-name: the table it runs.
(struct lin-session (db ring runner checksum-kind sched-name) #:transparent)

;; ---- the ring ----------------------------------------------------------------
;; Mirrors the CAN vbus discipline: bounded latest-wins, global seq,
;; cursor polling, visible overflow.

(struct lin-ring (sema vec cap head count next-seq dropped started-at)
  #:transparent #:mutable)

(define (make-lin-ring [cap 2000])
  (lin-ring (make-semaphore 1) (make-vector cap #f) cap 0 0 0 0
            (current-inexact-milliseconds)))

(define (lin-ring-push! r data checksum id checksum-kind)
  (call-with-semaphore
   (lin-ring-sema r)
   (lambda ()
     (define n (lin-ring-next-seq r))
     (define v (lin-ring-vec r))
     (when (= (lin-ring-count r) (lin-ring-cap r))
       (set-lin-ring-dropped! r (add1 (lin-ring-dropped r))))
     (vector-set! v (lin-ring-head r)
                 (lin-frame n id data
                            (- (current-inexact-milliseconds)
                               (lin-ring-started-at r))
                            checksum-kind checksum #t))
     (set-lin-ring-head! r (remainder (add1 (lin-ring-head r))
                                      (lin-ring-cap r)))
     (set-lin-ring-count! r (min (lin-ring-cap r)
                                 (add1 (lin-ring-count r))))
     (set-lin-ring-next-seq! r (add1 n))
     n)))

;; Frames with seq > cursor, oldest first, at most limit. Answers
;; (rows next-cursor skipped) — the same contract as vbus-poll.
(define (lin-ring-poll r cursor [limit 200])
  (call-with-semaphore
   (lin-ring-sema r)
   (lambda ()
     (define next (lin-ring-next-seq r))
     (cond
       [(>= (add1 cursor) next) (values '() cursor 0)]
       [else
        (define oldest (- next (lin-ring-count r)))
        (define start (max (add1 cursor) oldest))
        (define skipped (max 0 (- start (add1 cursor))))
        (define end (min next (+ start limit)))
        (define rows
          (for/list ([seq (in-range start end)])
            (vector-ref (lin-ring-vec r)
                        (remainder seq (lin-ring-cap r)))))
        (values rows (sub1 end) skipped)]))))

(define (lin-ring-stats r)
  (call-with-semaphore
   (lin-ring-sema r)
   (lambda ()
     (hasheq 'count (lin-ring-count r)
             'nextSeq (lin-ring-next-seq r)
             'dropped (lin-ring-dropped r)))))

;; ---- signal packing ------------------------------------------------------------
;; LIN packs signal bits LSB-first at the frame offset — the spec's byte
;; order. Values come from the LDF init fields (a bus at rest IS its
;; init state; the schedule cadence makes it visible).

(define (pack-signal! bytes* value offset size)
  (for ([i (in-range size)])
    (define bit (+ offset i))
    (define idx (quotient bit 8))
    (when (< idx (bytes-length bytes*))
      (define mask (arithmetic-shift 1 (remainder bit 8)))
      (define one? (bitwise-bit-set? value i))
      (bytes-set! bytes* idx
                  (if one?
                      (bitwise-ior (bytes-ref bytes* idx) mask)
                      (bitwise-and (bytes-ref bytes* idx)
                                   (bitwise-not mask)))))))

(define (signal-index db)
  (for/hash ([sig (in-list (ldf-db-signals db))])
    (values (ldf-signal-name sig) sig)))

;; The response data for a frame from the LDF's init values; frames
;; without declared signals answer zeros (the size still rides).
(define (frame-init-data db frame)
  (define idx (signal-index db))
  (define size (max 1 (min 8 (ldf-frame-size frame))))
  (define bs (make-bytes size 0))
  (for ([entry (in-list (ldf-frame-signals frame))])
    (define sig (hash-ref idx (first entry) #f))
    (when sig
      (pack-signal! bs (ldf-signal-init sig) (second entry)
                    (ldf-signal-size sig))))
  bs)

;; ---- the schedule runner ---------------------------------------------------------

(define (protocol->checksum-kind v)
  (if (and (string? v)
           (regexp-match? #px"^[[:space:]]*1[.]" v))
      'classic
      'enhanced))

;; The first schedule table, or a synthetic fallback polling every
;; frame at 100 ms when the LDF declares none (still an honest run: the
;; tables list rides in the summary; an empty table would otherwise be
;; a silent dead bus).
(define (first-schedule db)
  (define scheds (ldf-db-schedules db))
  (if (null? scheds)
      (ldf-schedule "*default*"
                    (for/list ([f (in-list (ldf-db-frames db))])
                      (list (ldf-frame-name f) 100)))
      (first scheds)))

(define (run-schedule! db ring sched kind alive-box)
  (define frames-by-name
    (for/hash ([f (in-list (ldf-db-frames db))])
      (values (ldf-frame-name f) f)))
  (let loop ()
    (when (unbox alive-box)
      (for ([entry (in-list (ldf-schedule-entries sched))])
        (when (unbox alive-box)
          (match-define (list name delay-ms) entry)
          (define frame (hash-ref frames-by-name name #f))
          (when frame
            (define id (ldf-frame-id frame))
            (define pid (lin-id->protected id))
            (define data (bytes->list (frame-init-data db frame)))
            (define checksum (lin-checksum pid data kind))
            (lin-ring-push! ring data checksum id kind))
          (sleep (/ (max 1 delay-ms) 1000.0))))
      (loop))))

(define (make-lin-session [ldf-raw #f])
  ;; read-ldf-bytes answers (values db info); the sample fills #f.
  (define-values (db _info)
    (read-ldf-bytes (or ldf-raw (sample-ldf-bytes))))
  (define ring (make-lin-ring))
  (define sched (first-schedule db))
  (define kind (protocol->checksum-kind (ldf-db-protocol-version db)))
  (define alive-box (box #t))
  (define cust (make-custodian))
  (define thd
    (parameterize ([current-custodian cust])
      (thread (lambda () (run-schedule! db ring sched kind alive-box)))))
  (lin-session db ring (list cust thd alive-box) kind
               (ldf-schedule-name sched)))

(define (stop-lin-session! s)
  (define runner (lin-session-runner s))
  (set-box! (third runner) #f)
  (custodian-shutdown-all (first runner)))

(define (lin-session-summary s)
  (hasheq 'open #t
          'ldf (ldf-summary (lin-session-db s))
          'schedule (lin-session-sched-name s)
          'checksumKind
          (symbol->string (lin-session-checksum-kind s))))

(define (lin-session-stats s)
  (lin-ring-stats (lin-session-ring s)))

;; The raw ring poll — lin-frames, not rows (the decode face's twin of
;; the CAN ring's vbus-poll).
(define (lin-session-frames s cursor [limit 500])
  (define-values (frames next skipped)
    (lin-ring-poll (lin-session-ring s) cursor limit))
  (values frames next skipped))

(define (lin-session-trace s cursor [limit 200])
  (define-values (rows next skipped)
    (lin-ring-poll (lin-session-ring s) cursor limit))
  (values
   (for/list ([f (in-list rows)])
     (hasheq 'seq (lin-frame-seq f)
             'id (lin-frame-id f)
             'protectedId (lin-id->protected (lin-frame-id f))
             'data (bytes->hex (list->bytes (lin-frame-data f)))
             'checksum (lin-frame-checksum f)
             'kind (symbol->string (lin-frame-checksum-kind f))
             'ts (lin-frame-ts f)))
   next skipped))

(define (bytes->hex bs)
  (apply string-append
         (for/list ([b (in-bytes bs)])
           (define s (number->string b 16))
           (if (< (string-length s) 2) (string-append "0" s) s))))

;; ---- the built-in sample ----------------------------------------------------------
;; A tiny but complete motor-seat network: every section we read is
;; exercised (nodes, signals, frames, schedule; a Node_attributes block
;; rides along so the skip counter tells its story too).

(define (sample-ldf-bytes)
  (string->bytes/utf-8
   (string-join
    '("LIN_description_file;"
      "LIN_protocol_version = \"2.1\";"
      "LIN_language_version = \"2.1\";"
      "LIN_speed = 19200;"
      ""
      "Nodes {"
      "  Master: CEM, 0.1, 32 ;"
      "  Slaves: Motor, Switch ;"
      "}"
      ""
      "Signals {"
      "  MotorPos: 10, 0, Motor, CEM ;"
      "  MotorControl: 8, 0, CEM, Motor ;"
      "  SwitchState: 1, 0, Switch, CEM ;"
      "}"
      ""
      "Frames {"
      "  MotorControl: 20, CEM, 3 { MotorControl, 0 ; }"
      "  MotorPos: 16, Motor, 3 { MotorPos, 0 ; }"
      "  SwitchState: 17, Switch, 1 { SwitchState, 0 ; }"
      "}"
      ""
      "Node_attributes {"
      "  Motor { protocol_version = \"2.1\"; }"
      "}"
      ""
      "Schedule_tables {"
      "  MotorScheduler {"
      "    MotorControl delay 100 ms ;"
      "    MotorPos delay 100 ms ;"
      "    SwitchState delay 50 ms ;"
      "  }"
      "}")
    "\n")))
