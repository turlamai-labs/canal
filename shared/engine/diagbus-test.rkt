#lang racket/base

;; The family-diagnostics binding over Canal's ring: ISO-TP endpoints
;; through the adapter (pull ring -> push listeners), a full UDS
;; transaction over the virtual bus, multi-frame payloads both ways, and
;; FD data lengths — the P3 no-hardware story on Canal's own engine.

(module+ test
  (require diag/isotp/codec
           diag/isotp/endpoint
           diag/transport/can-bus
           diag/uds/protocol
           racket/list
           rackunit
           "bus.rkt"
           "diagbus.rkt"
           "frame.rkt")

  (define (byte-list n) (for/list ([i (in-range n)]) (modulo (* i 7) 256)))

  ;; One ring, one channel, two adapter views (each endpoint needs its
  ;; own listener slot), sends land in the ring tagged with ch.
  (define (make-views bus ch [dlen 8])
    (define (send-on-ring id extended? data)
      (vbus-push! bus id data
                  #:extended? extended?
                  #:ch ch
                  #:kind (if (> (bytes-length data) 8) 'fd 'classic)))
    (define opts (isotp-options 0 0 1000 0.002 dlen))
    (define tester-view (make-canal-diag-bus bus ch send-on-ring "tester"))
    (define ecu-view (make-canal-diag-bus bus ch send-on-ring "ecu"))
    (can-bus-open! tester-view)
    (can-bus-open! ecu-view)
    (values (make-isotp-endpoint tester-view #x7E0 #x7E8 opts)
            (make-isotp-endpoint ecu-view #x7E8 #x7E0 opts)
            tester-view
            ecu-view))

  (test-case "ISO-TP single and multi frame over the ring"
    (define bus (make-vbus #:capacity 1024))
    (define-values (tester ecu _tv _ev) (make-views bus 0))
    (thread (lambda () (isotp-endpoint-send! ecu (byte-list 300))))
    (isotp-endpoint-send! tester '(#x22 #xF1 #x90))
    (check-equal? (isotp-endpoint-receive! ecu) '(#x22 #xF1 #x90))
    (define got (isotp-endpoint-receive! tester))
    (check-equal? (length got) 300)
    ;; The ring really carried the traffic (one engine, one truth):
    (define-values (all _c _s) (vbus-poll bus 0 2000))
    (check-true (>= (length all) 40))
    ;; ...and every retained frame is tagged with the adapter's channel.
    (check-true (andmap (lambda (f) (= (frame-ch f) 0)) all)))

  (test-case "channel separation: the diagnostic pair rides ch 2"
    (define bus (make-vbus #:capacity 1024))
    (define-values (tester ecu _tv _ev) (make-views bus 2))
    (isotp-endpoint-send! tester '(#x10 #x03))
    (check-equal? (isotp-endpoint-receive! ecu) '(#x10 #x03))
    (define-values (all _c _s) (vbus-poll bus 0 200))
    (check-true (andmap (lambda (f) (= (frame-ch f) 2)) all)))

  (test-case "a full UDS transaction over the virtual bus"
    (define bus (make-vbus #:capacity 2048))
    (define-values (tester ecu _tv _ev) (make-views bus 0))
    ;; A minimal UDS responder on the ECU side: session control answers
    ;; its positive echo; DID 0xF190 answers a 200-byte payload (forcing
    ;; ISO-TP multi-frame on the response path).
    (thread
     (lambda ()
       (let serve ()
         (define req (isotp-endpoint-receive! ecu))
         (define response
           (cond
             [(and (pair? req) (= (first req) #x10)) (list #x50 (second req))]
             [(and (pair? req) (= (first req) #x22)) (cons #x62 (byte-list 200))]
             [else (list #x7F (first req) #x11)]))
         (isotp-endpoint-send! ecu response)
         (serve))))
    (define client
      (make-uds-client
       (lambda (req cancel) (isotp-endpoint-send! tester req #:cancel cancel))
       (lambda (cancel poll) (isotp-endpoint-receive! tester #:cancel cancel))))
    (check-equal? (uds-require-positive client
                                        (uds-diagnostic-session
                                         uds-session-extended))
                  '(#x03))
    ;; require-positive answers the payload AFTER the response SID;
    ;; the canned responder sends 200 data bytes for the DID.
    (define did (uds-require-positive client (uds-read-did #xF190)))
    (check-equal? (length did) 200)
    (check-equal? (take did 4) (list 0 7 14 21)))

  (test-case "FD data lengths ride the unified frame model"
    (define bus (make-vbus #:capacity 2048))
    (define-values (tester ecu _tv _ev) (make-views bus 0 64))
    (thread (lambda () (isotp-endpoint-send! ecu (byte-list 500))))
    (isotp-endpoint-send! tester (byte-list 40))
    (check-equal? (length (isotp-endpoint-receive! ecu)) 40)
    (check-equal? (length (isotp-endpoint-receive! tester)) 500)
    ;; The ring saw FD frames: 64-byte data frames ride kind 'fd.
    ;; (Flow-control frames emit at the classic 8 bytes — the endpoint's
    ;; heritage behavior; both are legal on the wire.)
    (define-values (all _c _s) (vbus-poll bus 0 2000))
    (check-true (andmap (lambda (f) (>= (frame-dlc f) 8)) all))
    (check-true (if (findf (lambda (f) (> (frame-dlc f) 8)) all) #t #f)))

  (test-case "dispose stops the pump"
    (define bus (make-vbus #:capacity 256))
    (define-values (_t _e tester-view ecu-view) (make-views bus 0))
    (check-true (canal-diag-bus-pump-alive? tester-view))
    (can-bus-dispose! tester-view)
    (check-false (canal-diag-bus-pump-alive? tester-view))
    (can-bus-dispose! ecu-view)))
