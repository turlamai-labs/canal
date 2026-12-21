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
         diag/transport/can-bus
         diag/uds/protocol
         "bus.rkt"
         "diagbus.rkt")

(provide make-diag-session
         diag-session?
         diag-session-send
         diag-session-close
         start-sim-ecu!
         stop-sim-ecu!)

;; tester-view / ecu-side-view: the two adapter views; client: the UDS
;; client pair; open?: session lifecycle.
(struct diag-session (tester-view endpoint client) #:transparent)

(define (make-diag-session bus ch send! [dlen 8])
  ;; send! is the engine's write face for this channel (id, ext, bytes).
  (define view (make-canal-diag-bus bus ch send! "diag-tester"))
  (can-bus-open! view)
  (define opts (isotp-options 0 0 1000 0.002 dlen))
  (define ep (make-isotp-endpoint view #x7E0 #x7E8 opts))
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
(define (diag-session-send s request-bytes)
  (with-handlers
      ([exn:fail:uds?
        (lambda (e)
          (hasheq 'positive #f
                  'nrc (exn:fail:uds-nrc e)
                  'nrcName (and (exn:fail:uds-nrc e)
                                (nrc-name (exn:fail:uds-nrc e)))
                  'detail (exn-message e)))])
    (define sid (and (pair? request-bytes) (first request-bytes)))
    (define payload
      (uds-require-positive (diag-session-client s) request-bytes))
    (hasheq 'positive #t
            'service (and sid (uds-service-name sid))
            'payload payload)))

;; ---- the built-in simulated ECU ------------------------------------------------
;; Canned by design: VIN-ish DID, one DTC, seed/key with the test key.
;; The DTC clears and does not come back until the next session —
;; honest for a simulator, documented as such.

(define sim-vin
  (map char->integer (string->list "CANALSIM000001")))

(struct sim-ecu (view endpoint cust) #:transparent)

(define (start-sim-ecu! bus ch send! [dlen 8])
  (define view (make-canal-diag-bus bus ch send! "diag-sim-ecu"))
  (can-bus-open! view)
  (define opts (isotp-options 0 0 1000 0.002 dlen))
  (define ep (make-isotp-endpoint view #x7E8 #x7E0 opts))
  (define seed-box (box #f))
  (define dtc-box (box #t))
  (define cust (make-custodian))
  (define thd
    (parameterize ([current-custodian cust])
      (thread
       (lambda ()
         (let serve ()
           (define req (isotp-endpoint-receive! ep))
           (define reply
             (cond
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
               [(and (= (length req) 3) (= (first req) #x19))
                (if (unbox dtc-box)
                    (list #x59 #x02 #x2F #x01 #x08 #x70 #x2F)
                    (list #x59 #x02 #x00))]
               [(equal? req (list #x14 #xFF #xFF #xFF))
                (set-box! dtc-box #f)
                (list #x54)]
               [(= (first req) #x22) (list #x7F #x22 #x31)]
               [else (list #x7F (first req) #x11)]))
           (isotp-endpoint-send! ep reply)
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
