#lang racket/base

;; The diagnostic session face: one tester endpoint over the engine's
;; ring (through diagbus), a UDS client on top of it, and the built-in
;; simulated ECU so the console tells a story on the very first run
;; (family pattern: the sample boots with the app).
;;
;; One workbench seat, one diagnostic session at a time (the console is
;; a seat, not a rack). The sim ECU is honest about being canned: a
;; fixed DID store, a canned DTC, seed/key with a published test key.
;; Real ECUs answer through the same face on a socketcan channel.

(require racket/format
         racket/list
         diag/isotp/codec
         diag/isotp/endpoint
         diag/support
         diag/transport/can-bus
         diag/uds/protocol
         "bus.rkt"
         "diagbus.rkt")

(provide make-diag-session
         diag-session?
         diag-session-send
         diag-session-close
         start-sim-ecu!
         stop-sim-ecu!
         sim-dtc-names)

;; tester-view / ecu-side-view: the two adapter views; client: the UDS
;; client pair; open?: session lifecycle.
(struct diag-session (tester-view endpoint client) #:transparent)

(define (make-diag-session bus ch send! [dlen 8] [tx-id #x7E0] [rx-id #x7E8])
  ;; send! is the engine's write face for this channel (id, ext, bytes);
  ;; tx/rx are the diagnostic pair the seat speaks (classic defaults).
  (define view (make-canal-diag-bus bus ch send! "diag-tester"))
  (can-bus-open! view)
  (define opts (isotp-options 0 0 1000 0.002 dlen))
  (define ep (make-isotp-endpoint view tx-id rx-id opts))
  (define client
    (make-uds-client
     (lambda (req cancel) (isotp-endpoint-send! ep req #:cancel cancel))
     (lambda (cancel poll) (isotp-endpoint-receive! ep #:cancel cancel))))
  (diag-session view ep client))

(define (diag-session-close s)
  (can-bus-dispose! (diag-session-tester-view s))
  (isotp-endpoint-dispose! (diag-session-endpoint s)))

;; One request through the client. Answers a response hash (the route's
;; truth): positive with the payload-after-SID hex, or the NRC code and
;; its ISO name — a negative response is DATA for the console, never an
;; error (the seat shows what the ECU said).
;;
;; The receive wait carries the caller's deadline: uds-send's timing is
;; advisory, the endpoint's receive has none of its own, so a lost
;; response would spin forever. A cancel token enforces the P2+P2*
;; budget; expiry raises the family's neutral exn:diag (the product
;; wraps it into its stable key at the route boundary).
(define diag-response-timeout-ms 6000)

(define (diag-session-send s request-bytes)
  (define cancel (make-cancel-token))
  (define killer
    (thread
     (lambda ()
       (sleep (/ diag-response-timeout-ms 1000.0))
       (cancel-token! cancel))))
  (define result
    (with-handlers
        ([exn:diag:cancelled?
          (lambda (_e)
            (raise (exn:diag
                    (format "No diagnostic response within ~a ms."
                            diag-response-timeout-ms)
                    (current-continuation-marks))))]
         [exn:fail:uds?
          (lambda (e)
            (hasheq 'positive #f
                    'nrc (exn:fail:uds-nrc e)
                    'nrcName (and (exn:fail:uds-nrc e)
                                  (nrc-name (exn:fail:uds-nrc e)))
                    'detail (exn-message e)))])
      (define sid (and (pair? request-bytes) (first request-bytes)))
      (define payload
        (uds-require-positive (diag-session-client s) request-bytes
                              #:cancel cancel))
      (hasheq 'positive #t
              'service (and sid (uds-service-name sid))
              'payload payload)))
  (kill-thread killer)
  result)

;; ---- the built-in simulated ECU ------------------------------------------------
;; Canned by design: VIN-ish DID, a three-entry DTC memory with real
;; status bits, seed/key with the test key. The DTCs clear (statuses
;; go to the post-clear state) and do not come back until the next
;; session — honest for a simulator, documented as such.

(define sim-vin
  (map char->integer (string->list "CANALSIM000001")))

;; OBD (ISO 15031) modes the sim answers over the same physical pair —
;; requests arrive padded to the classic frame; replies carry the mode
;; +0x40 echo. Mode 03 reports the DTC store's active entries in the
;; 2-byte OBD form (the UDS 3-byte code's first two bytes ARE the OBD
;; code for the P/C/B/U classes); mode 01 01 answers MIL off and the
;; store's active count; RPM/speed are canned constants (an ECU at
;; rest on a bench tells 0 and 0 — honest for a simulator).
(define obd-supported-pids '(#x00 #x01 #x0C #x0D))

(define (obd-pid-supported? pid)
  (and (memq pid obd-supported-pids) #t))

(define (obd-pid-bitmap)
  ;; 4 data bytes, one bit per pid 1..32 (bit for pid N = byte N/8+1).
  (for/fold ([bs (make-bytes 4 0)])
            ([pid (in-list (cdr obd-supported-pids))])
    (bytes-set! bs (quotient (sub1 pid) 8)
                (bitwise-ior (bytes-ref bs (quotient (sub1 pid) 8))
                             (arithmetic-shift 1 (remainder (sub1 pid) 8))))
    bs))

(define obd-visible-mask #x0D)
;; OBD-visible = failed, pending or confirmed (the latent post-clear
;; entries do not ride the OBD report).

(define (sim-obd-reply req dtcs-box)
  ;; Prefix matching: the client may pad the request to 8 bytes.
  (define mode (and (pair? req) (first req)))
  (define pid (and (pair? req) (>= (length req) 2) (second req)))
  (define (active-dtcs)
    (filter (lambda (e)
              (not (zero? (bitwise-and (cdr e) obd-visible-mask))))
            (unbox dtcs-box)))
  (cond
    ;; Mode 01: current data.
    [(and (= mode #x01) (= pid #x00))
     (cons #x41 (cons #x00 (bytes->list (obd-pid-bitmap))))]
    [(and (= mode #x01) (= pid #x01))
     ;; byte A: MIL off, DTC count in the low nibble.
     (list #x41 #x01 (bitwise-and #x0F (length (active-dtcs)))
           #x00 #x00 #x00)]
    [(and (= mode #x01) (= pid #x0C))
     ;; RPM = ((A*256)+B)/4; the sim answers 0 (a bench ECU at rest).
     (list #x41 #x0C #x00 #x00)]
    [(and (= mode #x01) (= pid #x0D))
     (list #x41 #x0D #x00)]
    [(and (= mode #x01) (obd-pid-supported? pid))
     (list #x41 pid #x00 #x00 #x00 #x00)]
    ;; Mode 03: stored DTCs, 2-byte OBD form.
    [(= mode #x03)
     (cons #x43
           (cons (length (active-dtcs))
                 (append-map (lambda (e)
                               (list (arithmetic-shift (car e) -16)
                                     (bitwise-and #xFF
                                                  (arithmetic-shift
                                                   (car e) -8))))
                             (active-dtcs))))]
    ;; Mode 04: clear — same store as the UDS clear.
    [(= mode #x04)
     (set-box! dtcs-box
               (for/list ([e (in-list (unbox dtcs-box))])
                 (cons (car e) #x50)))
     (list #x44)]
    ;; Mode 09 02: VIN (17 bytes, ISO-TP multi-frame on the wire).
    [(and (= mode #x09) (= pid #x02))
     (cons #x49 (cons #x02 (cons #x01 sim-vin)))]
    [else #f]))

;; The DTC memory: an ordered (code . status) list. Status bits are
;; the ISO 14229 DTC status byte. Post-clear state is #x50 (neither
;; test completed since clear / this cycle).
(define sim-dtcs-initial
  (list (cons #x010870 #x2F)   ; active: failed + this cycle + pending
        (cons #x020911 #x28)   ; stored: confirmed, not failing now
        (cons #x03041A #x50))) ; latent: never ran this cycle

;; Engine-side names for the canned codes (only the sim's rows carry
;; them; a real ECU answers codes and statuses alone).
(define sim-dtc-names
  (hash #x010870 "Motor position sensor plausibility"
        #x020911 "Battery voltage out of range"
        #x03041A "Seat mirror adjustment stalled"))

(define (dtc-code-bytes code)
  (list (arithmetic-shift code -16)
        (bitwise-and #xFF (arithmetic-shift code -8))
        (bitwise-and #xFF code)))

(struct sim-ecu (view endpoint cust) #:transparent)

(define (start-sim-ecu! bus ch send! [dlen 8])
  (define view (make-canal-diag-bus bus ch send! "diag-sim-ecu"))
  (can-bus-open! view)
  (define opts (isotp-options 0 0 1000 0.002 dlen))
  (define ep (make-isotp-endpoint view #x7E8 #x7E0 opts))
  (define seed-box (box #f))
  (define dtcs-box (box sim-dtcs-initial))
  (define cust (make-custodian))
  (define thd
    (parameterize ([current-custodian cust])
      (thread
       (lambda ()
         (let serve ()
           ;; One failed transaction (a late flow control, a dropped
           ;; frame) must not kill the ECU: skip it, keep serving — a
           ;; simulator that dies silently is dishonest, one that drops
           ;; a bad exchange is not.
           (with-handlers
               ([exn:fail?
                 (lambda (_e) (serve))])
             (define req (isotp-endpoint-receive! ep))
             (define reply
               (cond
                 ;; OBD modes answer over the same pair (prefix match:
                 ;; the client may pad to the classic frame).
                 [(sim-obd-reply req dtcs-box)]
                 [(not (pair? req)) (list #x7F #x00 #x13)]
                 [(equal? req (list #x10 #x01)) (list #x50 #x01 #x00 #x00 #x00)]
                 [(equal? req (list #x10 #x03)) (list #x50 #x03 #x00 #x19 #x01 #xF4)]
                 [(equal? req (list #x3E #x00)) (list #x7E #x00)]
                 [(equal? req (list #x11 #x01)) (list #x51 #x01)]
                 [(equal? req (list #x22 #xF1 #x90))
                  (cons #x62 (append '(#xF1 #x90) sim-vin))]
                 [(equal? req (list #x27 #x01))
                  (define seed '(#x12 #x34 #x56 #x78))
                  (set-box! seed-box seed)
                  (cons #x67 (cons #x01 seed))]
                 [(and (= (length req) 6) (= (first req) #x27) (= (second req) #x02))
                  (define key (list-tail req 2))
                  (if (equal? key (sim-key (unbox seed-box)))
                      (list #x67 #x02)
                      (list #x7F #x27 #x35))]
                 ;; ReadDTCInformation 0x02: report by status mask.
                 [(and (= (length req) 3) (= (first req) #x19)
                       (= (second req) #x02))
                  (define mask (third req))
                  (define rows
                    (filter (lambda (e)
                              (not (zero? (bitwise-and (cdr e) mask))))
                            (unbox dtcs-box)))
                  (cons #x59
                        (cons #x02
                              (cons #xFF
                                    (append-map
                                     (lambda (e)
                                       (append (dtc-code-bytes (car e))
                                               (list (cdr e))))
                                     rows))))]
                 ;; ReadDTCInformation 0x0A: report supported DTCs.
                 [(equal? req (list #x19 #x0A))
                  (cons #x59
                        (cons #x0A
                              (append-map
                               (lambda (e)
                                 (append (dtc-code-bytes (car e))
                                         (list (cdr e))))
                               (unbox dtcs-box))))]
                 [(and (= (first req) #x19))
                  (list #x7F #x19 #x12)]
                 ;; ClearDiagnosticInformation: all statuses to post-clear.
                 [(equal? req (list #x14 #xFF #xFF #xFF))
                  (set-box! dtcs-box
                            (for/list ([e (in-list (unbox dtcs-box))])
                              (cons (car e) #x50)))
                  (list #x54)]
                 [(= (first req) #x22) (list #x7F #x22 #x31)]
                 [else (list #x7F (first req) #x11)]))
             (isotp-endpoint-send! ep reply))
           (serve))))))
  (void thd)
  (sim-ecu view ep cust))

;; The published test key: each seed byte incremented — a stand-in for
;; the vendor algorithm (the sim publishes its arithmetic; real ECUs do
;; not, which is the point of security access).
(define (sim-key seed)
  (and seed (map (lambda (b) (modulo (add1 b) 256)) seed)))

(define (stop-sim-ecu! ecu)
  (custodian-shutdown-all (sim-ecu-cust ecu))
  (isotp-endpoint-dispose! (sim-ecu-endpoint ecu))
  (can-bus-dispose! (sim-ecu-view ecu)))
