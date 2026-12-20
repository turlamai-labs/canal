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
         socketcan-close-all!
         socketcan-start!
         socketcan-send!
         make-can-frame-bytes
         parse-can-frame
         make-canfd-frame-bytes
         parse-canfd-frame)

;; ---- constants (linux/can.h) ---------------------------------------------

(define AF/PF-CAN 29)
(define SOCK-RAW 3)
(define SOCK-NONBLOCK #o4000)      ; O_NONBLOCK — nonblocking read loop
(define CAN-RAW 1)
(define CAN-EFF-FLAG #x80000000)   ; 29-bit id flag in can_id
(define CAN-RTR-FLAG #x40000000)
(define CAN-FRAME-SIZE 16)         ; can_frame: id(4) dlc(1) pad(3) data(8)
(define EAGAIN 11)
;; canfd_frame: id(4) len(1) flags(1) __res0(1) __res1(1) data(64) = 72
;; bytes, data at offset 8. One FD-enabled socket carries BOTH classic
;; and FD frames in this layout: classic arrives with flags 0 and
;; len <= 8 — one parse for the whole bus.
(define CANFD-FRAME-SIZE 72)
(define CANFD-DATA-OFFSET 8)
(define CANFD-BRS #x01)            ; bit-rate switch
(define CANFD-ESI #x02)            ; error state indicator
(define SOL-CAN-RAW 101)           ; SOL_CAN_BASE(100) + CAN_RAW(1)
(define CAN-RAW-FD-FRAMES 101)

;; ---- ffi --------------------------------------------------------------------

(define libc (ffi-lib #f))

(define libc-socket (get-ffi-obj 'socket libc (_fun _int _int _int -> _int)))
(define libc-bind (get-ffi-obj 'bind libc (_fun _int _pointer _uint -> _int)))
(define libc-read (get-ffi-obj 'read libc (_fun _int _bytes _intptr -> _intptr)))
(define libc-write (get-ffi-obj 'write libc (_fun _int _bytes _intptr -> _intptr)))
(define libc-close (get-ffi-obj 'close libc (_fun _int -> _int)))
(define libc-setsockopt
  (get-ffi-obj 'setsockopt libc (_fun _int _int _int _pointer _uint -> _int)))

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

;; ---- FD codec (canfd_frame, 72 bytes) --------------------------------------

;; len is the ACTUAL data length (0-64) — the kernel hands it back
;; decoded; the on-wire DLC codes (9..15 -> 12/16/20/24/32/48/64) are
;; the controller's business, not the socket's.
(define (make-canfd-frame-bytes id data #:extended? [extended? #f]
                                #:brs [brs #f] #:esi [esi #f])
  (define len (bytes-length data))
  (when (> len 64) (error 'canfd-frame "CAN FD carries at most 64 bytes"))
  (define b (make-bytes CANFD-FRAME-SIZE 0))
  (define can-id (if extended? (bitwise-ior id CAN-EFF-FLAG) id))
  (bytes-set! b 0 (bitwise-and can-id #xFF))
  (bytes-set! b 1 (bitwise-and (arithmetic-shift can-id -8) #xFF))
  (bytes-set! b 2 (bitwise-and (arithmetic-shift can-id -16) #xFF))
  (bytes-set! b 3 (bitwise-and (arithmetic-shift can-id -24) #xFF))
  (bytes-set! b 4 len)
  (bytes-set! b 5 (bitwise-ior (if brs CANFD-BRS 0) (if esi CANFD-ESI 0)))
  (bytes-copy! b CANFD-DATA-OFFSET data 0 len)
  b)

;; -> (values id extended? dlc data fd? brs esi)
;; kind honesty: with FD_FRAMES enabled the kernel layout carries no
;; classic/FD discriminator — a frame is FD when len > 8 or the flags
;; byte is set (BRS/ESI). An FD frame of <= 8 data bytes with no flags
;; reads as classic; rare on real buses (FD exists for the long
;; payload and the fast phase) and the DBC VFrameFormat metadata
;; refines it in the symbols slice.
(define (parse-canfd-frame b)
  (define can-id
    (bitwise-ior (bytes-ref b 0)
                 (arithmetic-shift (bytes-ref b 1) 8)
                 (arithmetic-shift (bytes-ref b 2) 16)
                 (arithmetic-shift (bytes-ref b 3) 24)))
  (define extended? (positive? (bitwise-and can-id CAN-EFF-FLAG)))
  (define len (bytes-ref b 4))
  (define flags (bytes-ref b 5))
  (define fd? (or (> len 8) (positive? flags)))
  (values (bitwise-and can-id (if extended? #x1FFFFFFF #x7FF))
          extended?
          len
          (bytes-copy (subbytes b CANFD-DATA-OFFSET (+ CANFD-DATA-OFFSET len)))
          fd?
          (positive? (bitwise-and flags CANFD-BRS))
          (positive? (bitwise-and flags CANFD-ESI))))

;; ---- socket lifecycle ---------------------------------------------------------

;; FD_FRAMES goes on unconditionally: one socket then carries BOTH
;; classic and FD frames in the canfd_frame layout — the reader gets
;; one parse path, and classic-only buses simply never deliver an FD
;; frame. (CAN_RAW_FD_FRAMES on a non-FD interface succeeds and is a
;; no-op on the wire.)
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
  ;; CAN_RAW_FD_FRAMES: the socket speaks canfd_frame (72 bytes) for
  ;; both frame kinds.
  (define opt (make-bytes 4))
  (bytes-set! opt 0 1)
  (define fdopt (libc-setsockopt fd SOL-CAN-RAW CAN-RAW-FD-FRAMES opt 4))
  (when (negative? fdopt)
    (libc-close fd)
    (error 'socketcan "cannot enable FD frames on ~a (errno ~a)"
           ifname (saved-errno)))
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

;; The multichannel face of the same contract: fds-box is a hash of
;; channel index -> fd. Close every live fd and reset the hash — the
;; engine's stop path owns the close for the whole channel set at once.
(define (socketcan-close-all! fds-box)
  (for ([fd (in-hash-values (unbox fds-box))])
    (libc-close fd))
  (set-box! fds-box (hash)))

;; ---- reader loop ---------------------------------------------------------------

;; One reader thread: non-blocking read (a stopped bus can always be
;; reaped between iterations), each received frame pushed into the bus
;; ring with a wall-clock ts — the same ring, cursor and overflow
;; accounting the virtual bus and the trace view use. The thread
;; registers itself like the built-in generators, so vbus-stop! owns
;; its lifecycle.
;; The fd is reported through `fd-box` (single-channel face) or
;; `fds-box` (multichannel: a hash of channel index -> fd) when given:
;; the stimulus write paths use the same sockets, and the engine closes
;; them on stop (custodian termination does not run the thread's close
;; tail). `ch` is the channel index frames from this socket are tagged
;; with — its position in the connect list.
(define (socketcan-start! bus ifname #:ch [ch 0]
                          #:fd-box [fd-box #f] #:fds-box [fds-box #f])
  (define fd (socketcan-open! ifname))
  (define started (current-inexact-milliseconds))
  (define buf (make-bytes CANFD-FRAME-SIZE))
  (when fd-box (set-box! fd-box fd))
  (when fds-box (set-box! fds-box (hash-set (unbox fds-box) ch fd)))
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
           (define n (libc-read fd buf CANFD-FRAME-SIZE))
           (cond
             [(positive? n)
              (define-values (id extended? dlc data fd? brs esi)
                (parse-canfd-frame buf))
              (vbus-push! bus id data
                          #:extended? extended?
                          #:ts (- (current-inexact-milliseconds) started)
                          #:kind (if fd? 'fd 'classic)
                          #:brs brs
                          #:esi esi
                          #:ch ch)
              (loop)]
             [(eqv? n -1)
              ;; EAGAIN: no frame waiting — poll cadence keeps the thread
              ;; reapable; anything else is a closed socket, fall through.
              (when (= (saved-errno) EAGAIN)
                (sleep 0.01)
                (loop))]))
         ;; Natural exit owns the close and the box.
         (socketcan-close! fd)
         (when fd-box (set-box! fd-box #f))
         (when fds-box
           (set-box! fds-box (hash-remove (unbox fds-box) ch)))))))
  (vbus-register-thread! bus thd cust)
  thd)

;; ---- write path (the stimulus face; tests use it to inject frames) ---------

;; Writes the canfd_frame layout the socket now speaks: classic frames
;; are flags 0 with len <= 8, FD frames carry BRS/ESI and up to 64.
(define (socketcan-send! fd id data #:extended? [extended? #f]
                         #:fd? [fd? #f] #:brs [brs #f] #:esi [esi #f])
  (define b (make-canfd-frame-bytes id data
                                    #:extended? extended?
                                    #:brs (or brs fd?)
                                    #:esi esi))
  (define n (libc-write fd b CANFD-FRAME-SIZE))
  (unless (eqv? n CANFD-FRAME-SIZE)
    (error 'socketcan "write sent ~a of ~a bytes (errno ~a)"
           n CANFD-FRAME-SIZE (saved-errno))))
