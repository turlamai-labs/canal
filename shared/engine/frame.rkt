#lang racket/base

;; Frame model for the trace stream — CAN classic and CAN FD in one
;; struct. seq is the bus-global monotonic number assigned at push
;; time; ts is milliseconds since the bus session's start (virtual
;; timeline in tick mode, wall clock in live mode). dlc is the actual
;; byte length (8 classic, up to 64 FD). kind is 'classic or 'fd;
;; brs (bit-rate switch) and esi (error state indicator) are FD-only
;; flags and ride as #f on classic frames. ch is the channel index the
;; frame belongs to (0-based; SocketCAN position in the connect list,
;; 0 for the single-channel faces, the file's own number for imports).

(require racket/format
         racket/string)

(provide (struct-out frame)
         frame->jsexpr
         bytes->hex
         hex->bytes)

(struct frame (seq id extended? dlc data ts kind brs esi ch) #:transparent)

(define (frame->jsexpr f)
  (hasheq 'seq (frame-seq f)
          'id (frame-id f)
          'ext (frame-extended? f)
          'dlc (frame-dlc f)
          'data (bytes->hex (frame-data f))
          'ts (frame-ts f)
          'fd (eq? (frame-kind f) 'fd)
          'brs (frame-brs f)
          'esi (frame-esi f)
          'ch (frame-ch f)))

;; Uppercase hex, two digits per byte — the display and CLI contract.
(define (bytes->hex bs)
  (apply string-append
         (for/list ([b (in-bytes bs)])
           (string-upcase (~r b #:base 16 #:min-width 2 #:pad-string "0")))))

;; Accepts "AB CD" / "abcd" / "0xABCD"; #f when the text is not whole
;; bytes. Callers decide how a #f is reported.
(define (hex->bytes s)
  (define cleaned (string-trim (regexp-replace* #rx"[^0-9a-fA-F]" (or s "") "")))
  (define n (string-length cleaned))
  (and (positive? n)
       (even? n)
       (let loop ([i 0] [acc '()])
         (cond
           [(= i n) (list->bytes (reverse acc))]
           [else
            (define hi (string->number (substring cleaned i (add1 i)) 16))
            (define lo (string->number (substring cleaned (add1 i) (+ i 2)) 16))
            (and hi lo
                 (loop (+ i 2) (cons (+ (* hi 16) lo) acc)))]))))
