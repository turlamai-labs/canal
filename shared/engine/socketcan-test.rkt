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

;; ---- FD codec (everywhere) ------------------------------------------------------

;; 64 bytes with BRS: len rides raw (the kernel decodes the on-wire
;; DLC codes), flags byte carries BRS|ESI.
(define fd64 (make-bytes 64 #xAB))
(check-exn exn:fail? (lambda () (make-canfd-frame-bytes 1 (make-bytes 65))))
(let ([b (make-canfd-frame-bytes #x1FD1000 fd64 #:extended? #t #:brs #t #:esi #t)])
  (define-values (id ext? len data fd? brs esi) (parse-canfd-frame b))
  (check-equal? id #x1FD1000)
  (check-true ext?)
  (check-equal? len 64)
  (check-equal? data fd64)
  (check-true fd?)
  (check-true brs)
  (check-true esi)
  ;; id LE at bytes 0-3 with the EFF flag, len at 4, flags 0x03 at 5.
  (check-equal? (subbytes b 0 6) (bytes #x00 #x10 #xFD #x81 #x40 #x03)))
;; A classic-shaped canfd buffer (flags 0, len <= 8) parses as classic.
(let ([b (make-canfd-frame-bytes #x123 (bytes #x11 #x22))])
  (define-values (id ext? len data fd? brs esi) (parse-canfd-frame b))
  (check-equal? id #x123)
  (check-false ext?)
  (check-equal? len 2)
  (check-equal? data (bytes #x11 #x22))
  (check-false fd?)
  (check-false brs)
  (check-false esi))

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
   (define r-box (box #f))
   (define thd (socketcan-start! bus "vcan0" #:fd-box r-box))
   (check-true (vbus-running? bus))
   (check-true (exact-nonnegative-integer? (unbox r-box)))
   (define w (socketcan-open! "vcan0"))
   (socketcan-send! w #x100 (bytes #x11 #x22))
   (socketcan-send! w #x201 (bytes #xDE #xAD #xBE #xEF))
   (socketcan-send! w #x1ABCDEF (bytes #x55) #:extended? #t)
   ;; FD over the real kernel: 64 data bytes with BRS — the same FD
   ;; socket carries both kinds, the ring keeps kind and flags.
   (socketcan-send! w #x1FD0001 (make-bytes 64 #x5C)
                    #:extended? #t #:fd? #t #:brs #t)

   (define deadline (+ (current-inexact-milliseconds) 2000))
   (define got '())
   (let loop ()
     (define-values (frames next skipped) (vbus-poll bus 0 100))
     (set! got (append got frames))
     (unless (or (>= (length got) 4)
                 (> (current-inexact-milliseconds) deadline))
       (sleep 0.05)
       (loop)))
   (check-equal? (length got) 4)
   (check-equal? (map frame-id got) (list #x100 #x201 #x1ABCDEF #x1FD0001))
   (check-equal? (map frame-data got)
                 (list (bytes #x11 #x22)
                       (bytes #xDE #xAD #xBE #xEF)
                       (bytes #x55)
                       (make-bytes 64 #x5C)))
   (check-true (frame-extended? (third got)))
   (check-false (frame-extended? (first got)))
   ;; The classic three stay classic through the FD-enabled socket.
   (check-equal? (map frame-kind (take got 3)) '(classic classic classic))
   ;; The FD frame rides with kind, BRS and the full 64-byte payload.
   (define got-fd (fourth got))
   (check-true (frame-extended? got-fd))
   (check-equal? (frame-kind got-fd) 'fd)
   (check-true (frame-brs got-fd))
   (check-false (frame-esi got-fd))
   (check-equal? (frame-dlc got-fd) 64)

   ;; vbus-stop! reaps the reader like any generator (no half-open
   ;; state); the custodian kill never runs the close tail, so the
   ;; engine's explicit close owns the fd — and it is idempotent.
   (vbus-stop! bus)
   (check-false (vbus-running? bus))
   (socketcan-close-open! r-box)
   (socketcan-close-open! r-box)
   (check-false (unbox r-box))
   (socketcan-close! w)

   ;; The stimulus leg: a frame written through the reader's OWN fd (the
   ;; route's write path) reaches every OTHER socket on the interface —
   ;; and the sender's own ring stays silent (CAN_RAW never echoes own
   ;; frames; the trace shows what the bus delivers to us).
   (define bus2 (make-vbus #:capacity 64))
   (define fd-box (box #f))
   (socketcan-start! bus2 "vcan0" #:fd-box fd-box)
   (define bus3 (make-vbus #:capacity 64))
   (define obs-box (box #f))
   (socketcan-start! bus3 "vcan0" #:fd-box obs-box)
   (socketcan-send! (unbox fd-box) #x321 (bytes #xCA #xFE))
   (define got2 '())
   (define deadline2 (+ (current-inexact-milliseconds) 2000))
   (let loop2 ()
     (define-values (frames next skipped) (vbus-poll bus3 0 100))
     (set! got2 (append got2 frames))
     (unless (or (pair? got2)
                 (> (current-inexact-milliseconds) deadline2))
       (sleep 0.05)
       (loop2)))
   (check-equal? (map frame-id got2) '(#x321))
   (check-equal? (frame-data (first got2)) (bytes #xCA #xFE))
   (sleep 0.15)
   (define-values (own _n2 _s2) (vbus-poll bus2 0 100))
   (check-equal? own '())
   (vbus-stop! bus2)
   (vbus-stop! bus3)
   (socketcan-close-open! fd-box)
   (socketcan-close-open! obs-box)

   ;; Multichannel: two sockets into ONE ring, every frame tagged with
   ;; the channel (position in the connect list) from birth. A frame on
   ;; vcan0 never carries channel 1 — the interface IS the isolation.
   (cond
     [(not (member "vcan1" (can-interfaces)))
      (displayln "skip: multichannel leg needs vcan1 (CI provides it)")]
     [else
      (define mcbus (make-vbus #:capacity 64))
      (define fds-box (box (hash)))
      (socketcan-start! mcbus "vcan0" #:ch 0 #:fds-box fds-box)
      (socketcan-start! mcbus "vcan1" #:ch 1 #:fds-box fds-box)
      (check-equal? (hash-count (unbox fds-box)) 2)
      (define w1 (socketcan-open! "vcan0"))
      (define w2 (socketcan-open! "vcan1"))
      (socketcan-send! w1 #x111 (bytes #x01))
      (socketcan-send! w2 #x222 (bytes #x02))
      (define got-mc '())
      (define deadline-mc (+ (current-inexact-milliseconds) 2000))
      (let loop-mc ()
        (define-values (frames next skipped) (vbus-poll mcbus 0 100))
        (set! got-mc (append got-mc frames))
        (unless (or (>= (length got-mc) 2)
                    (> (current-inexact-milliseconds) deadline-mc))
          (sleep 0.05)
          (loop-mc)))
      (check-equal? (length got-mc) 2)
      (check-true (andmap (lambda (f) (= (frame-ch f) 0))
                          (filter (lambda (f) (= (frame-id f) #x111)) got-mc)))
      (check-true (andmap (lambda (f) (= (frame-ch f) 1))
                          (filter (lambda (f) (= (frame-id f) #x222)) got-mc)))
      (vbus-stop! mcbus)
      ;; One call closes the whole channel set; idempotent.
      (socketcan-close-all! fds-box)
      (socketcan-close-all! fds-box)
      (check-equal? (hash-count (unbox fds-box)) 0)
      (socketcan-close! w1)
      (socketcan-close! w2)])

   ;; A nonexistent interface answers a clean exn.
   (check-exn exn:fail? (lambda () (socketcan-open! "canX")))])
