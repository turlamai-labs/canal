#lang racket/base

;; SocketCAN transport — the Linux deep path. Raw CAN sockets through
;; Racket FFI over libc: socket(PF_CAN, SOCK_RAW, CAN_RAW), bind to an
;; interface index, non-blocking read loop feeding the same ring the
;; virtual bus uses. No C shim (the shim story is for vendor USB
;; libraries on macOS/Windows); classic CAN frames are 16 bytes and are
;; encoded/decoded by hand — no struct FFI needed.
;;
;; Cross-platform honesty: the module compiles everywhere (the libc
;; symbols exist on every Unix), and every entry point answers
;; `can-supported?` first — on non-Linux or a missing interface the
;; callers get a clean exn, never a half-open state. The write path
;; (`socketcan-send!`) shares the reader's socket: frames written to
;; the wire are visible to every other socket on the interface (the
;; sender does not receive its own frames — CAN_RAW default, the
;; honest bus semantics).

(require ffi/unsafe
         racket/file
         racket/format
         racket/list
         racket/path
         racket/string
         "bus.rkt"
         "frame.rkt")

(provide can-supported?
         can-interfaces
         socketcan-open!
         socketcan-close!
         socketcan-close-open!
         socketcan-start!
         socketcan-send!
         make-can-frame-bytes
         parse-can-frame)

;; ---- constants (linux/can.h) ---------------------------------------------

