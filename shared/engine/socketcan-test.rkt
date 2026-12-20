#lang racket/base

;; SocketCAN contract tests. The frame codec is pure byte arithmetic and
;; runs everywhere; the socket legs need Linux with a vcan interface (the
;; CI matrix sets vcan0 up on the ubuntu leg) and print one honest skip
;; line anywhere else — a skipped leg is a no-op, never a silent pass of
;; what was not exercised.

(require rackunit
         racket/list
         "bus.rkt"
         "frame.rkt"
         "socketcan.rkt")

;; ---- frame codec (everywhere) -----------------------------------------------

;; Standard id #x123, 8 bytes: little-endian id, dlc, data, zero padding.
(check-equal? (make-can-frame-bytes #x123 (bytes 1 2 3 4 5 6 7 8))
              (bytes #x23 #x01 #x00 #x00 #x08
                     #x01 #x02 #x03 #x04 #x05 #x06 #x07 #x08
                     #x00 #x00 #x00))
;; Extended id #x1ABCDEF sets CAN_EFF_FLAG: can_id 0x81ABCDEF, bytes EF CD AB 81.
(check-equal? (make-can-frame-bytes #x1ABCDEF (bytes #xDE #xAD) #:extended? #t)
              (bytes #xEF #xCD #xAB #x81 #x02 #xDE #xAD
                     #x00 #x00 #x00 #x00 #x00 #x00 #x00 #x00 #x00))
;; More than 8 data bytes is a codec error (classic CAN).
(check-exn exn:fail?
           (lambda () (make-can-frame-bytes 1 (make-bytes 9))))

;; Roundtrips: standard, extended, short payload.
(let ([b (make-can-frame-bytes #x456 (bytes #xAA #xBB #xCC))])
  (define-values (id ext? dlc data) (parse-can-frame b))
  (check-equal? id #x456)
  (check-false ext?)
  (check-equal? dlc 3)
  (check-equal? data (bytes #xAA #xBB #xCC)))
(let ([b (make-can-frame-bytes #x1ABCDEF (bytes #xDE #xAD) #:extended? #t)])
  (define-values (id ext? dlc data) (parse-can-frame b))
  (check-equal? id #x1ABCDEF)
  (check-true ext?)
  (check-equal? dlc 2)
  (check-equal? data (bytes #xDE #xAD)))

;; ---- platform honesty ----------------------------------------------------------

(check-equal? (can-supported?) (eq? (system-type 'os) 'linux))
;; Off Linux the inventory is empty by construction (and opening raises).
(unless (can-supported?)
  (check-equal? (can-interfaces) '())
  (check-exn exn:fail? (lambda () (socketcan-open! "vcan0"))))

;; ---- socket legs (Linux + vcan0) -----------------------------------------------

(define vcan0?
  (and (can-supported?) (directory-exists? "/sys/class/net/vcan0")))

(cond
  [(not vcan0?)
   (displayln "skip: SocketCAN socket legs need Linux + vcan0 (CI provides it)")]
  [else
   (check-true (if (member "vcan0" (can-interfaces)) #t #f))

   ;; Round trip through the real kernel: a second socket writes, the
   ;; engine reader receives into the same ring the trace polls. This is
   ;; the P1 hardware-adjacent leg exercised without hardware.
   (define bus (make-vbus #:capacity 64))
   (define thd (socketcan-start! bus "vcan0"))
   (check-true (vbus-running? bus))
   (define w (socketcan-open! "vcan0"))
   (socketcan-send! w #x100 (bytes #x11 #x22))
   (socketcan-send! w #x201 (bytes #xDE #xAD #xBE #xEF))
   (socketcan-send! w #x1ABCDEF (bytes #x55) #:extended? #t)

   (define deadline (+ (current-inexact-milliseconds) 2000))
   (define got '())
   (let loop ()
     (define-values (frames next skipped) (vbus-poll bus 0 100))
     (set! got (append got frames))
     (unless (or (>= (length got) 3)
                 (> (current-inexact-milliseconds) deadline))
       (sleep 0.05)
       (loop)))
   (check-equal? (length got) 3)
   (check-equal? (map frame-id got) (list #x100 #x201 #x1ABCDEF))
   (check-equal? (map frame-data got)
                 (list (bytes #x11 #x22)
                       (bytes #xDE #xAD #xBE #xEF)
                       (bytes #x55)))
   (check-true (frame-extended? (third got)))
   (check-false (frame-extended? (first got)))

   ;; vbus-stop! reaps the reader like any generator (no half-open state).
   (vbus-stop! bus)
   (check-false (vbus-running? bus))
   (socketcan-close! w)

   ;; A nonexistent interface answers a clean exn.
   (check-exn exn:fail? (lambda () (socketcan-open! "canX")))])
