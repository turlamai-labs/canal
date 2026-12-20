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
         "log.rkt"
         "socketcan.rkt"
         "updater.rkt")

(provide api
         canal-app-id
         app-version
         session-schedule
         load-sample-dbc
         ;; read face for acceptance scripts (verify.rkt): the live session
         current
         (struct-out session)
         ;; route procedures — the MCP server drives the same faces the GUI
         ;; drives (one engine, one truth; agents never get a parallel API)
         bus-connect-iface
         bus-stop
         bus-interfaces
         bus-send
         bus-send-fd
         bus-send-seq
         seq-stop
         trace-poll
         trace-stats
         trace-clear
         trace-decode
         trace-encode
         signals-live
         restbus-state
         restbus-toggle
         restbus-shape
         log-record-start
         log-record-stop
         log-state
         replay-start
         dbc-load-sample
         dbc-open-path
         dbc-state)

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

;; ---- recorder --------------------------------------------------------------
;; Recording is a cursor-consumer over the same ring the trace polls —
;; the ring stays the single source of truth. If it outruns the recorder,
;; the gap lands in the log as a counted marker (never silent). One drain
;; thread owns the writer; stopping sets a flag and waits, so the footer
;; (the format's integrity claim) is always written. A log left behind by
;; a crash has no footer and the reader refuses it — honest truncation.

(struct recorder (path writer [thread #:mutable] stop? [cursor #:mutable] result)
  #:transparent)

(define recorder-box (box #f))
(define recorder-lock (make-semaphore 1))

(define (recorder-drain! bus rec)
  (dynamic-wind
    void
    (lambda ()
      (let loop ()
        (unless (unbox (recorder-stop? rec))
          (define writer (recorder-writer rec))
          (define-values (frames next skipped)
            (vbus-poll bus (recorder-cursor rec) 4096))
          (when (positive? skipped) (log-write-gap! writer skipped))
          (for ([f (in-list frames)]) (log-write-frame! writer f))
          (set-recorder-cursor! rec next)
          (sleep 0.10)
          (loop))))
    (lambda ()
      (set-box! (recorder-result rec)
                (close-log-writer! (recorder-writer rec))))))

;; Stop the active recorder, if any; returns its final stats or #f.
;; Callers that reset the bus sequence (connect, clear, replay) must run
;; this first — a cursor past a reset sequence would record nothing.
(define (stop-recorder-if-active!)
  (call-with-semaphore recorder-lock
    (lambda ()
      (define rec (unbox recorder-box))
      (and rec
           (begin
             (set-box! (recorder-stop? rec) #t)
             (thread-wait (recorder-thread rec))
             (set-box! recorder-box #f)
             (unbox (recorder-result rec)))))))

;; The connected interface of the live session: "virtual" or a row id
;; ("socketcan:can0"). The adapters face reports honest per-row state.
(define current-interface-box (box "virtual"))

;; The connected SocketCAN transport's fd (the P2 stimulus write path
;; shares the reader's socket). #f on virtual or when stopped: every
;; stop/connect face closes it explicitly — custodian termination
;; never runs the reader's close tail.
(define socketcan-fd-box (box #f))

;; What drives the live ring right now: 'virtual (generators — the
;; restbus face applies), 'socketcan (external traffic), 'replay (log
;; playback) or 'idle. Restbus toggles restart generators ONLY on the
;; virtual face; anywhere else a toggle is state for the next connect.
(define bus-mode-box (box 'idle))

;; Muted scheduled messages: (cons id extended?) -> #t, equal-based
;; (cons keys must hash by content — the P1 seed caught an eq-hash
;; missing every lookup). Fresh-connect semantics reset the set.
(define restbus-muted-box (box (hash)))

;; The restbus schedule: the session schedule minus the muted messages.
(define (filtered-schedule sess)
  (define muted (unbox restbus-muted-box))
  (define sched (session-schedule sess))
  (if (zero? (hash-count muted))
      sched
      (schedule
       (for/list ([sp (in-list (schedule-specs sched))]
                  #:when (not (hash-ref muted
                                         (cons (spec-id sp) (spec-extended? sp))
                                         #f)))
         sp))))

;; ---- waveform shaping (the restbus value face) ---------------------------
;; Per-message shape descriptors: (cons id extended?) -> (list kind offset
;; amplitude ticks). The payload hook is consulted LIVE on every emission
;; (no restart, no clock jump — a shape change answers at the next tick),
;; and a shaped value lands in the counter's byte lane (first 4 bytes,
;; little endian) so DBC signals over those bytes see the waveform.
;; Removing the descriptor returns the message to the counter default.
(define restbus-shape-box (box (hash)))

;; 2π without requiring racket/math (racket/base carries acos).
(define shape-two-pi (* 2 (acos -1.0)))

(define (shape-value desc k)
  (define kind (first desc))
  (define offset (second desc))
  (define amplitude (third desc))
  (define ticks (fourth desc))
  (case kind
    [(sine)
     (inexact->exact (round (+ offset (* amplitude (sin (* shape-two-pi (/ k ticks)))))))]
    [(ramp)
     (+ offset (inexact->exact (round (* amplitude (/ (modulo (sub1 k) ticks) ticks)))))]
    [(square)
     (+ offset (if (even? (quotient (sub1 k) ticks)) amplitude 0))]
    [(const) offset]
    [else k]))

(define (shape-payload desc k dlc)
  (define b (make-bytes dlc 0))
  (define v (shape-value desc k))
  (for ([i (in-range 0 (min 4 dlc))])
    (bytes-set! b i (bitwise-and (arithmetic-shift v (* -8 i)) #xFF)))
  b)

;; The hook every virtual generator runs under; a #f answer inside
;; vbus-start! falls back to spec-payload (counter/const).
(define (restbus-payload-hook sp k)
  (define desc (hash-ref (unbox restbus-shape-box)
                         (cons (spec-id sp) (spec-extended? sp)) #f))
  (or (and desc (shape-payload desc k (spec-dlc sp)))
      (spec-payload sp k)))

;; ---- sequence stimulus ----------------------------------------------------
;; One sequence sender at a time: a registered thread walking the entries
;; (sleep the delay, then push or write), so bus/stop reaps it exactly
;; like the generators and a new sequence replaces the running one.
(define seq-box (box #f))   ; (list custodian thd) or #f

(define (stop-seq-if-active!)
  (define cur (unbox seq-box))
  (when cur
    (custodian-shutdown-all (first cur))
    (set-box! seq-box #f)))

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

  ;; The adapter face: virtual (always) plus one honest row per CAN
  ;; interface the machine actually has — SocketCAN names only exist on
  ;; Linux; other platforms never see phantom rows.
  [(POST "api/bus/interfaces" #:returns GValue)
   (bus-interfaces [lang GString "en"])
   (let ([l (norm-lang lang)])
     (define bus (session-bus (current)))
     (define running (vbus-running? bus))
     (define current-iface (unbox current-interface-box))
     (define (row id kind label)
       (hasheq 'id id
               'kind kind
               'label label
               'connected (and running (equal? id current-iface) #t)))
     (hasheq 'ok #t
            'interfaces
            (cons (row "virtual" "virtual" (s l 'bus-virtual-label))
                  (for/list ([ifname (in-list (can-interfaces))])
                    (row (string-append "socketcan:" ifname)
                         "socketcan"
                         (format (s l 'bus-socketcan-label) ifname))))))]

  ;; Connect the bus with an explicit adapter row id (the evolution of
  ;; bus/connect: GLZ1 freezes existing command signatures, so the
  ;; interface parameter rides its own appended command). "virtual"
  ;; connects the synthetic bus; a SocketCAN row id connects the real
  ;; Linux interface — same ring, same cursor, same overflow accounting
  ;; on both.
  [(POST "api/bus/connect-iface" #:returns GValue)
   (bus-connect-iface [lang GString "en"] [interface GString "virtual"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       ;; NB: the local is `sess` — a local `s` would shadow the i18n
       ;; accessor used below (caught by the route test).
       (define sess (current))
       (define bus (session-bus sess))
       ;; Fresh session semantics: the ring (and its sequence) resets so
       ;; the trace starts from the connection, not before it. The
       ;; recorder must end first — its cursor belongs to the old
       ;; sequence (the response says whether that happened).
       (define rec-stats (stop-recorder-if-active!))
       (vbus-stop! bus)
       (socketcan-close-open! socketcan-fd-box)
       (vbus-clear! bus)
       (cond
         [(or (equal? interface "") (equal? interface "virtual"))
          (set-box! current-interface-box "virtual")
          (set-box! bus-mode-box 'virtual)
          (set-box! restbus-muted-box (hash))
          (set-box! restbus-shape-box (hash))
          (define sched (session-schedule sess))
          (vbus-start! bus sched #:payload-hook restbus-payload-hook)
          (hasheq 'ok #t
                  'running #t
                  'cleared #t
                  'recording-stopped (and rec-stats #t)
                  'interface "virtual"
                  'schedule (schedule-describe sched)
                  'phrase (s l 'phrase-connected)
                  'stats (vbus-stats bus))]
         [(regexp-match? #rx"^socketcan:" interface)
          (define ifname (substring interface (string-length "socketcan:")))
          (with-handlers
              ([exn:fail?
                (lambda (e) (raise-canal-error 'err-iface #:detail (exn-message e)))])
            (socketcan-start! bus ifname #:fd-box socketcan-fd-box))
          (set-box! current-interface-box interface)
          (set-box! bus-mode-box 'socketcan)
          (set-box! restbus-muted-box (hash))
          (set-box! restbus-shape-box (hash))
          (hasheq 'ok #t
                  'running #t
                  'cleared #t
                  'recording-stopped (and rec-stats #t)
                  'interface interface
                  'schedule '()
                  'phrase (format (s l 'phrase-connected-iface) ifname)
                  'stats (vbus-stats bus))]
         [else (raise-canal-error 'err-iface
                                  #:detail (format "unknown interface: ~a"
                                                   interface))])))]

  ;; The original virtual connect — unchanged signature (GLZ1 freezes it;
  ;; the bootstrap query and every existing caller keep this face).
  [(POST "api/bus/connect" #:returns GValue)
   (bus-connect [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define sess (current))
       (define sched (session-schedule sess))
       (define bus (session-bus sess))
       (define rec-stats (stop-recorder-if-active!))
       (set-box! current-interface-box "virtual")
       (set-box! bus-mode-box 'virtual)
       (set-box! restbus-muted-box (hash))
       (set-box! restbus-shape-box (hash))
       (socketcan-close-open! socketcan-fd-box)
       (vbus-clear! bus)
       (vbus-start! bus sched #:payload-hook restbus-payload-hook)
       (hasheq 'ok #t
               'running #t
               'cleared #t
               'recording-stopped (and rec-stats #t)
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
       (socketcan-close-open! socketcan-fd-box)
       (set-box! bus-mode-box 'idle)
       (hasheq 'ok #t
               'running (vbus-running? bus)
               'phrase (s l 'phrase-stopped)
               'stats (vbus-stats bus))))]

  ;; ---- stimulus (the P2 write path) -----------------------------------
  ;; Send one frame. On the virtual bus it lands in the ring — trace,
  ;; signals and the recorder all see it, on the same relative clock as
  ;; the generators. On a SocketCAN session it is written to the wire
  ;; through the transport's own fd: every other socket on the
  ;; interface receives it; the sender does not receive its own frame
  ;; (CAN_RAW default — the trace shows what the bus delivers to us,
  ;; and what we send is not that).
  [(POST "api/bus/send" #:returns GValue)
   (bus-send [id GInt64] [ext GInt64 0] [data GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define bus (session-bus (current)))
       (unless (vbus-running? bus) (raise-canal-error 'err-not-running))
       (define extended? (> ext 0))
       (when (> id (if extended? #x1FFFFFFF #x7FF))
         (raise-canal-error 'err-bad-id))
       (define payload (hex->bytes data))
       (unless payload (raise-canal-error 'err-bad-hex))
       (when (> (bytes-length payload) 8)
         (raise-canal-error 'err-bad-dlc))
       (cond
         [(and (regexp-match? #rx"^socketcan:" (unbox current-interface-box))
               (unbox socketcan-fd-box))
          (socketcan-send! (unbox socketcan-fd-box) id payload
                           #:extended? extended?)]
         [else
          (vbus-push! bus id payload
                      #:extended? extended?
                      #:ts (- (current-inexact-milliseconds)
                              (vbus-started-at bus)))])
       (hasheq 'ok #t
               'id id 'ext extended?
               'dlc (bytes-length payload)
               'phrase (format (s l 'phrase-sent)
                               (format "0x~x" id)
                               (bytes-length payload)))))]

  ;; ---- FD stimulus --------------------------------------------------------
  ;; Send one CAN FD frame (GLZ1 freezes bus/send, so FD rides its own
  ;; appended command): up to 64 data bytes with BRS/ESI flags. Virtual:
  ;; lands in the ring with kind 'fd — trace, signals and the recorder
  ;; all consume it; SocketCAN: written through the transport fd in the
  ;; canfd_frame layout the socket speaks. brs defaults ON — the common
  ;; FD case switches to the fast data phase; callers say 0 to keep the
  ;; arbitration bitrate for the payload.
  [(POST "api/bus/send-fd" #:returns GValue)
   (bus-send-fd [id GInt64] [ext GInt64 0] [data GString ""]
                [brs GInt64 1] [esi GInt64 0] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define bus (session-bus (current)))
       (unless (vbus-running? bus) (raise-canal-error 'err-not-running))
       (define extended? (> ext 0))
       (when (> id (if extended? #x1FFFFFFF #x7FF))
         (raise-canal-error 'err-bad-id))
       (define payload (hex->bytes data))
       (unless payload (raise-canal-error 'err-bad-hex))
       (when (> (bytes-length payload) 64)
         (raise-canal-error 'err-bad-dlc-fd))
       (cond
         [(and (regexp-match? #rx"^socketcan:" (unbox current-interface-box))
               (unbox socketcan-fd-box))
          (socketcan-send! (unbox socketcan-fd-box) id payload
                           #:extended? extended? #:fd? #t
                           #:brs (> brs 0) #:esi (> esi 0))]
         [else
          (vbus-push! bus id payload
                      #:extended? extended?
                      #:ts (- (current-inexact-milliseconds)
                              (vbus-started-at bus))
                      #:kind 'fd
                      #:brs (> brs 0)
                      #:esi (> esi 0))])
       (hasheq 'ok #t
               'id id 'ext extended?
               'dlc (bytes-length payload)
               'fd #t
               'brs (> brs 0) 'esi (> esi 0)
               'phrase (format (s l 'phrase-sent)
                               (format "0x~x" id)
                               (bytes-length payload)))))]

  ;; ---- restbus (the P2 simulate face) ---------------------------------
  ;; The generator schedule as a per-message control surface: every
  ;; scheduled message with its period, state and — with a database —
  ;; its signal names (the encode form's field list). `driving` says
  ;; what owns the live ring right now; restbus applies to the virtual
  ;; face, and the UI says so honestly on the others.
  [(POST "api/restbus/state" #:returns GValue)
   (restbus-state [lang GString "en"])
   (let ()
     (define sess (current))
     (define bus (session-bus sess))
     (define muted (unbox restbus-muted-box))
     (define db (session-dbc sess))
     (hasheq 'ok #t
             'running (vbus-running? bus)
             'driving (format "~a" (unbox bus-mode-box))
             'dbc (and db #t)
             'messages
             (for/list ([sp (in-list (schedule-specs (session-schedule sess)))])
               (hasheq 'id (spec-id sp)
                       'ext (spec-extended? sp)
                       'periodMs (spec-period-ms sp)
                       'dlc (spec-dlc sp)
                       'name (spec-name sp)
                       'on (not (hash-ref muted
                                           (cons (spec-id sp) (spec-extended? sp))
                                           #f))
                       'shape (let ([desc (hash-ref (unbox restbus-shape-box)
                                                    (cons (spec-id sp)
                                                          (spec-extended? sp))
                                                    #f)])
                                (if desc (format "~a" (first desc)) "counter"))
                       'signals (if db
                                    (session-signal-names db (spec-id sp)
                                                           (spec-extended? sp))
                                    '())))))]

  ;; Mute or resume one scheduled message. On the virtual face the
  ;; generators restart with the survivors under a preserved clock —
  ;; the ring, cursor and sequence stay untouched, only the muted id
  ;; goes quiet; on any other driving face (socketcan, replay, idle) it
  ;; is state-only, applied at the next virtual connect.
  [(POST "api/restbus/toggle" #:returns GValue)
   (restbus-toggle [id GInt64] [ext GInt64 0] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define sess (current))
       (define bus (session-bus sess))
       (define extended? (> ext 0))
       (define key (cons id extended?))
       (define muted? (hash-ref (unbox restbus-muted-box) key #f))
       (set-box! restbus-muted-box
                 (if muted?
                     (hash-remove (unbox restbus-muted-box) key)
                     (hash-set (unbox restbus-muted-box) key #t)))
       (when (eq? (unbox bus-mode-box) 'virtual)
         (vbus-start! bus (filtered-schedule sess) #:preserve-clock? #t
                      #:payload-hook restbus-payload-hook))
       (define name
         (or (for/first ([sp (in-list (schedule-specs (session-schedule sess)))]
                         #:when (and (= (spec-id sp) id)
                                     (eq? (spec-extended? sp) extended?)))
               (spec-name sp))
             (format "0x~x" id)))
       (hasheq 'ok #t
               'id id 'ext extended?
               'on muted?   ; the flipped state: was muted -> now sending
               'driving (format "~a" (unbox bus-mode-box))
               'running (vbus-running? bus)
               'phrase (format (s l 'phrase-restbus-toggled)
                               name
                               (s l (if muted? 'rb-on 'rb-off))))))]

  ;; Shape one message's values: counter (the honest default), const,
  ;; sine, ramp or square. The hook answers LIVE on the next emission —
  ;; no restart, no clock jump; the value lands in the counter's byte
  ;; lane so signals over those bytes see the waveform. `counter`
  ;; removes the descriptor entirely.
  [(POST "api/restbus/shape" #:returns GValue)
   (restbus-shape [id GInt64] [ext GInt64 0] [kind GString "counter"]
                  [offset GInt64 0] [amplitude GInt64 100]
                  [ticks GInt64 20] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define sess (current))
       (define extended? (> ext 0))
       (define key (cons id extended?))
       (define shaped
         (cond
           [(equal? kind "sine") 'sine]
           [(equal? kind "ramp") 'ramp]
           [(equal? kind "square") 'square]
           [(equal? kind "const") 'const]
           [(equal? kind "counter") 'counter]
           [else (raise-canal-error 'err-bad-shape)]))
       (cond
         [(eq? shaped 'counter)
          (set-box! restbus-shape-box
                    (hash-remove (unbox restbus-shape-box) key))]
         [else
          (unless (> ticks 0) (raise-canal-error 'err-bad-shape))
          (set-box! restbus-shape-box
                    (hash-set (unbox restbus-shape-box) key
                              (list shaped offset amplitude ticks)))])
       (define name
         (or (for/first ([sp (in-list (schedule-specs (session-schedule sess)))]
                         #:when (and (= (spec-id sp) id)
                                     (eq? (spec-extended? sp) extended?)))
               (spec-name sp))
             (format "0x~x" id)))
       (hasheq 'ok #t
               'id id 'ext extended?
               'shape (if (eq? shaped 'counter) "counter" kind)
               'offset offset 'amplitude amplitude 'ticks ticks
               'phrase (format (s l 'phrase-shaped)
                               name
                               (if (eq? shaped 'counter)
                                   (s l 'shape-counter)
                                   kind)))))]

  ;; ---- sequence stimulus --------------------------------------------------
  ;; Send a frame sequence (the scripted stimulus face): entries of
  ;; {id, ext, data, delayMs, fd?, brs?} walked by one registered thread
  ;; — sleep the delay, then push (virtual) or write (socketcan). A new
  ;; sequence replaces the running one; bus/stop reaps it like any
  ;; generator. Validated all-or-nothing: a bad entry sends nothing.
  [(POST "api/bus/send-seq" #:returns GValue)
   (bus-send-seq [seq GValue] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define bus (session-bus (current)))
       (unless (vbus-running? bus) (raise-canal-error 'err-not-running))
       (unless (and (list? seq) (pair? seq))
         (raise-canal-error 'err-bad-seq))
       (define entries
         (for/list ([e (in-list seq)])
           (unless (hash? e) (raise-canal-error 'err-bad-seq))
           (define id (hash-ref e 'id #f))
           (define ext (hash-ref e 'ext 0))
           (define data (hash-ref e 'data ""))
           (define delay (hash-ref e 'delayMs 0))
           (define fd? (and (hash-ref e 'fd #f) #t))
           (define brs? (and (hash-ref e 'brs #f) #t))
           (unless (exact-integer? id) (raise-canal-error 'err-bad-seq))
           (define extended? (> ext 0))
           (when (> id (if extended? #x1FFFFFFF #x7FF))
             (raise-canal-error 'err-bad-id))
           (unless (and (exact-integer? delay) (>= delay 0))
             (raise-canal-error 'err-bad-seq))
           (define payload (hex->bytes data))
           (unless payload (raise-canal-error 'err-bad-hex))
           (when (> (bytes-length payload) (if fd? 64 8))
             (raise-canal-error (if fd? 'err-bad-dlc-fd 'err-bad-dlc)))
           (list id extended? payload (exact->inexact (/ delay 1000.0))
                 fd? brs?)))
       (stop-seq-if-active!)
       (define fd-at-start (unbox socketcan-fd-box))
       (define socketcan-at-start
         (and (regexp-match? #rx"^socketcan:" (unbox current-interface-box))
              fd-at-start))
       (define cust (make-custodian))
       (define thd
         (parameterize ([current-custodian cust])
           (thread
            (lambda ()
              (for ([e (in-list entries)])
                (define id (first e))
                (define extended? (second e))
                (define payload (third e))
                (define delay (fourth e))
                (define fd? (fifth e))
                (define brs? (sixth e))
                (sleep delay)
                (if socketcan-at-start
                    (socketcan-send! fd-at-start id payload
                                     #:extended? extended? #:fd? fd?
                                     #:brs brs?)
                    (vbus-push! bus id payload
                                #:extended? extended?
                                #:ts (- (current-inexact-milliseconds)
                                        (vbus-started-at bus))
                                #:kind (if fd? 'fd 'classic)
                                #:brs (and fd? brs?))))))))
       (vbus-register-thread! bus thd cust)
       (set-box! seq-box (list cust thd))
       (hasheq 'ok #t
               'count (length entries)
               'running #t
               'phrase (format (s l 'phrase-seq-started)
                               (length entries)))))]

  [(POST "api/seq/stop" #:returns GValue)
   (seq-stop [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define was-running (and (unbox seq-box) #t))
       (stop-seq-if-active!)
       (hasheq 'ok #t
               'running #f
               'was-running was-running
               'phrase (s l 'phrase-seq-stopped))))]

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
       ;; A cleared ring restarts the sequence; the recorder ends with
       ;; the old one (the response says whether that happened).
       (define rec-stats (stop-recorder-if-active!))
       (vbus-clear! (session-bus (current)))
       (hasheq 'ok #t
               'recording-stopped (and rec-stats #t)
               'phrase (s l 'phrase-cleared))))]

  ;; Per-message rates and an estimated bus load at the declared
  ;; bitrate — a load ESTIMATE, said as one: frame overhead ~47/67
  ;; bits + 8 per data byte, no bit-stuffing model. Counted over the
  ;; newest 1024 retained frames (the ring is the truth).
  [(POST "api/trace/stats" #:returns GValue)
   (trace-stats [bitrate GInt64 500000] [lang GString "en"])
   (let ()
     (define sess (current))
     (define bus (session-bus sess))
     (define-values (rows total span-ms) (vbus-counts bus))
     (define span-s (/ (max span-ms 1) 1000.0))
     (define total-bits (for/sum ([(k v) (in-hash rows)]) (second v)))
     (define load
       (if (> bitrate 0) (* 100.0 (/ (/ total-bits span-s) bitrate)) 0.0))
     (define names
       (for/hash ([sp (in-list (schedule-specs (session-schedule sess)))])
         (values (cons (spec-id sp) (spec-extended? sp)) (spec-name sp))))
     (hasheq 'ok #t
             'bitrate bitrate
             'windowMs (inexact->exact (round span-ms))
             'frames total
             'framesPerSecond (/ total span-s)
             'loadPercent load
             'ids (for/list ([(k v) (in-hash rows)])
                    (hasheq 'id (car k)
                            'ext (cdr k)
                            'name (hash-ref names k #f)
                            'count (first v)
                            'perSecond (/ (first v) span-s)
                            'bitsPerSecond (/ (second v) span-s)))))]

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

  ;; The explicit-path DBC face — the agent/CLI/MCP twin of dbc/open
  ;; (no dialog; a bad path or bad text answers the stable key).
  [(POST "api/dbc/open-path" #:returns GValue)
   (dbc-open-path [path GString] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (unless (and (positive? (string-length path)) (file-exists? path))
         (raise-canal-error 'err-dbc-path #:detail path))
       (define data
         (with-handlers ([exn:fail? (lambda (e) (raise-canal-error 'err-dbc-parse #:detail (exn-message e)))])
           (file->bytes path)))
       (define db
         (with-handlers ([exn:fail? (lambda (e) (raise-canal-error 'err-dbc-parse #:detail (exn-message e)))])
           (load-dbc-bytes (path->string (file-name-from-path path)) data)))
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

  ;; ---- record ---------------------------------------------------------

  ;; Start recording the bus to a log. An empty `path` opens the desktop
  ;; save dialog; an explicit path is the agent/CLI face (no dialog).
  ;; Recording is restartable and starts from NOW: the cursor joins the
  ;; bus at its current sequence, so the log holds only future frames.
  [(POST "api/log/record-start" #:returns GValue)
   (log-record-start [path GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (stop-recorder-if-active!)
       (define dest
         (if (positive? (string-length path))
             path
             (begin
               (unless (dialog-supported?) (raise-canal-error 'err-no-dialog))
               (save-file-dialog #:title (s l 'dialog-save-log)
                                 #:default-name "canal.log"
                                 #:filters (list (list (s l 'filter-log) "*.log"))))))
       (cond
         [(not dest) (hasheq 'ok #t 'cancelled #t)]
         [else
          (define sess (current))
          (define bus (session-bus sess))
          (define db (session-dbc sess))
          (define writer
            (open-log-writer (string->path dest)
                              #:dbc-name (and db (dbc-session-name db))))
          ;; Join the bus at its current sequence: record the future.
          (define cursor (sub1 (hash-ref (vbus-stats bus) 'nextSeq)))
          (define rec (recorder (string->path dest) writer #f (box #f) cursor (box #f)))
          (define thd (thread (lambda () (recorder-drain! bus rec))))
          (set-recorder-thread! rec thd)
          (set-box! recorder-box rec)
          (hasheq 'ok #t
                  'cancelled #f
                  'path dest
                  'phrase (format (s l 'phrase-record-started) dest))]
          )))]

  ;; Stop recording; the footer (integrity claim) is written before this
  ;; returns, so the log is complete-or-loud exactly at this moment.
  [(POST "api/log/record-stop" #:returns GValue)
   (log-record-stop [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define stats (stop-recorder-if-active!))
       (cond
         [(not stats) (hasheq 'ok #t 'recording #f)]
         [else
          (hasheq 'ok #t
                  'recording #t
                  'path (hash-ref stats 'path)
                  'frames (hash-ref stats 'frames)
                  'gaps (hash-ref stats 'gaps)
                  'skipped (hash-ref stats 'skipped)
                  'phrase (format (s l 'phrase-record-stopped)
                                  (hash-ref stats 'frames)
                                  (hash-ref stats 'gaps)
                                  (hash-ref stats 'skipped)))]
          )))]

  [(POST "api/log/state" #:returns GValue)
   (log-state [lang GString "en"])
   (define rec (unbox recorder-box))
   (if rec
       (hasheq 'recording #t
               'path (path->string (recorder-path rec))
               'stats (log-writer-stats (recorder-writer rec)))
       (hasheq 'recording #f))]


  ;; ---- replay ---------------------------------------------------------

  ;; ---- replay ---------------------------------------------------------

  ;; Replay a log into the live bus: same ring, same cursor face, the
  ;; recorded inter-frame timing preserved (re-based to the first frame).
  ;; An empty `path` opens the desktop file dialog; an explicit path is
  ;; the agent/CLI face. Fresh-session semantics like connect: the ring
  ;; clears, the recorder ends first, and the response carries the load.
  [(POST "api/replay/start" #:returns GValue)
   (replay-start [path GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define rec-stats (stop-recorder-if-active!))
       (define src
         (if (positive? (string-length path))
             path
             (begin
               (unless (dialog-supported?) (raise-canal-error 'err-no-dialog))
               (pick-file #:title (s l 'dialog-open-log)
                          #:filters (list (list (s l 'filter-log) "*.log"))))))
       (cond
         [(not src) (hasheq 'ok #t 'cancelled #t)]
         [else
          (define-values (meta frames)
            (with-handlers ([exn:fail? (lambda (e) (raise-canal-error 'err-log-parse #:detail (exn-message e)))])
              (read-log (string->path src))))
          (define bus (session-bus (current)))
          (socketcan-close-open! socketcan-fd-box)
          (set-box! bus-mode-box 'replay)
          (vbus-clear! bus)
          (vbus-play-start! bus frames)
          (hasheq 'ok #t
                  'cancelled #f
                  'recording-stopped (and rec-stats #t)
                  ;; The session schedule (dbc names) so the trace view can
                  ;; label replayed ids like live frames.
                  'schedule (schedule-describe (session-schedule (current)))
                  'frames (hash-ref meta 'frames)
                  'gaps (hash-ref meta 'gaps)
                  'skipped (hash-ref meta 'skipped)
                  'dbc (hash-ref meta 'dbc)
                  'running (vbus-running? bus)
                  'phrase (format (s l 'phrase-replay-started)
                                  (hash-ref meta 'frames)))]
          )))]

  ;; ---- signals -------------------------------------------------------

  ;; The signals face: the newest retained frame per distinct id,
  ;; decoded against the loaded database — live values for charts and
  ;; gauges without a cursor. Raw-only entries ride along when the id is
  ;; unknown (normal on a real bus, same contract as decode).
  [(POST "api/signals/live" #:returns GValue)
   (signals-live [lang GString "en"])
   (let ()
     (define sess (current))
     (define bus (session-bus sess))
     (define db (session-dbc sess))
     (define frames (vbus-latest bus))
     (hasheq 'ok #t
             'running (vbus-running? bus)
             'signals
             (for/list ([f (in-list frames)])
               (define decoded
                 (and db (session-decode db (frame-id f) (frame-extended? f)
                                         (frame-data f))))
               (hasheq 'id (frame-id f)
                       'ext (frame-extended? f)
                       'ts (frame-ts f)
                       'name (and decoded
                                  (symbol->string (hash-ref decoded 'message)))
                       'signals (if decoded (hash-ref decoded 'signals) '())))))]

  ;; ---- encode --------------------------------------------------------

  ;; The other half of the DBC full chain: a signal-value map becomes a
  ;; DLC-sized payload. Unknown ids answer known #f (same as decode);
  ;; signal names the message does not carry surface as a stable error
  ;; key with the codec's message as detail. Enumerated signals accept
  ;; the raw number or the choice NAME decode answers (VAL_ reverse
  ;; lookup) — a name outside the table raises through the same key.
  [(POST "api/trace/encode" #:returns GValue)
   (trace-encode [id GInt64] [ext GInt64 0] [signals GValue] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define extended? (> ext 0))
       (define db (session-dbc (current)))
       (define result
         (and db
              (with-handlers ([exn:fail?
                               (lambda (e) (raise-canal-error 'err-encode #:detail (exn-message e)))])
                (session-encode db id extended? signals))))
       (if result
           (hasheq 'ok #t 'known #t
                   'id id 'ext extended?
                   'message (symbol->string (hash-ref result 'message))
                   'dlc (hash-ref result 'dlc)
                   'data (bytes->hex (hash-ref result 'data)))
           (hasheq 'ok #t 'known #f
                   'id id 'ext extended?
                   'note (s l 'note-unknown-id)))))]

  )

(module+ test
    (require rackunit
             racket/file)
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

    ;; ---- interfaces & the SocketCAN face (platform-honest) -------------
    ;; Off Linux: exactly one row (virtual) — never a phantom CAN row.
    ;; A socketcan connect either runs (Linux with the interface) or
    ;; surfaces the stable err-iface key; never a half-open bus.
    (define ifaces (hash-ref (bus-interfaces "en") 'interfaces))
    (check-true (pair? ifaces))
    (check-equal? (hash-ref (first ifaces) 'kind) "virtual")
    (check-true (hash-ref (bus-connect "en") 'ok))
    ;; The appended command covers the same virtual face plus adapters.
    (define vi (bus-connect-iface "en" "virtual"))
    (check-true (hash-ref vi 'ok))
    (check-equal? (hash-ref vi 'interface) "virtual")
    (define sc (bus-connect-iface "en" "socketcan:vcan0"))
    (cond
      [(and (can-supported?) (directory-exists? "/sys/class/net/vcan0"))
       (check-true (hash-ref sc 'ok))
       (check-equal? (hash-ref sc 'interface) "socketcan:vcan0")
       (check-true (hash-ref (bus-stop "en") 'ok))]
      [else
       (check-equal? (hash-ref sc 'error-key) 'err-iface)
       (check-true (hash-ref sc 'blocked))])
    (check-equal? (hash-ref (bus-connect-iface "en" "madeup") 'error-key) 'err-iface)

    ;; ---- signals face: newest value per id, decoded --------------------
    (check-true (hash-ref (bus-connect "en") 'ok))
    (sleep 0.30)
    (define live (signals-live "en"))
    (check-true (hash-ref live 'running))
    (define sigs (hash-ref live 'signals))
    (check-true (pair? sigs))
    (define es
      (findf (lambda (e) (equal? (hash-ref e 'name) "EngineState")) sigs))
    (check-true (hash? es))
    ;; EngineSpeed is the counter generator x 0.25 — alive and positive.
    (check-true (positive? (hash-ref (hash-ref es 'signals) 'EngineSpeed)))
    (check-true (hash-ref (bus-stop "en") 'ok))
    (check-false (hash-ref (signals-live "en") 'running))

    ;; ---- record -> replay roundtrip through the routes -----------------
    ;; Record with an explicit path (the agent face — no dialog), stop,
    ;; then replay the same log back into the live bus.
    (define log-dir (make-temporary-file "canal-log-~a" 'directory))
    (define log-path (build-path log-dir "test.log"))
    (check-true (hash-ref (bus-connect "en") 'ok))
    (sleep 0.25)
    (define rec-start (log-record-start (path->string log-path) "en"))
    (check-true (hash-ref rec-start 'ok))
    (check-false (hash-ref rec-start 'cancelled))
    (check-true (hash-ref (log-state "en") 'recording))
    (sleep 0.30)
    (define rec-stop (log-record-stop "en"))
    (check-true (hash-ref rec-stop 'recording))
    (check-true (positive? (hash-ref rec-stop 'frames)))
    (check-equal? (hash-ref rec-stop 'gaps) 0)
    (check-false (hash-ref (log-state "en") 'recording))
    ;; The log reads back with matching integrity numbers.
    (define-values (log-meta log-frames) (read-log log-path))
    (check-equal? (hash-ref log-meta 'frames) (hash-ref rec-stop 'frames))
    (check-true (pair? log-frames))
    ;; Replay it: fresh ring, the recorded frames come back through the
    ;; same poll face with their original ids and timeline.
    (define rep (replay-start (path->string log-path) "en"))
    (check-true (hash-ref rep 'ok))
    (check-equal? (hash-ref rep 'frames) (hash-ref rec-stop 'frames))
    (sleep 0.10)
    (define replay-poll (trace-poll 0 500 "en"))
    (check-true (pair? (hash-ref replay-poll 'frames)))
    (for ([f (in-list (hash-ref replay-poll 'frames))])
      (check-true (if (member (hash-ref f 'id) '(100 202 513)) #t #f)))
    (check-true (hash-ref (bus-stop "en") 'ok))
    ;; A recording running across a replay ends first (sequence reset).
    (check-true (hash-ref (bus-connect "en") 'ok))
    (check-true (hash-ref (log-record-start (path->string log-path) "en") 'ok))
    (define rep2 (replay-start (path->string log-path) "en"))
    (check-true (hash-ref rep2 'recording-stopped))
    (check-false (hash-ref (log-state "en") 'recording))
    (check-true (hash-ref (bus-stop "en") 'ok))
    ;; A broken log surfaces the stable error key, raw cause in detail.
    (define bad-log-path (build-path log-dir "bad.log"))
    (call-with-output-file bad-log-path #:exists 'truncate
      (lambda (p) (display "THIS IS NOT A LOG\n" p)))
    (check-equal? (hash-ref (replay-start (path->string bad-log-path) "en")
                            'error-key)
                  'err-log-parse)
    ;; log/record-stop with nothing active is an honest no-op.
    (check-false (hash-ref (log-record-stop "en") 'recording))

    ;; ---- encode: the other half of the DBC full chain ------------------
    ;; EngineSpeed 1250.0 -> raw 5000 (0x1388 LE) in bytes 0-1; IgnitionOn
    ;; 1 -> bit 31 = byte 3 bit 7. Decode of the encoded payload returns
    ;; the values (IgnitionOn through its VAL_ choice).
    (define enc (trace-encode 100 0 (hasheq 'EngineSpeed 1250.0 'IgnitionOn 1) "en"))
    (check-true (hash-ref enc 'known))
    (check-equal? (hash-ref enc 'message) "EngineState")
    (check-equal? (hash-ref enc 'dlc) 8)
    (check-equal? (hash-ref enc 'data) "8813008000000000")
    (define enc-decoded (trace-decode 100 0 (hash-ref enc 'data) "en"))
    (define enc-signals (hash-ref enc-decoded 'signals))
    (check-equal? (hash-ref enc-signals 'EngineSpeed) 1250.0)
    (check-equal? (hash-ref enc-signals 'IgnitionOn) "on")
    ;; A signal the message does not carry: stable error key, codec's
    ;; message as detail. Unknown id: known #f with a note.
    (check-equal? (hash-ref (trace-encode 100 0 (hasheq 'Nope 1) "en") 'error-key)
                  'err-encode)
    (check-false (hash-ref (trace-encode 999 0 (hasheq 'EngineSpeed 1) "en") 'known))

    ;; ---- VAL_ choice reverse-lookup: decode's exact inverse -----------
    ;; IgnitionOn "on" encodes the same bit the numeric face does;
    ;; decoding the payload answers the name back.
    (define enc-name (trace-encode 100 0 (hasheq 'IgnitionOn "on") "en"))
    (check-true (hash-ref enc-name 'known))
    (check-equal? (hash-ref enc-name 'data) "0000008000000000")
    (define name-decoded (trace-decode 100 0 (hash-ref enc-name 'data) "en"))
    (check-equal? (hash-ref (hash-ref name-decoded 'signals) 'IgnitionOn) "on")
    ;; A name outside the VAL_ table, or a string on a signal without
    ;; choices: stable error key, never a silent zero.
    (check-equal? (hash-ref (trace-encode 100 0 (hasheq 'IgnitionOn "bogus") "en")
                            'error-key)
                  'err-encode)
    (check-equal? (hash-ref (trace-encode 100 0 (hasheq 'EngineSpeed "fast") "en")
                            'error-key)
                  'err-encode)

    ;; ---- stimulus: the P2 write path ------------------------------------
    (define send-bus (session-bus (current)))
    (vbus-stop! send-bus)
    (vbus-clear! send-bus)
    ;; A stopped bus is honest about it.
    (check-equal? (hash-ref (bus-send 123 0 "DEADBEEF" "en") 'error-key)
                  'err-not-running)
    (define svi (bus-connect-iface "en" "virtual"))
    (check-true (hash-ref svi 'ok))
    (define sent (bus-send #x123 0 "DEADBEEF" "en"))
    (check-true (hash-ref sent 'ok))
    (check-equal? (hash-ref sent 'dlc) 4)
    (sleep 0.05)
    ;; The frame lands in the ring: the trace, signals and recorder
    ;; faces all consume it like generator traffic (ts on the same
    ;; relative clock, so it renders in place).
    (define-values (sframes _scursor _sskipped) (vbus-poll send-bus 0 500))
    (define sent-frame (findf (lambda (f) (= (frame-id f) #x123)) sframes))
    (check-true (and sent-frame #t))
    (check-equal? (bytes->hex (frame-data sent-frame)) "DEADBEEF")
    (check-true (>= (frame-ts sent-frame) 0))
    ;; Extended ids ride the 29-bit lane; frame-format honesty: an id
    ;; over the 11-bit ceiling without the extended flag, a classic
    ;; DLC over 8, and bad hex each answer their stable key.
    (check-true (hash-ref (bus-send #x12345 1 "01" "en") 'ok))
    (check-equal? (hash-ref (bus-send #x800 0 "01" "en") 'error-key) 'err-bad-id)
    (check-equal? (hash-ref (bus-send 5 0 "010203040506070809" "en") 'error-key)
                  'err-bad-dlc)
    (check-equal? (hash-ref (bus-send 5 0 "XYZ" "en") 'error-key) 'err-bad-hex)

    ;; ---- FD stimulus: kind and flags ride the write path ---------------
    (define fd-sent
      (bus-send-fd #x200 0 (bytes->hex (make-bytes 64 #xEE)) 1 0 "en"))
    (check-true (hash-ref fd-sent 'ok))
    (check-true (hash-ref fd-sent 'fd))
    (check-true (hash-ref fd-sent 'brs))
    (check-false (hash-ref fd-sent 'esi))
    (check-equal? (hash-ref fd-sent 'dlc) 64)
    (sleep 0.05)
    (define-values (rfd _rfd-c _rfd-s) (vbus-poll send-bus 0 2000))
    (define fd-frame (findf (lambda (f) (= (frame-id f) #x200)) rfd))
    (check-true (and fd-frame #t))
    (check-equal? (frame-kind fd-frame) 'fd)
    (check-true (frame-brs fd-frame))
    (check-false (frame-esi fd-frame))
    (check-equal? (frame-dlc fd-frame) 64)
    (check-equal? (frame-data fd-frame) (make-bytes 64 #xEE))
    ;; The FD ceiling is 64, and it is not the classic error.
    (check-equal? (hash-ref (bus-send-fd 5 0 (bytes->hex (make-bytes 65 1)) 1 0 "en")
                            'error-key)
                  'err-bad-dlc-fd)

    ;; ---- restbus: mute/resume the scheduled messages --------------------
    ;; Muting restarts the generators with the survivors under a
    ;; preserved clock: the ring, cursor and sequence stay untouched,
    ;; only the muted id goes quiet while the others keep flowing.
    (define rb-bus (session-bus (current)))
    (vbus-stop! rb-bus)
    (vbus-clear! rb-bus)
    (check-true (hash-ref (bus-connect-iface "en" "virtual") 'ok))
    (define rs0 (restbus-state "en"))
    (check-true (hash-ref rs0 'running))
    (check-equal? (hash-ref rs0 'driving) "virtual")
    (check-true (andmap (lambda (m) (hash-ref m 'on)) (hash-ref rs0 'messages)))
    (check-true (andmap (lambda (m) (pair? (hash-ref m 'signals)))
                         (hash-ref rs0 'messages)))
    (define-values (r0 rb-cur0 _rb0) (vbus-poll rb-bus 0 500))
    (define rt (restbus-toggle 100 0 "en"))
    (check-true (hash-ref rt 'ok))
    (check-false (hash-ref rt 'on))
    (sleep 0.35)
    (define-values (r1 rb-cur1 _rb1) (vbus-poll rb-bus rb-cur0 500))
    ;; id 100 is quiet; 202 still flows on the preserved clock.
    (check-true (andmap (lambda (f) (if (= (frame-id f) 100) #f #t)) r1))
    (check-true (pair? (filter (lambda (f) (= (frame-id f) 202)) r1)))
    (define rs1 (restbus-state "en"))
    (define es-row (findf (lambda (m) (= (hash-ref m 'id) 100))
                          (hash-ref rs1 'messages)))
    (check-false (hash-ref es-row 'on))
    ;; Resume: id 100 returns.
    (define rt2 (restbus-toggle 100 0 "en"))
    (check-true (hash-ref rt2 'on))
    (sleep 0.25)
    (define-values (r2 rb-cur2 _rb2) (vbus-poll rb-bus rb-cur1 500))
    (check-true (pair? (filter (lambda (f) (= (frame-id f) 100)) r2)))
    ;; A stopped bus carries the state without restarting anything —
    ;; through the route face, which owns the driving-mode box.
    (check-true (hash-ref (bus-stop "en") 'ok))
    (define rt3 (restbus-toggle 202 0 "en"))
    (check-true (hash-ref rt3 'ok))
    (check-false (hash-ref rt3 'running))
    (check-equal? (hash-ref rt3 'driving) "idle")
    ;; Fresh connect resets the muted set.
    (check-true (hash-ref (bus-connect-iface "en" "virtual") 'ok))
    (define rs2 (restbus-state "en"))
    (check-true (andmap (lambda (m) (hash-ref m 'on)) (hash-ref rs2 'messages)))
    (vbus-stop! rb-bus)

    ;; ---- waveform shaping: the live payload hook -----------------------
    ;; Shaping answers at the NEXT emission — no restart, no clock jump.
    ;; Ramp is exact arithmetic: over any 11 consecutive emissions of a
    ;; ticks=10 ramp the values cover 100..150 by 5 and return to 100.
    (check-true (hash-ref (bus-connect-iface "en" "virtual") 'ok))
    (define-values (sh0 sh-cur0 _sh0) (vbus-poll rb-bus 0 500))
    (check-true (hash-ref (restbus-shape 202 0 "ramp" 100 50 10 "en") 'ok))
    (sleep 0.65)   ; ~13 emissions of the 50 ms message
    (define-values (sh1 sh-cur1 _sh1) (vbus-poll rb-bus sh-cur0 500))
    (define ramp-frames (filter (lambda (f) (= (frame-id f) 202)) sh1))
    (check-true (>= (length ramp-frames) 10))
    (define ramp-vals
      (map (lambda (f) (bytes-ref (frame-data f) 0)) ramp-frames))
    (check-true (andmap (lambda (v) (and (>= v 100) (<= v 145))) ramp-vals))
    ;; (k-1) mod 10 walks 0..9: the offset and the ramp's top both land.
    (check-true (if (and (member 100 ramp-vals) (member 145 ramp-vals)) #t #f))
    ;; Sine smoke: bounded, visibly moving.
    (check-true (hash-ref (restbus-shape 202 0 "sine" 100 50 10 "en") 'ok))
    (sleep 0.65)
    (define-values (sh2 sh-cur2 _sh2) (vbus-poll rb-bus sh-cur1 500))
    (define sine-vals
      (map (lambda (f) (bytes-ref (frame-data f) 0))
           (filter (lambda (f) (= (frame-id f) 202)) sh2)))
    (check-true (andmap (lambda (v) (and (>= v 50) (<= v 150))) sine-vals))
    (check-true (< 1 (length (remove-duplicates sine-vals))))
    ;; `counter` removes the descriptor: the honest default returns.
    (check-equal? (hash-ref (restbus-shape 202 0 "counter" 0 0 0 "en") 'shape)
                  "counter")
    (sleep 0.30)
    (define-values (sh3 _sh3c _sh3) (vbus-poll rb-bus sh-cur2 500))
    (define back-vals
      (map (lambda (f) (bytes-ref (frame-data f) 0))
           (filter (lambda (f) (= (frame-id f) 202)) sh3)))
    (check-true (pair? back-vals))
    (check-true (andmap (lambda (v) (<= v 60)) back-vals))
    ;; Stable keys: an unknown waveform or ticks <= 0 is refused.
    (check-equal? (hash-ref (restbus-shape 202 0 "triangle" 0 0 5 "en") 'error-key)
                  'err-bad-shape)
    (check-equal? (hash-ref (restbus-shape 202 0 "sine" 0 0 0 "en") 'error-key)
                  'err-bad-shape)
    ;; The state face carries the current shape.
    (define rs3 (restbus-state "en"))
    (check-true (andmap (lambda (m) (equal? (hash-ref m 'shape) "counter"))
                        (hash-ref rs3 'messages)))

    ;; ---- sequence stimulus ----------------------------------------------
    (define-values (sq0 sq-cur0 _sq0) (vbus-poll rb-bus 0 500))
    (define seq-res
      (bus-send-seq
       (list (hasheq 'id #x301 'ext 0 'data "11" 'delayMs 0)
             (hasheq 'id #x302 'ext 0 'data "22" 'delayMs 60))
       "en"))
    (check-true (hash-ref seq-res 'ok))
    (check-equal? (hash-ref seq-res 'count) 2)
    (sleep 0.25)
    (define-values (sq1 _sq1c _sq1) (vbus-poll rb-bus sq-cur0 500))
    (define sq-frames
      (filter (lambda (f) (or (= (frame-id f) #x301) (= (frame-id f) #x302)))
              sq1))
    (check-equal? (map frame-id sq-frames) (list #x301 #x302))
    (check-true (>= (- (frame-ts (second sq-frames)) (frame-ts (first sq-frames)))
                    40))
    ;; All-or-nothing: a bad entry sends nothing, and stop is honest.
    (check-equal? (hash-ref (bus-send-seq
                             (list (hasheq 'id 1 'ext 0 'data "XYZ" 'delayMs 0))
                             "en")
                            'error-key)
                  'err-bad-hex)
    (check-equal? (hash-ref (bus-send-seq '() "en") 'error-key) 'err-bad-seq)
    (check-true (hash-ref (seq-stop "en") 'ok))
    ;; A stopped bus is honest about sequences too.
    (check-true (hash-ref (bus-stop "en") 'ok))
    (check-equal? (hash-ref (bus-send-seq
                             (list (hasheq 'id 1 'ext 0 'data "11" 'delayMs 0))
                             "en")
                            'error-key)
                  'err-not-running)
    (vbus-stop! rb-bus)

    ;; ---- statistics: the ring is the truth -------------------------------
    (check-true (hash-ref (bus-connect-iface "en" "virtual") 'ok))
    (sleep 0.35)
    (define ts0 (trace-stats 500000 "en"))
    (check-true (hash-ref ts0 'ok))
    (check-true (>= (hash-ref ts0 'frames) 8))
    (check-true (>= (hash-ref ts0 'framesPerSecond) 10))
    (check-true (> (hash-ref ts0 'loadPercent) 0))
    (check-true (< (hash-ref ts0 'loadPercent) 50))
    (define ts-ids (hash-ref ts0 'ids))
    (check-true (pair? ts-ids))
    (define ts-row-202
      (findf (lambda (m) (= (hash-ref m 'id) 202)) ts-ids))
    (check-true (and ts-row-202 #t))
    (check-equal? (hash-ref ts-row-202 'name) "VehicleSpeed")
    (check-true (>= (hash-ref ts-row-202 'count) 3))
    ;; A zero bitrate answers load 0 (no division by zero).
    (check-equal? (hash-ref (trace-stats 0 "en") 'loadPercent) 0.0)

    ;; ---- explicit-path DBC face (the agent twin of dbc/open) -------------
    (define dbp (dbc-open-path (path->string demo-dbc-path) "en"))
    (check-true (hash-ref dbp 'ok))
    (check-true (hash-ref (hash-ref dbp 'dbc) 'loaded))
    (check-equal? (hash-ref (hash-ref dbp 'dbc) 'name) "demo.dbc")
    (check-equal? (hash-ref (dbc-open-path "no/such.dbc" "en") 'error-key)
                  'err-dbc-path)
    (vbus-stop! rb-bus)

    (delete-directory/files log-dir)
    ;; Reset for other tests.
    (vbus-stop! (session-bus (current)))
    (vbus-clear! (session-bus (current))))