(define AF/PF-CAN 29)
(define SOCK-RAW 3)
(define SOCK-NONBLOCK #o4000)      ; O_NONBLOCK — nonblocking read loop
(define CAN-RAW 1)
(define CAN-EFF-FLAG #x80000000)   ; 29-bit id flag in can_id
(define CAN-RTR-FLAG #x40000000)
(define CAN-FRAME-SIZE 16)         ; id(4) dlc(1) pad(3) data(8)
(define EAGAIN 11)

;; ---- ffi --------------------------------------------------------------------

(define libc (ffi-lib #f))

(define libc-socket (get-ffi-obj 'socket libc (_fun _int _int _int -> _int)))
(define libc-bind (get-ffi-obj 'bind libc (_fun _int _pointer _uint -> _int)))
(define libc-read (get-ffi-obj 'read libc (_fun _int _bytes _intptr -> _intptr)))
(define libc-write (get-ffi-obj 'write libc (_fun _int _bytes _intptr -> _intptr)))
(define libc-close (get-ffi-obj 'close libc (_fun _int -> _int)))

;; ---- interface inventory (sysfs, no FFI) -------------------------------------

(define (can-supported?)
  (eq? (system-type 'os) 'linux))

;; CAN-capable links (can*, vcan*): the honest rows for the adapters
;; face. Empty off Linux by construction.
(define (can-interfaces)
  (define net-dir "/sys/class/net")
  (if (and (can-supported?) (directory-exists? net-dir))
      (sort
       (for/list ([p (in-list (directory-list net-dir))]
                  #:when (or (regexp-match? #rx"^vcan" (path->string p))
                             (regexp-match? #rx"^can" (path->string p))))
         (path->string p))
       string<?)
      '()))

(define (ifindex-of ifname)
  (define idx-file (build-path "/sys/class/net" ifname "ifindex"))
  (define raw (with-handlers ([exn:fail? (lambda (_) #f)])
                (string-trim (file->string idx-file))))
  (or (and raw (string->number raw))
      (error 'socketcan "no interface index for ~a" ifname)))

;; ---- frame codec (hand-rolled little-endian, 16 bytes) ----------------------

(define (make-can-frame-bytes id data #:extended? [extended? #f])
  (define dlc (bytes-length data))
  (when (> dlc 8) (error 'can-frame "classic CAN carries at most 8 bytes"))
  (define b (make-bytes CAN-FRAME-SIZE 0))
  (define can-id (if extended? (bitwise-ior id CAN-EFF-FLAG) id))
  (bytes-set! b 0 (bitwise-and can-id #xFF))
  (bytes-set! b 1 (bitwise-and (arithmetic-shift can-id -8) #xFF))
  (bytes-set! b 2 (bitwise-and (arithmetic-shift can-id -16) #xFF))
  (bytes-set! b 3 (bitwise-and (arithmetic-shift can-id -24) #xFF))
  (bytes-set! b 4 dlc)
  (bytes-copy! b 5 data 0 dlc)
  b)

;; -> (values id extended? dlc data)
(define (parse-can-frame b)
  (define can-id
    (bitwise-ior (bytes-ref b 0)
                 (arithmetic-shift (bytes-ref b 1) 8)
                 (arithmetic-shift (bytes-ref b 2) 16)
                 (arithmetic-shift (bytes-ref b 3) 24)))
  (define extended? (positive? (bitwise-and can-id CAN-EFF-FLAG)))
  (define dlc (bytes-ref b 4))
  (values (bitwise-and can-id (if extended? #x1FFFFFFF #x7FF))
          extended?
          dlc
          (if (positive? (bitwise-and can-id CAN-RTR-FLAG))
              (make-bytes 0)      ; remote frames carry no data
              (bytes-copy (subbytes b 5 (+ 5 dlc))))))

;; ---- socket lifecycle ---------------------------------------------------------

(define (socketcan-open! ifname)
  (unless (can-supported?)
    (error 'socketcan "SocketCAN needs Linux (this is ~a)" (system-type 'os)))
  (define ifindex (ifindex-of ifname))
  (define fd (libc-socket AF/PF-CAN (bitwise-ior SOCK-RAW SOCK-NONBLOCK) CAN-RAW))
  (when (negative? fd)
    (error 'socketcan "socket(PF_CAN) failed on ~a (errno ~a)" ifname (saved-errno)))
  ;; sockaddr_can: family(u16) + ifindex(i32) + zero padding to 16 bytes.
  (define addr (make-bytes 16 0))
  (bytes-set! addr 0 (bitwise-and AF/PF-CAN #xFF))
  (bytes-set! addr 1 (arithmetic-shift AF/PF-CAN -8))
  (bytes-set! addr 4 (bitwise-and ifindex #xFF))
  (bytes-set! addr 5 (bitwise-and (arithmetic-shift ifindex -8) #xFF))
  (bytes-set! addr 6 (bitwise-and (arithmetic-shift ifindex -16) #xFF))
  (bytes-set! addr 7 (bitwise-and (arithmetic-shift ifindex -24) #xFF))
  (define bound (libc-bind fd addr 16))
  (when (negative? bound)
    (libc-close fd)
    (error 'socketcan "cannot bind ~a (errno ~a)" ifname (saved-errno)))
  fd)

(define (socketcan-close! fd)
  (libc-close fd))

;; Idempotent close through an fd box: the fd outlives the reader
;; thread (a custodian stop kills the thread at a suspension point
;; without running its close tail), so the engine owns the close —
;; the stop path calls this, the reader clears the box on natural
;; exit, and a second call is a no-op.
(define (socketcan-close-open! fd-box)
  (define fd (unbox fd-box))
  (when (and fd (exact-nonnegative-integer? fd))
    (libc-close fd)
    (set-box! fd-box #f)))

;; ---- reader loop ---------------------------------------------------------------

;; One reader thread: non-blocking read (a stopped bus can always be
;; reaped between iterations), each received frame pushed into the bus
;; ring with a wall-clock ts — the same ring, cursor and overflow
;; accounting the virtual bus and the trace view use. The thread
;; registers itself like the built-in generators, so vbus-stop! owns
;; its lifecycle.
;; The fd is reported through `fd-box` when given: the P2 stimulus
;; write path uses the same socket, and the engine closes it on stop
;; (custodian termination does not run the thread's close tail).
(define (socketcan-start! bus ifname #:fd-box [fd-box #f])
  (define fd (socketcan-open! ifname))
  (define started (current-inexact-milliseconds))
  (define buf (make-bytes CAN-FRAME-SIZE))
  (when fd-box (set-box! fd-box fd))
  ;; The reader lives under its own custodian, registered with the bus:
  ;; vbus-stop! shuts it down from any request context (kill-thread
  ;; across glaze handler custodians is refused — the same lifecycle
  ;; contract as the built-in generators).
  (define cust (make-custodian))
  (define thd
    (parameterize ([current-custodian cust])
      (thread
       (lambda ()
         (let loop ()
           (define n (libc-read fd buf CAN-FRAME-SIZE))
           (cond
             [(positive? n)
              (define-values (id extended? dlc data) (parse-can-frame buf))
              (vbus-push! bus id data
                          #:extended? extended?
                          #:ts (- (current-inexact-milliseconds) started))
              (loop)]
             [(eqv? n -1)
              ;; EAGAIN: no frame waiting — poll cadence keeps the thread
              ;; reapable; anything else is a closed socket, fall through.
              (when (= (saved-errno) EAGAIN)
                (sleep 0.01)
                (loop))]))
         ;; Natural exit owns the close and the box.
         (socketcan-close! fd)
         (when fd-box (set-box! fd-box #f))))))
  (vbus-register-thread! bus thd cust)
  thd)

;; ---- write path (P2 stimulus seed; tests use it to inject frames) ----------

(define (socketcan-send! fd id data #:extended? [extended? #f])
  (define b (make-can-frame-bytes id data #:extended? extended?))
  (define n (libc-write fd b CAN-FRAME-SIZE))
  (unless (eqv? n CAN-FRAME-SIZE)
    (error 'socketcan "write sent ~a of ~a bytes (errno ~a)" n CAN-FRAME-SIZE (saved-errno))))
