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
         diag/isotp/codec
         (only-in diag/support exn:diag?)
         (only-in diag/uds/protocol
                  uds-response-positive
                  uds-response-request-sid
                  uds-response-payload
                  uds-response-nrc
                  uds-service-name
                  nrc-name)
         doip
         odx
         racket/file
         racket/format
         racket/list
         racket/path
         racket/runtime-path
         racket/string
         racket/symbol
         "../i18n/en.rkt"
         (prefix-in zh: "../i18n/zh.rkt")
         "bus.rkt"
         "dbcview.rkt"
         "diagface.rkt"
         "frame.rkt"
         "ldf.rkt"
         "lin.rkt"
         "linface.rkt"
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
         bus-connect-channels
         bus-stop
         bus-interfaces
         bus-send
         bus-send-fd
         bus-send-ch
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
         dbc-state
         diag-open
         diag-send
         diag-state
         diag-close
         diag-dtc
         diag-obd
         odx-open-path
         odx-load-sample
         odx-state
         odx-services
         doip-open
         doip-send
         doip-state
         doip-close
         doip-discover
         lin-open
         lin-state
         lin-stop
         lin-trace)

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
(define socketcan-fds-box (box (hash)))
(define channels-box (box 1))
(define generator-ch-box (box 0))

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

;; ---- diagnostic session (the P3 console face) --------------------------
;; One workbench seat, one diagnostic session at a time: a tester
;; endpoint over the engine's own ring (through diagbus) plus — on the
;; virtual face — the built-in simulated ECU so the console tells a
;; story on the first run. Fresh-session semantics close both with the
;; bus they belonged to (connect/stop/replay all reap them).
(define diag-session-box (box #f))
(define diag-sim-box (box #f))

(define (stop-diag-if-active!)
  (define sess (unbox diag-session-box))
  (define sim (unbox diag-sim-box))
  (when sess
    (diag-session-close sess)
    (set-box! diag-session-box #f))
  (when sim
    (stop-sim-ecu! sim)
    (set-box! diag-sim-box #f)))

;; The engine's write face for a channel: socketcan channels write
;; through that channel's own fd; virtual channels land in the ring
;; tagged with ch (the unified frame model decides classic/FD by
;; payload length).
(define (diag-write-face ch)
  (lambda (id extended? data)
    (define fd-e (hash-ref (unbox socketcan-fds-box) ch #f))
    (if fd-e
        (socketcan-send! fd-e id data #:extended? extended?
                         #:fd? (> (bytes-length data) 8))
        (vbus-push! (session-bus (current)) id data
                    #:extended? extended? #:ch ch
                    #:kind (if (> (bytes-length data) 8) 'fd 'classic)))))

;; The route's timeout wrapper: the diag family's neutral exn:diag
;; (raised when a response misses the P2+P2* budget) becomes the
;; product's stable key here — the boundary discipline.
(define (diag-session-send* sess payload)
  (with-handlers
      ([exn:diag?
        (lambda (e)
          (raise-canal-error 'err-diag-timeout #:detail (exn-message e)))])
    (diag-session-send sess payload)))

(define (stop-seq-if-active!)
  (define cur (unbox seq-box))
  (when cur
    (custodian-shutdown-all (first cur))
    (set-box! seq-box #f)))

;; ---- LIN session (the P3 LIN seat) -----------------------------------------
;; One LIN workbench seat: a virtual master running an LDF schedule
;; over its OWN ring — a LIN is not a CAN, so the session lives
;; independently of the CAN bus lifecycle (reconnects do not reap it).
;; One session at a time; opening again replaces (the seat rule).
(define lin-box (box #f))

(define (stop-lin-if-active!)
  (define sess (unbox lin-box))
  (when sess
    (stop-lin-session! sess)
    (set-box! lin-box #f)))

;; ---- ODX database (the P3 symbol layer for diagnostics) -------------
;; The loaded ODX description: a service directory the console reads
;; from (DBC is to trace what ODX is to diagnostics). One database at
;; a time; it is pure data, so it survives bus reconnects (unlike the
;; diag session — a database is not a session).
(define odx-box (box #f))

;; ---- DoIP seat (the automotive Ethernet transport) -----------------------
;; One seat, one channel — like the diagnostic console: opening again
;; replaces. Independent of the CAN bus (Ethernet is not CAN) and of
;; the diag session (a different transport to a different face). With
;; sim=1 (the default) the built-in simulated entity answers on
;; loopback with the SAME canned story as the CAN-side sim ECU (VIN,
;; the three-entry DTC memory) — one story, two transports.
(define doip-channel-box (box #f))
(define doip-sim-box (box #f))

;; The canned UDS story over the DoIP handler contract (the diagface
;; sim's answer table, compressed to the console's used services).
(define (doip-sim-handler request)
  (cond
    [(equal? request '(#x10 #x03))
     (cons '(#x50 #x03 #x00 #x19 #x01 #xF4) 0)]
    [(equal? request '(#x22 #xF1 #x90))
     (cons (cons #x62 (cons #xF1 (cons #x90 (map char->integer
                                                 (string->list
                                                  "CANALSIM000001")))))
           0)]
    [(equal? request '(#x19 #x02 #xFF))
     (cons '(#x59 #x02 #xFF #x01 #x08 #x70 #x2F #x02 #x09 #x11 #x28
                 #x03 #x04 #x1A #x50)
           0)]
    [(equal? request '(#x14 #xFF #xFF #xFF)) (cons '(#x54) 0)]
    [(and (pair? request) (= (first request) #x22))
     ;; Unknown DID: out of range (the CAN-side sim's answer).
     (cons '(#x7F #x22 #x31) 0)]
    [(and (pair? request) (= (first request) #x3E))
     (cons (list #x7E (second request)) 0)]
    [(and (pair? request) (= (first request) #x11))
     (cons (list #x51 (second request)) 0)]
    [else (cons (list #x7F (first request) #x11) 0)]))

(define (stop-doip-if-active!)
  (define sim (unbox doip-sim-box))
  (when sim
    (simulated-doip-server-dispose! sim)
    (set-box! doip-sim-box #f))
  (define ch (unbox doip-channel-box))
  (when ch
    (doip-channel-disconnect! ch)
    (set-box! doip-channel-box #f)))

;; The built-in sample: a door-ECU base variant with a VIN read, a
;; DID write (one dynamic byte) and a session-control echo — enough to
;; tell the story on the first run (family pattern: sample boots).
(define (odx-sample-bytes)
  (string->bytes/utf-8
   #<<ODXSAMPLE
<?xml version="1.0" encoding="UTF-8"?>
<ODX MODEL-VERSION="2.0.1">
  <DIAG-LAYER-CONTAINER ID="DLC1" SHORT-NAME="DoorECU">
    <BASE-VARIANTS>
      <BASE-VARIANT ID="BV1" SHORT-NAME="DoorBase">
        <DIAG-COMMS>
          <DIAG-SERVICE ID="DS1" SHORT-NAME="ReadVIN">
            <SEMANTIC>DATA-READ</SEMANTIC>
            <REQUEST-REF ID-REF="RQ1"/>
            <RESPONSE-REF ID-REF="RS1"/>
          </DIAG-SERVICE>
          <DIAG-SERVICE ID="DS2" SHORT-NAME="WriteDID">
            <SEMANTIC>DATA-WRITE</SEMANTIC>
            <REQUEST-REF ID-REF="RQ2"/>
            <RESPONSE-REF ID-REF="RS1"/>
          </DIAG-SERVICE>
        </DIAG-COMMS>
        <REQUESTS>
          <REQUEST ID="RQ1" SHORT-NAME="ReadVINReq">
            <PARAMS>
              <PARAM SEMANTIC="SERVICE-ID" BYTE-POSITION="0" BIT-LENGTH="8">
                <CODED-CONST><VALUE>22</VALUE></CODED-CONST>
              </PARAM>
              <PARAM SEMANTIC="ID" BYTE-POSITION="1" BIT-LENGTH="16">
                <CODED-CONST><VALUE>F190</VALUE></CODED-CONST>
              </PARAM>
            </PARAMS>
          </REQUEST>
          <REQUEST ID="RQ2" SHORT-NAME="WriteDIDReq">
            <PARAMS>
              <PARAM SEMANTIC="SERVICE-ID" BYTE-POSITION="0" BIT-LENGTH="8">
                <CODED-CONST><VALUE>2E</VALUE></CODED-CONST>
              </PARAM>
              <PARAM SEMANTIC="ID" BYTE-POSITION="1" BIT-LENGTH="16">
                <CODED-CONST><VALUE>F190</VALUE></CODED-CONST>
              </PARAM>
              <PARAM SEMANTIC="DATA" BYTE-POSITION="3" BIT-LENGTH="8">
                <VALUE/>
              </PARAM>
            </PARAMS>
          </REQUEST>
        </REQUESTS>
        <RESPONSES>
          <RESPONSE ID="RS1" SHORT-NAME="OK">
            <PARAMS>
              <PARAM SEMANTIC="SERVICE-ID" BYTE-POSITION="0" BIT-LENGTH="8">
                <CODED-CONST><VALUE>62</VALUE></CODED-CONST>
              </PARAM>
            </PARAMS>
          </RESPONSE>
        </RESPONSES>
      </BASE-VARIANT>
    </BASE-VARIANTS>
  </DIAG-LAYER-CONTAINER>
</ODX>
ODXSAMPLE
))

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
            'channels (unbox channels-box)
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
       (stop-diag-if-active!)
       (vbus-stop! bus)
       (socketcan-close-all! socketcan-fds-box)
       (vbus-clear! bus)
       (cond
         [(or (equal? interface "") (equal? interface "virtual"))
          (set-box! current-interface-box "virtual")
          (set-box! bus-mode-box 'virtual)
          (set-box! restbus-muted-box (hash))
          (set-box! restbus-shape-box (hash))
          (set-box! channels-box 1)
          (set-box! generator-ch-box 0)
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
            (socketcan-start! bus ifname #:ch 0 #:fds-box socketcan-fds-box))
          (set-box! channels-box 1)
          (set-box! generator-ch-box 0)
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

  ;; Connect MULTIPLE channels at once (the P2.5 multichannel face).
  ;; `ifaces` is a comma-separated list; each entry is "virtual" or a
  ;; SocketCAN interface name (adapters row ids with their "socketcan:"
  ;; prefix are accepted too). Channel index = position in the list.
  ;; Mixed lists are the point: "virtual,vcan0" is a gateway test rig
  ;; -- the generators run on the first VIRTUAL channel (a list with no
  ;; virtual entry runs no generators at all: a pure listen rig), every
  ;; socketcan entry gets its own socket and reader, and frames in the
  ;; ring carry their channel from birth.
  [(POST "api/bus/connect-channels" #:returns GValue)
   (bus-connect-channels [ifaces GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define sess (current))
       (define bus (session-bus sess))
       ;; Validate FIRST, tear down second: a bad channel list must
       ;; never kill a running session (input errors are free; teardown
       ;; is not). Socket-open failures after this point leave the old
       ;; session stopped — the same semantics as the single connect.
       (define tokens
         (filter (lambda (t) (non-empty-string? t))
                 (map string-trim (string-split ifaces ","))))
       (unless (pair? tokens)
         (raise-canal-error 'err-iface #:detail "empty channel list"))
       (define specs
         (for/list ([t (in-list tokens)])
           (cond
             [(equal? t "virtual") (hasheq 'kind "virtual" 'name "virtual")]
             [(regexp-match? #rx"^socketcan:" t)
              (hasheq 'kind "socketcan" 'name (substring t 10))]
             [else (hasheq 'kind "socketcan" 'name t)])))
       (define rec-stats (stop-recorder-if-active!))
       (stop-diag-if-active!)
       (vbus-stop! bus)
       (socketcan-close-all! socketcan-fds-box)
       (vbus-clear! bus)
       ;; Open every socketcan entry; a failure closes the whole
       ;; partial set (no half-open state, same as the single face).
       (for ([sp (in-list specs)] [i (in-naturals)])
         (when (equal? (hash-ref sp 'kind) "socketcan")
           (with-handlers
               ([exn:fail?
                 (lambda (e)
                   (socketcan-close-all! socketcan-fds-box)
                   (raise-canal-error
                    'err-iface #:detail (format "channel ~a (~a): ~a"
                                                i (hash-ref sp 'name)
                                                (exn-message e))))])
             (socketcan-start! bus (hash-ref sp 'name) #:ch i
                               #:fds-box socketcan-fds-box))))
       (define generator-ch
         (for/first ([sp (in-list specs)] [i (in-naturals)]
                     #:when (equal? (hash-ref sp 'kind) "virtual"))
           i))
       (when (exact-nonnegative-integer? generator-ch)
         (set-box! generator-ch-box generator-ch)
         (vbus-start! bus (session-schedule sess)
                      #:ch generator-ch
                      #:payload-hook restbus-payload-hook))
       (set-box! channels-box (length specs))
       (set-box! current-interface-box
                 (string-join (for/list ([sp (in-list specs)])
                                (hash-ref sp 'name)) ","))
       (set-box! bus-mode-box
                 (if (exact-nonnegative-integer? generator-ch)
                     'virtual 'socketcan))
       (set-box! restbus-muted-box (hash))
       (set-box! restbus-shape-box (hash))
       (hasheq 'ok #t
               'running (vbus-running? bus)
               'cleared #t
               'recording-stopped (and rec-stats #t)
               'channels (length specs)
               'channelList
               (for/list ([sp (in-list specs)] [i (in-naturals)])
                 (hasheq 'index i
                         'kind (hash-ref sp 'kind)
                         'interface (hash-ref sp 'name)))
               'generatorCh (and generator-ch #t)
               'schedule (schedule-describe (session-schedule sess))
               'phrase (format (s l 'phrase-connected-channels)
                               (length specs))
               'stats (vbus-stats bus))))]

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
       (stop-diag-if-active!)
       (set-box! current-interface-box "virtual")
       (set-box! bus-mode-box 'virtual)
       (set-box! restbus-muted-box (hash))
       (set-box! restbus-shape-box (hash))
       (set-box! channels-box 1)
       (set-box! generator-ch-box 0)
       (socketcan-close-all! socketcan-fds-box)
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
       (stop-diag-if-active!)
       (vbus-stop! bus)
       (socketcan-close-all! socketcan-fds-box)
       (set-box! channels-box 0)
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
       (define fd0 (hash-ref (unbox socketcan-fds-box) 0 #f))
       (cond
         [fd0
          (socketcan-send! fd0 id payload
                           #:extended? extended?)]
         [else
          (vbus-push! bus id payload
                      #:extended? extended?
                      #:ch 0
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
       (define fd0 (hash-ref (unbox socketcan-fds-box) 0 #f))
       (cond
         [fd0
          (socketcan-send! fd0 id payload
                           #:extended? extended? #:fd? #t
                           #:brs (> brs 0) #:esi (> esi 0))]
         [else
          (vbus-push! bus id payload
                      #:extended? extended?
                      #:ts (- (current-inexact-milliseconds)
                              (vbus-started-at bus))
                      #:kind 'fd
                      #:brs (> brs 0)
                      #:esi (> esi 0)
                      #:ch 0)])
       (hasheq 'ok #t
               'id id 'ext extended?
               'dlc (bytes-length payload)
               'fd #t
               'brs (> brs 0) 'esi (> esi 0)
               'phrase (format (s l 'phrase-sent)
                               (format "0x~x" id)
                               (bytes-length payload)))))]

  ;; Send one frame on an explicit CHANNEL -- the multichannel transmit
  ;; face (GLZ1 freezes bus/send and bus/send-fd at ch 0, so the channel
  ;; parameter rides its own appended command). fd picks the frame kind:
  ;; 0 classic (<= 8 bytes), 1 FD (<= 64 bytes, brs defaults ON like
  ;; send-fd). On a socketcan channel the frame goes out through that
  ;; channel's own fd; on a virtual channel it lands in the ring tagged
  ;; with ch -- trace, signals and the recorder see the channel from
  ;; birth. A channel outside the session's live set answers the stable
  ;; err-bad-channel key, never a silent drop.
  [(POST "api/bus/send-ch" #:returns GValue)
   (bus-send-ch [id GInt64] [ext GInt64 0] [data GString ""]
                [ch GInt64 0] [fd GInt64 0] [brs GInt64 1] [esi GInt64 0]
                [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define bus (session-bus (current)))
       (unless (vbus-running? bus) (raise-canal-error 'err-not-running))
       (unless (and (exact-integer? ch) (>= ch 0) (< ch (unbox channels-box)))
         (raise-canal-error 'err-bad-channel))
       (define extended? (> ext 0))
       (when (> id (if extended? #x1FFFFFFF #x7FF))
         (raise-canal-error 'err-bad-id))
       (define payload (hex->bytes data))
       (unless payload (raise-canal-error 'err-bad-hex))
       (define fd? (> fd 0))
       (when (> (bytes-length payload) (if fd? 64 8))
         (raise-canal-error (if fd? 'err-bad-dlc-fd 'err-bad-dlc)))
       (define fd-e (hash-ref (unbox socketcan-fds-box) ch #f))
       (if fd-e
           (socketcan-send! fd-e id payload
                            #:extended? extended? #:fd? fd?
                            #:brs (and fd? (> brs 0)) #:esi (> esi 0))
           (vbus-push! bus id payload
                       #:extended? extended?
                       #:ts (- (current-inexact-milliseconds)
                               (vbus-started-at bus))
                       #:kind (if fd? 'fd 'classic)
                       #:brs (and fd? (> brs 0))
                       #:esi (> esi 0)
                       #:ch ch))
       (hasheq 'ok #t
               'id id 'ext extended?
               'ch ch
               'dlc (bytes-length payload)
               'fd fd?
               'brs (and fd? (> brs 0)) 'esi (> esi 0)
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
                      #:ch (unbox generator-ch-box)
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
  ;; {id, ext, data, delayMs, fd?, brs?, ch?} walked by one registered
  ;; thread (ch defaults 0; a socketcan entry goes out that channel's
  ;; own fd, a virtual entry lands in the ring tagged with ch)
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
           (define ch (hash-ref e 'ch 0))
           (unless (exact-integer? id) (raise-canal-error 'err-bad-seq))
           (unless (and (exact-integer? ch) (>= ch 0)
                        (< ch (unbox channels-box)))
             (raise-canal-error 'err-bad-channel))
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
                 fd? brs? ch)))
       (stop-seq-if-active!)
       ;; Snapshot the fds at validation time: the walk writes through
       ;; the sockets the session had when the sequence started, and a
       ;; per-entry lookup decides write-vs-ring (mixed rigs send onto
       ;; both kinds of channel from one sequence).
       (define fds-at-start (unbox socketcan-fds-box))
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
                (define ch (seventh e))
                (sleep delay)
                (define fd-e (hash-ref fds-at-start ch #f))
                (if fd-e
                    (socketcan-send! fd-e id payload
                                     #:extended? extended? #:fd? fd?
                                     #:brs brs?)
                    (vbus-push! bus id payload
                                #:extended? extended?
                                #:ts (- (current-inexact-milliseconds)
                                        (vbus-started-at bus))
                                #:kind (if fd? 'fd 'classic)
                                #:brs (and fd? brs?)
                                #:ch ch)))))))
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
    ;; The bitrate is session-declared, not per-channel: per-channel
    ;; bitrates belong to the channel-mapping face (the DBC symbol
    ;; layer project), and this estimate says so in its honesty note.
     (hasheq 'ok #t
             'bitrate bitrate
             'windowMs (inexact->exact (round span-ms))
             'frames total
             'framesPerSecond (/ total span-s)
             'loadPercent load
             'channels (unbox channels-box)
             'ids (for/list ([(k v) (in-hash rows)])
                    (hasheq 'ch (first k)
                            'id (second k)
                            'ext (third k)
                            'name (hash-ref names (cons (second k) (third k)) #f)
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
       (stop-diag-if-active!)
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
          (socketcan-close-all! socketcan-fds-box)
          (set-box! generator-ch-box 0)
          ;; Channels as the log itself declares them: a multichannel
          ;; recording replays onto its own channel count.
          (set-box! channels-box
                    (if (null? frames)
                        1
                        (add1 (for/fold ([m 0]) ([f (in-list frames)])
                                (max m (frame-ch f))))))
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

  ;; ---- diagnostics (the P3 console face) ---------------------------
  ;; Open a diagnostic session: a tester endpoint over the engine's
  ;; own ring at channel `ch` (txId/rxId default the classic diagnostic
  ;; pair), plus — with sim=1, the default — the built-in simulated ECU
  ;; so the console works on the very first run. One session at a time
  ;; (the console is a seat); opening again replaces.
  [(POST "api/diag/open" #:returns GValue)
   (diag-open [txId GInt64 #x7E0] [rxId GInt64 #x7E8] [ch GInt64 0]
              [dlen GInt64 8] [sim GInt64 1] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define bus (session-bus (current)))
       (unless (vbus-running? bus) (raise-canal-error 'err-not-running))
       (unless (and (>= ch 0) (< ch (unbox channels-box)))
         (raise-canal-error 'err-bad-channel))
       (unless (and (>= dlen 8) (can-fd-dlen? dlen))
         (raise-canal-error 'err-bad-dlen))
       (stop-diag-if-active!)
       (define send! (diag-write-face ch))
       (when (and (> sim 0) (zero? (hash-count (unbox socketcan-fds-box))))
         (set-box! diag-sim-box (start-sim-ecu! bus ch send! dlen)))
       (set-box! diag-session-box
                 (make-diag-session bus ch send! dlen txId rxId))
       (hasheq 'ok #t
               'sim (and (unbox diag-sim-box) #t)
               'txId txId 'rxId rxId 'ch ch 'dlen dlen
               'phrase (s l 'phrase-diag-opened))))]

  ;; Send one UDS request (hex) through the session. A negative
  ;; response is DATA, never an error: the answer carries the NRC code
  ;; and its ISO name so the console shows what the ECU said.
  [(POST "api/diag/send" #:returns GValue)
   (diag-send [request GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define sess (unbox diag-session-box))
       (unless sess (raise-canal-error 'err-diag-closed))
       (define payload (hex->bytes request))
       (unless (and payload (positive? (bytes-length payload)))
         (raise-canal-error 'err-bad-hex))
       (define result
         (diag-session-send* sess (bytes->list payload)))
       (hasheq 'ok #t
               'request (string-upcase request)
               'positive (hash-ref result 'positive)
               'service (hash-ref result 'service #f)
               'payload
               (and (hash-ref result 'positive #f)
                    (bytes->hex (list->bytes (hash-ref result 'payload))))
               'nrc (hash-ref result 'nrc #f)
               'nrcName (hash-ref result 'nrcName #f))))]

  ;; The session state (the console's status face).
  [(POST "api/diag/state" #:returns GValue)
   (diag-state [lang GString "en"])
   (let ()
     (define sess (unbox diag-session-box))
     (hasheq 'ok #t
             'open (and sess #t)
             'sim (and (unbox diag-sim-box) #t)
             'running (vbus-running? (session-bus (current)))))]

  ;; Close the session (and the simulated ECU if it runs).
  [(POST "api/diag/close" #:returns GValue)
   (diag-close [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define was-open (and (unbox diag-session-box) #t))
       (stop-diag-if-active!)
       (hasheq 'ok #t
               'closed (and was-open #t)
               'phrase (s l 'phrase-diag-closed))))]

  ;; The DTC Fault Memory face: read by status mask (0x19 0x02 0xFF),
  ;; optionally clear first (0x14 FF FF FF) and re-read. Rows carry the
  ;; decoded status bits; the sim's canned codes carry their names
  ;; (a real ECU answers codes and statuses alone — names answer #f).
  [(POST "api/diag/dtc" #:returns GValue)
   (diag-dtc [clear GInt64 0] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define sess (unbox diag-session-box))
       (unless sess (raise-canal-error 'err-diag-closed))
       (define sim-running? (and (unbox diag-sim-box) #t))
       ;; ISO 14229 DTC status bit abbreviations, bit 0 to bit 7.
       (define bit-names
         '("TF" "TFCOC" "PDTC" "CONF" "TNCSLC" "TFSLC" "TNCTOC" "WIR"))
       (define (status-text st)
         (string-join
          (for/fold ([set-bits '()])
                    ([i (in-range 8)])
            (if (zero? (bitwise-and st (arithmetic-shift 1 i)))
                set-bits
                (cons (list-ref bit-names i) set-bits)))
          " "))
       (define (hex6 n)
         (define h (number->string n 16))
         (string-append "0x"
                        (if (< (string-length h) 6)
                            (string-append (make-string (- 6 (string-length h))
                                                        #\0)
                                           h)
                            h)))
       (define (parse-rows payload)
         ;; payload after the SID: sub, mask, then (code hi mid lo status)*
         (let group ([rest (drop payload 2)] [rows '()])
           (if (null? rest)
               (reverse rows)
               (let ([g (take rest (min 4 (length rest)))])
                 (define code (+ (* 65536 (first g)) (* 256 (second g))
                                 (third g)))
                 (group (drop rest (length g))
                        (cons (hasheq 'code (hex6 code)
                                      'status (fourth g)
                                      'statusText (status-text (fourth g))
                                      'name (and sim-running?
                                                 (hash-ref sim-dtc-names
                                                           code #f)))
                              rows))))))
       (when (> clear 0)
         (define cleared (diag-session-send* sess '(#x14 #xFF #xFF #xFF)))
         (unless (hash-ref cleared 'positive)
           (raise-canal-error 'err-unexpected
                              #:detail (s l 'note-dtc-clear-failed))))
       (define result (diag-session-send* sess '(#x19 #x02 #xFF)))
       (unless (hash-ref result 'positive)
         (raise-canal-error 'err-unexpected
                            #:detail (hash-ref result 'nrcName "read failed")))
       (hasheq 'ok #t
               'cleared (and (> clear 0) #t)
               'rows (parse-rows (hash-ref result 'payload))
               'phrase (and (> clear 0) (s l 'phrase-dtc-cleared)))))]

  ;; The OBD face (ISO 15031) over the same diagnostic seat — physical
  ;; addressing on the session's pair, requests padded to the classic
  ;; frame. Answers decoded rows (labels, values, units); a mode the
  ;; ECU does not support answers the stable key, never a hang.
  [(POST "api/diag/obd" #:returns GValue)
   (diag-obd [service GInt64] [pid GInt64 0] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define sess (unbox diag-session-box))
       (unless sess (raise-canal-error 'err-diag-closed))
       (define result
         (diag-session-send*
          sess (append (list service pid) (make-list 6 #x00))))
       (unless (hash-ref result 'positive)
         (raise-canal-error 'err-obd-unsupported
                            #:detail (hash-ref result 'nrcName
                                               "ecu refused")))
       (define payload (hash-ref result 'payload))
       (define (row label value [unit #f])
         (hasheq 'label label 'value value 'unit unit))
       (define (obd-code->string b1 b2)
         ;; 2-byte OBD DTC: b1[7:6] class P/C/B/U, b1[5:4] digit 1,
         ;; b1[3:0] digit 2, b2 two hex digits — the display reads the
         ;; nibbles as literal digits (0x0108 reads P0108).
         (define classes "PCBU")
         (format "~a~a~a~a"
                 (string-ref classes
                             (bitwise-and (arithmetic-shift b1 -6) #x03))
                 (bitwise-and (arithmetic-shift b1 -4) #x0F)
                 (bitwise-and b1 #x0F)
                 (~r b2 #:base 16 #:min-width 2 #:pad-string "0")))
       (define rows
         (cond
           [(= service #x01)
            (case pid
              [(#x00)
               ;; four bitmap bytes, pid 1..32 (bit N-1 of byte N/8).
               (list (row (s l 'obd-pids-supported)
                          (format "0x~a"
                                  (string-join
                                   (for/list ([b (in-list (take (cdr payload) 4))])
                                     (define h (number->string b 16))
                                     (if (< (string-length h) 2)
                                         (string-append "0" h) h))
                                   ""))))]
              [(#x01)
               (define a (second payload))
               (list (row (s l 'obd-mil)
                          (if (bitwise-bit-set? a 7)
                              (s l 'obd-mil-on) (s l 'obd-mil-off)))
                     (row (s l 'obd-dtc-count)
                          (bitwise-and a #x0F)))]
              [(#x0C)
               (list (row (s l 'obd-rpm)
                          (/ (+ (* 256 (second payload)) (third payload)) 4)
                          "rpm"))]
              [(#x0D)
               (list (row (s l 'obd-speed) (second payload) "km/h"))]
              [else (list (row (s l 'obd-raw)
                               (bytes->hex (list->bytes payload))))])]
           [(= service #x03)
            ;; payload after the SID: count byte, then 2-byte codes.
            (define n (first payload))
            (define codes
              (for/list ([i (in-range n)])
                (define off (+ 1 (* i 2)))
                (obd-code->string (list-ref payload off)
                                  (list-ref payload (add1 off)))))
            (if (zero? n)
                (list (row (s l 'obd-no-dtcs) #t))
                (for/list ([c codes]) (row (s l 'obd-dtc) c)))]
           [(= service #x04)
            (list (row (s l 'obd-cleared) #t))]
           [(and (= service #x09) (= pid #x02))
            ;; payload after the SID: pid echo, count, then the VIN.
            (list (row "VIN"
                       (list->string
                        (map integer->char (drop payload 2)))))]
           [else (list (row (s l 'obd-raw)
                            (bytes->hex (list->bytes payload))))]))
       (hasheq 'ok #t
               'service service 'pid pid
               'rows rows
               'raw (bytes->hex (list->bytes payload)))))]

  ;; ---- LIN (the P3 body-electronics bus) ------------------------------
  ;; Open the LIN seat: an explicit `path` loads that LDF (the agent
  ;; face); an empty path runs the built-in sample network — the family
  ;; pattern of the sample booting with the app. The virtual master
  ;; polls the LDF's first schedule table; responses come from the
  ;; LDF's signal init values with spec parity and checksums.
  [(POST "api/lin/open" #:returns GValue)
   (lin-open [path GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define raw
         (if (positive? (string-length path))
             (begin
               (unless (file-exists? path)
                 (raise-canal-error 'err-ldf-path #:detail path))
               (with-handlers
                   ([exn:fail?
                     (lambda (e)
                       (raise-canal-error 'err-ldf-parse
                                          #:detail (exn-message e)))])
                 (file->bytes path)))
             (sample-ldf-bytes)))
       (stop-lin-if-active!)
       (define sess
         (with-handlers
             ([exn:fail?
               (lambda (e)
                 (raise-canal-error 'err-ldf-parse
                                    #:detail (exn-message e)))])
           (make-lin-session raw)))
       (set-box! lin-box sess)
       (hasheq 'ok #t
               'lin (lin-session-summary sess)
               'phrase (s l 'phrase-lin-opened))))]

  ;; The seat's status face (session + ring health).
  [(POST "api/lin/state" #:returns GValue)
   (lin-state [lang GString "en"])
   (let ()
     (define sess (unbox lin-box))
     (hasheq 'ok #t
             'open (and sess #t)
             'lin (and sess (lin-session-summary sess))
             'ring (and sess (lin-session-stats sess))))]

  ;; Stop the seat (the master stops polling; the ring freezes).
  [(POST "api/lin/stop" #:returns GValue)
   (lin-stop [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define was-open (and (unbox lin-box) #t))
       (stop-lin-if-active!)
       (hasheq 'ok #t
               'closed (and was-open #t)
               'phrase (s l 'phrase-lin-stopped))))]

  ;; ---- ODX (the diagnostic symbol layer) ------------------------------
  ;; Load an ODX description from an explicit path (the agent face;
  ;; the dialog face can ride a later slice). Pure data: no session,
  ;; survives bus reconnects.
  [(POST "api/odx/open-path" #:returns GValue)
   (odx-open-path [path GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (unless (and (positive? (string-length path)) (file-exists? path))
         (raise-canal-error 'err-odx-path #:detail path))
       (define db
         (with-handlers
             ([exn:fail?
               (lambda (e)
                 (raise-canal-error 'err-odx-parse
                                    #:detail (exn-message e)))])
           (read-odx-bytes (file->bytes path))))
       (set-box! odx-box db)
       (hasheq 'ok #t
               'odx (odx-db-summary db)
               'layers (map odx-layer-short-name (odx-db-layers db))
               'phrase (s l 'phrase-odx-loaded))))]

  ;; The built-in sample description (family pattern: sample boots).
  [(POST "api/odx/load-sample" #:returns GValue)
   (odx-load-sample [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define db (read-odx-bytes (odx-sample-bytes)))
       (set-box! odx-box db)
       (hasheq 'ok #t
               'odx (odx-db-summary db)
               'layers (map odx-layer-short-name (odx-db-layers db))
               'phrase (s l 'phrase-odx-loaded))))]

  ;; The loaded-database state.
  [(POST "api/odx/state" #:returns GValue)
   (odx-state [lang GString "en"])
   (let ()
     (define db (unbox odx-box))
     (hasheq 'ok #t
             'loaded (and db #t)
             'odx (and db (odx-db-summary db))
             'layers (if db (map odx-layer-short-name (odx-db-layers db))
                         '())))]

  ;; A layer's service directory with the static request bytes the
  ;; console sends (dynamic positions ride along for highlighting).
  [(POST "api/odx/services" #:returns GValue)
   (odx-services [layer GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define db (unbox odx-box))
       (unless db (raise-canal-error 'err-odx-empty))
       (define layers (odx-db-layers db))
       (define target
         (or (findf (lambda (l)
                      (equal? (odx-layer-short-name l) layer))
                    layers)
             (and (string=? layer "") (pair? layers) (first layers))))
       (unless target (raise-canal-error 'err-odx-layer #:detail layer))
       (define services
         (for/list ([svc (in-list (odx-layer-services target))])
           (define name (first svc))
           (define-values (bytes* dynamic)
             (with-handlers ([exn:fail? (lambda (_e) (values #f '()))])
               (odx-service-request db (odx-layer-short-name target)
                                    name)))
           (hasheq 'name name
                   'semantic (fourth svc)
                   'request (and bytes* (bytes->hex (list->bytes bytes*)))
                   'dynamic dynamic)))
       (hasheq 'ok #t
               'layer (odx-layer-short-name target)
               'services services)))]

  ;; ---- DoIP (the automotive Ethernet seat) -----------------------------
  ;; Open the seat: connect host:port with routing activation; sim=1
  ;; (default) first brings the built-in simulated entity up on
  ;; loopback at that port and connects to IT — the no-hardware
  ;; story on day one. Independent of the CAN bus and the diag
  ;; session (a different transport, the same console semantics).
  [(POST "api/doip/open" #:returns GValue)
   (doip-open [host GString "127.0.0.1"] [port GInt64 13400]
              [sim GInt64 1] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (stop-doip-if-active!)
       (define real-port
         (if (> sim 0)
             (let ([s (start-simulated-doip-server
                       #:handler doip-sim-handler
                       #:enable-discovery #f)])
               (set-box! doip-sim-box s)
               (simulated-doip-server-listen-port s))
             port))
       (define ch
         (with-handlers
             ([exn:fail?
               (lambda (e)
                 (raise-canal-error 'err-doip-connect
                                    #:detail (exn-message e)))])
           (make-doip-channel host real-port #x0E00 #x0E10)
           ))
       (with-handlers
           ([exn:fail?
             (lambda (e)
               (raise-canal-error 'err-doip-connect
                                  #:detail (exn-message e)))])
         (open-doip-channel! ch))
       (set-box! doip-channel-box ch)
       (hasheq 'ok #t
               'host host 'port real-port
               'sim (and (unbox doip-sim-box) #t)
               'phrase (s l 'phrase-doip-opened))))]

  ;; One UDS request (hex) over the channel — the console contract:
  ;; a negative response is DATA (the NRC code and its ISO name ride
  ;; along), transport errors answer the stable key.
  [(POST "api/doip/send" #:returns GValue)
   (doip-send [request GString ""] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define ch (unbox doip-channel-box))
       (unless ch (raise-canal-error 'err-doip-closed))
       (define payload (hex->bytes request))
       (unless (and payload (positive? (bytes-length payload)))
         (raise-canal-error 'err-bad-hex))
       (define result
         (with-handlers
             ([exn:fail:doip?
               (lambda (e)
                 (raise-canal-error 'err-doip-transport
                                    #:detail (exn-message e)))]
              [(lambda (e) (and (exn:fail? e)
                                (doip-connection-error? e)))
               (lambda (e)
                 (raise-canal-error 'err-doip-transport
                                    #:detail (exn-message e)))])
           (doip-channel-request ch (bytes->list payload))))
       (hasheq 'ok #t
               'request (string-upcase request)
               'positive (uds-response-positive result)
               'service
               (and (uds-response-positive result)
                    (uds-service-name (uds-response-request-sid result)))
               'payload
               (and (uds-response-positive result)
                    (bytes->hex (list->bytes
                                 (uds-response-payload result))))
               'nrc
               (and (not (uds-response-positive result))
                    (uds-response-nrc result))
               'nrcName
               (and (not (uds-response-positive result))
                    (uds-response-nrc result)
                    (nrc-name (uds-response-nrc result))))))]

  ;; The seat's status face.
  [(POST "api/doip/state" #:returns GValue)
   (doip-state [lang GString "en"])
   (let ()
     (define ch (unbox doip-channel-box))
     (hasheq 'ok #t
             'open (and ch #t)
             'sim (and (unbox doip-sim-box) #t)
             'transport (and ch (doip-channel-transport ch))))]

  ;; Close the seat (channel + simulated entity).
  [(POST "api/doip/close" #:returns GValue)
   (doip-close [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define l (norm-lang lang))
       (define was-open (and (unbox doip-channel-box) #t))
       (stop-doip-if-active!)
       (hasheq 'ok #t
               'closed (and was-open #t)
               'phrase (s l 'phrase-doip-closed))))]

  ;; UDP vehicle discovery (best-effort within the window).
  [(POST "api/doip/discover" #:returns GValue)
   (doip-discover [windowMs GInt64 600] [lang GString "en"])
   (let ()
     (define clamped (max 100 (min 5000 (if (exact-positive-integer? windowMs)
                                             windowMs 600))))
     (define identities (doip-client-discover clamped))
     (hasheq 'ok #t
             'entities
             (for/list ([i (in-list identities)])
               (hasheq 'vin (doip-vehicle-identity-vin i)
                       'address (doip-vehicle-identity-logical-address i)
                       'ip (format "~a"
                                   (doip-vehicle-identity-ip-address i))))))]

  ;; LIN frames with seq > after, oldest first — the same cursor
  ;; contract as bus/trace (the views share the polling discipline).
  [(POST "api/lin/trace" #:returns GValue)
   (lin-trace [after GInt64 -1] [limit GInt64 200] [lang GString "en"])
   (guard (norm-lang lang)
     (lambda ()
       (define sess (unbox lin-box))
       (unless sess (raise-canal-error 'err-lin-closed))
       (define clamped
         (max 1 (min 500 (if (exact-positive-integer? limit) limit 200))))
       (define-values (rows next skipped)
         (lin-session-trace sess after clamped))
       (hasheq 'ok #t
               'frames rows
               'next next
               'skipped skipped)))]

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

    ;; ---- multichannel: the connect list is the channel map --------------
    ;; Two virtual channels: the generators run on the first, sends land
    ;; tagged with their channel, and the stats face splits rows per
    ;; (channel, id). Mixed rigs are the CI socketcan legs' business;
    ;; here the virtual half pins the ring-side contract.
    (define mc (bus-connect-channels "virtual,virtual" "en"))
    (check-true (hash-ref mc 'ok))
    (check-equal? (hash-ref mc 'channels) 2)
    (check-true (hash-ref mc 'generatorCh))
    (check-true (andmap (lambda (c) (equal? (hash-ref c 'kind) "virtual"))
                        (hash-ref mc 'channelList)))
    ;; The interfaces face carries the live channel count.
    (check-equal? (hash-ref (bus-interfaces "en") 'channels) 2)
    ;; An empty channel list is a stable error, never a phantom connect.
    (check-equal? (hash-ref (bus-connect-channels "" "en") 'error-key)
                  'err-iface)
    ;; Send on channel 1: the ring says ch 1 (classic and FD both).
    (check-true (hash-ref (bus-send-ch #x404 0 "AB" 1 0 1 0 "en") 'ok))
    (check-true (hash-ref (bus-send-ch #x405 0 (make-string 128 #\a) 1 1 1 0 "en")
                          'ok))
    ;; Bounded wait: a starved CI runner may not have landed the sent
    ;; frames in the ring within any fixed sleep.
    (define-values (mc-f mc-cur _mc)
      (let retry ([n 0])
        (define-values (f c _sk) (vbus-poll rb-bus 0 500))
        (if (or (and (findf (lambda (x) (= (frame-id x) #x404)) f)
                     (findf (lambda (x) (= (frame-id x) #x405)) f))
                (>= n 30))
            (values f c _sk)
            (begin (sleep 0.1) (retry (add1 n))))))
    (check-true (andmap (lambda (f) (= (frame-ch f) 1))
                        (filter (lambda (f) (= (frame-id f) #x404)) mc-f)))
    (check-true (andmap (lambda (f) (and (eq? (frame-kind f) 'fd)
                                         (= (frame-ch f) 1)))
                        (filter (lambda (f) (= (frame-id f) #x405)) mc-f)))
    ;; The generators ride the FIRST virtual channel (index 0).
    (check-true (andmap (lambda (f) (= (frame-ch f) 0))
                        (filter (lambda (f) (= (frame-id f) 100)) mc-f)))
    ;; An out-of-range channel: stable key, nothing lands.
    (check-equal? (hash-ref (bus-send-ch #x404 0 "AB" 9 0 1 0 "en") 'error-key)
                  'err-bad-channel)
    ;; Stats split per (channel, id): 0x404 on ch 1, generators on ch 0.
    (define mts (trace-stats 500000 "en"))
    (check-equal? (hash-ref mts 'channels) 2)
    (check-true (if (findf (lambda (m) (and (= (hash-ref m 'id) #x404)
                                             (= (hash-ref m 'ch) 1)))
                            (hash-ref mts 'ids))
                     #t #f))
    ;; Sequence entries carry ch too (all-or-nothing bounds check).
    (check-true (hash-ref (bus-send-seq
                           (list (hasheq 'id #x301 'ext 0 'data "11"
                                         'delayMs 0 'ch 1))
                           "en")
                          'ok))
    (sleep 0.15)
    (define-values (mc2-f _mc2c _mc2) (vbus-poll rb-bus mc-cur 500))
    (check-true (andmap (lambda (f) (= (frame-ch f) 1))
                        (filter (lambda (f) (= (frame-id f) #x301)) mc2-f)))
    (check-equal? (hash-ref (bus-send-seq
                             (list (hasheq 'id #x301 'ext 0 'data "11"
                                           'delayMs 0 'ch 9))
                             "en") 'error-key)
                  'err-bad-channel)
    ;; Replay declares its own channels from the log: a /3 frame on
    ;; channel 2 replays onto a 3-channel session, tag intact.
    (define mc-log-path (build-path log-dir "mc3.log"))
    (call-with-output-file mc-log-path #:exists 'truncate
      (lambda (p)
        (display "{\"schema\":\"canal.log/3\",\"dbc\":\"demo.dbc\"}\n" p)
        (display "{\"seq\":1,\"ts\":10,\"id\":404,\"ext\":false,\"dlc\":1,\"data\":\"AB\",\"fd\":false,\"brs\":false,\"esi\":false,\"ch\":2}\n" p)
        (display "{\"end\":{\"frames\":1,\"gaps\":0,\"skipped\":0}}\n" p)))
    (define rep3 (replay-start (path->string mc-log-path) "en"))
    (check-true (hash-ref rep3 'ok))
    (check-equal? (hash-ref (bus-interfaces "en") 'channels) 3)
    (sleep 0.15)
    (define-values (rp-f _rp-c _rp) (vbus-poll rb-bus 0 500))
    (check-true (andmap (lambda (f) (= (frame-ch f) 2))
                        (filter (lambda (f) (= (frame-id f) 404)) rp-f)))
    ;; Back to a stopped, single-channel-clean session for later blocks.
    (check-true (hash-ref (bus-stop "en") 'ok))

    ;; ---- diagnostics console (the P3 face over the ring) ---------------
    ;; The full story on the virtual bus: open with the sim ECU, a
    ;; session-control exchange, a DID read, a negative answer with its
    ;; ISO name, lifecycle honesty on close and re-open.
    (check-true (hash-ref (bus-connect-iface "en" "virtual") 'ok))
    (define d-open (diag-open #x7E0 #x7E8 0 8 1 "en"))
    (check-true (hash-ref d-open 'ok))
    (check-true (hash-ref d-open 'sim))
    (define d-sess (diag-send "1003" "en"))
    (check-true (hash-ref d-sess 'positive))
    (check-equal? (hash-ref d-sess 'service) "DiagnosticSessionControl")
    (define d-vin (diag-send "22F190" "en"))
    (check-true (hash-ref d-vin 'positive))
    (check-true (regexp-match? #rx"CANALSIM"
                               (bytes->string/latin-1
                                (hex->bytes (hash-ref d-vin 'payload)))))
    ;; A negative response is data: the NRC and its ISO name ride along.
    (define d-neg (diag-send "22F111" "en"))
    (check-false (hash-ref d-neg 'positive))
    (check-equal? (hash-ref d-neg 'nrcName) "requestOutOfRange")
    ;; State says the session is live; bad hex is refused.
    (check-true (hash-ref (diag-state "en") 'open))
    (check-equal? (hash-ref (diag-send "XYZ" "en") 'error-key) 'err-bad-hex)
    ;; The DTC fault memory: three canned codes with ISO statuses; the
    ;; mask read decodes the bits; clear moves every status to 0x50.
    (define dtc1 (diag-dtc 0 "en"))
    (check-true (hash-ref dtc1 'ok))
    (check-equal? (length (hash-ref dtc1 'rows)) 3)
    (define dtc-row1 (first (hash-ref dtc1 'rows)))
    (check-equal? (hash-ref dtc-row1 'code) "0x010870")
    (check-equal? (hash-ref dtc-row1 'status) #x2F)
    (check-true (if (regexp-match? "TF" (hash-ref dtc-row1 'statusText)) #t #f))
    (check-equal? (hash-ref dtc-row1 'name)
                  "Motor position sensor plausibility")
    (define dtc2 (diag-dtc 1 "en"))
    (check-true (hash-ref dtc2 'ok))
    (check-true (hash-ref dtc2 'cleared))
    (for ([row (hash-ref dtc2 'rows)])
      (check-equal? (hash-ref row 'status) #x50))
    ;; OBD over the same seat: MIL status, stored codes in P-form,
    ;; the VIN, and clear-through-mode-04 coherence.
    (define obd-open2 (diag-open #x7E0 #x7E8 0 8 1 "en"))
    (check-true (hash-ref obd-open2 'ok))
    (define obd-mil (diag-obd 1 1 "en"))
    (check-true (hash-ref obd-mil 'ok))
    (check-true (if (findf (lambda (r)
                             (and (equal? (hash-ref r 'label)
                                          (s "en" 'obd-mil))
                                  (equal? (hash-ref r 'value)
                                          (s "en" 'obd-mil-off))))
                           (hash-ref obd-mil 'rows))
                    #t #f))
    (define obd-dtcs (diag-obd 3 0 "en"))
    (check-true (hash-ref obd-dtcs 'ok))
    (check-true (if (findf (lambda (r)
                             (equal? (hash-ref r 'value) "P0108"))
                           (hash-ref obd-dtcs 'rows))
                    #t #f))
    (define obd-vin (diag-obd 9 2 "en"))
    (check-true (hash-ref obd-vin 'ok))
    (check-true (if (findf (lambda (r)
                             (equal? (hash-ref r 'value) "CANALSIM000001"))
                           (hash-ref obd-vin 'rows))
                    #t #f))
    (define obd-clear (diag-obd 4 0 "en"))
    (check-true (hash-ref obd-clear 'ok))
    (define obd-after (diag-obd 3 0 "en"))
    (check-true (if (findf (lambda (r)
                             (equal? (hash-ref r 'label)
                                     (s "en" 'obd-no-dtcs)))
                           (hash-ref obd-after 'rows))
                    #t #f))
    ;; An unsupported mode answers the stable key.
    (check-equal? (hash-ref (diag-obd 2 0 "en") 'error-key)
                  'err-obd-unsupported)
    ;; ---- ODX symbol layer --------------------------------------------
    ;; The sample description loads, lists its layer and services,
    ;; encodes static requests, reports dynamic positions; a missing
    ;; database or layer answers the stable keys.
    (define ox-s (odx-load-sample "en"))
    (check-true (hash-ref ox-s 'ok))
    (check-equal? (hash-ref ox-s 'layers) '("DoorBase"))
    (define ox-dir (odx-services "" "en"))
    (check-true (hash-ref ox-dir 'ok))
    (check-equal? (hash-ref ox-dir 'layer) "DoorBase")
    (define ox-read (findf (lambda (x)
                             (equal? (hash-ref x 'name) "ReadVIN"))
                           (hash-ref ox-dir 'services)))
    (check-true (and ox-read #t))
    (check-equal? (hash-ref ox-read 'request) "22F190")
    (check-equal? (hash-ref ox-read 'dynamic) '())
    (define ox-write (findf (lambda (x)
                              (equal? (hash-ref x 'name) "WriteDID"))
                            (hash-ref ox-dir 'services)))
    (check-equal? (hash-ref ox-write 'request) "2EF19000")
    (check-equal? (hash-ref ox-write 'dynamic) '(3))
    ;; The database survives bus cycles; state says loaded.
    (check-true (hash-ref (odx-state "en") 'loaded))
    (check-equal? (hash-ref (odx-open-path "/no/such.odx" "en") 'error-key)
                  'err-odx-path)
    (check-equal? (hash-ref (odx-services "Nope" "en") 'error-key)
                  'err-odx-layer)
    ;; ---- DoIP seat --------------------------------------------------------
    ;; The no-hardware story: the built-in entity on loopback, the
    ;; same canned answers as the CAN-side sim ECU, over the family
    ;; doip package's channel.
    (define dp-open (doip-open "127.0.0.1" 13400 1 "en"))
    (check-true (hash-ref dp-open 'ok))
    (check-true (hash-ref dp-open 'sim))
    (define dp-vin (doip-send "22F190" "en"))
    (check-true (hash-ref dp-vin 'positive))
    (check-true (if (regexp-match? "43414E414C53494D"
                                   (string-upcase
                                    (hash-ref dp-vin 'payload "")))
                    #t #f))
    (define dp-dtc (doip-send "1902FF" "en"))
    (check-true (hash-ref dp-dtc 'positive))
    ;; the payload rides AFTER the response SID: 02 FF + codes.
    (check-true (if (regexp-match? "^02FF010870"
                                   (string-upcase
                                    (hash-ref dp-dtc 'payload "")))
                    #t #f))
    ;; A negative response is data; transport closed answers the key.
    (define dp-neg (doip-send "22F111" "en"))
    (check-false (hash-ref dp-neg 'positive))
    (check-equal? (hash-ref dp-neg 'nrcName) "requestOutOfRange")
    (check-true (hash-ref (doip-state "en") 'open))
    (check-equal? (hash-ref (doip-send "XYZ" "en") 'error-key)
                  'err-bad-hex)
    (check-true (hash-ref (doip-close "en") 'ok))
    (check-false (hash-ref (doip-state "en") 'open))
    (check-equal? (hash-ref (doip-send "22F190" "en") 'error-key)
                  'err-doip-closed)
    (check-true (hash-ref (diag-close "en") 'ok))
    ;; Replacing a session is the one-seat contract.
    (check-true (hash-ref (diag-open #x7E0 #x7E8 0 8 1 "en") 'ok))
    (check-true (hash-ref (diag-close "en") 'ok))
    (check-false (hash-ref (diag-state "en") 'open))
    (check-equal? (hash-ref (diag-send "1003" "en") 'error-key)
                  'err-diag-closed)
    (check-equal? (hash-ref (diag-dtc 0 "en") 'error-key)
                  'err-diag-closed)
    ;; A stopped bus reaps the diagnostic session with itself.
    (check-true (hash-ref (bus-stop "en") 'ok))
    (check-false (hash-ref (diag-state "en") 'open))
    (check-equal? (hash-ref (diag-open #x7E0 #x7E8 0 8 1 "en") 'error-key)
                  'err-not-running)

    ;; ---- LIN seat (the body-electronics bus, independent ring) ---------
    ;; The sample network boots on the empty path; the master polls its
    ;; schedule; checksums verify; the seat survives a CAN reconnect
    ;; (a LIN is not a CAN); stop freezes the ring; bad paths are
    ;; stable errors.
    (define l-open (lin-open "" "en"))
    (check-true (hash-ref l-open 'ok))
    (check-equal? (hash-ref (hash-ref (hash-ref l-open 'lin) 'ldf) 'master)
                  "CEM")
    ;; Bounded wait for the schedule to flow (starved runners again).
    (define l-t
      (let retry ([n 0])
        (define t (lin-trace -1 100 "en"))
        (if (or (> (length (hash-ref t 'frames)) 2) (>= n 40) )
            t
            (begin (sleep 0.1) (retry (add1 n))))))

    (check-true (hash-ref l-t 'ok))
    (check-true (> (length (hash-ref l-t 'frames)) 2))
    ;; Every row's checksum verifies against its protected id.
    (for ([row (hash-ref l-t 'frames)])
      (check-true
       (lin-checksum-ok? (hash-ref row 'protectedId)
                         (bytes->list (hex->bytes (hash-ref row 'data)))
                         (hash-ref row 'checksum)
                         (string->symbol (hash-ref row 'kind)))))
    ;; Cursor discipline: the next page continues from `next`.
    (define l-t2 (lin-trace (hash-ref l-t 'next) 100 "en"))
    (check-true (>= (hash-ref l-t2 'next) (hash-ref l-t 'next)))
    ;; The seat is independent of the CAN bus lifecycle.
    (check-true (hash-ref (bus-connect-iface "en" "virtual") 'ok))
    (check-true (hash-ref (bus-stop "en") 'ok))
    (check-true (hash-ref (lin-state "en") 'open))
    ;; Stop closes the seat; trace then answers the stable key (the
    ;; ring-freeze contract itself lives in the linface tests).
    (check-true (hash-ref (lin-stop "en") 'ok))
    (check-false (hash-ref (lin-state "en") 'open))
    (check-equal? (hash-ref (lin-trace -1 100 "en") 'error-key)
                  'err-lin-closed)
    ;; A bad path is a stable error, never a crash.
    (check-equal? (hash-ref (lin-open "/no/such/file.ldf" "en") 'error-key)
                  'err-ldf-path)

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
