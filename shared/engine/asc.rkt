#lang racket/base

;; Vector ASC log import — the read-only migration face (P4 formats
;; slice). ASC is the incumbent ecosystem's ASCII log; Canal reads it
;; to bring history in, never writes it (canal.log is the truth
;; format). Classic CAN lines parse; FD lines, statistics blocks and
;; anything unrecognized are COUNTED in the result, never silently
;; dropped — an import that pretends completeness would be a lie.
;;
;; Frame line (the subset we read):
;;   <seconds> <channel> <hex-id>[x] <Rx|Tx> <d|r> <dlc> <hex bytes...>
;; The trailing x marks a 29-bit id; r is a remote frame (dlc, no
;; data); ts is seconds (relative mode) -> ms here. The channel number
;; rides through AS GIVEN — ASC files number channels from 1; Canal's
;; live channels are 0-based connect-list positions, but an import
;; face records, it does not editorialize: what the file says is what
;; the trace shows.

(require racket/file
         racket/list
         racket/string
         "frame.rkt")

(provide read-asc
         read-asc-bytes)

;; Recognized non-frame lines (headers and block markers): ignored
;; without counting as skipped.
(define header-rx
  #rx"^(date |base |//|no internal events logged|Begin Triggerblock|End Triggerblock|$)")

;; One ASC frame line.
(define frame-rx
  #px"^([0-9]*\\.[0-9]+|[0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9A-Fa-f]+)(x?)[[:space:]]+(Rx|Tx)[[:space:]]+(d|r)[[:space:]]+([0-9]+)[[:space:]]*(.*)$")

;; -> (values meta frames): meta = frames/skipped counts and the first
;; skipped sample (honest reporting); frames are frame structs, seq
;; 1..n in file order, ts in ms.
(define (read-asc-bytes raw)
  (define lines
    (filter (lambda (l) (non-empty-string? l))
            (string-split (bytes->string/utf-8 raw #f) #rx"\r?\n")))
  (define frames '())
  (define skipped 0)
  (define first-skipped #f)
  (define (skip! line)
    (set! skipped (add1 skipped))
    (unless first-skipped (set! first-skipped line)))
  (for ([line (in-list lines)])
    (define trimmed (string-trim line))
    (cond
      [(regexp-match? header-rx trimmed) (void)]
      [(regexp-match? #rx"^CANFD" trimmed) (skip! trimmed)]
      [(regexp-match frame-rx trimmed)
       =>
       (lambda (m)
         ;; m = (full g1-ts g2-channel g3-id g4-x g5-dir g6-d|r g7-dlc g8-data)
         (define ts-s (string->number (second m)))
         (define ch (string->number (third m)))
         (define id (string->number (fourth m) 16))
         (define extended? (equal? (fifth m) "x"))
         (define remote? (equal? (seventh m) "r"))
         (define dlc (string->number (eighth m)))
         (define data (and (not remote?) (hex->bytes (ninth m))))
         (cond
           [(not (and ts-s ch id dlc (or remote? data)))
            (skip! trimmed)]
           [(> dlc 8) (skip! trimmed)]  ; classic subset only
           [else
            (set! frames
                  (cons (frame (length frames) id extended? dlc
                              (if remote? (make-bytes 0) data)
                              (* ts-s 1000.0)
                              'classic #f #f ch)
                        frames))]))]
      [else (skip! trimmed)]))
  ;; seq in file order: frames were collected newest-first.
  (define ordered (reverse frames))
  (define renumbered
    (for/list ([f (in-list ordered)] [n (in-naturals 1)])
      (frame n (frame-id f) (frame-extended? f) (frame-dlc f)
             (frame-data f) (frame-ts f) 'classic #f #f (frame-ch f))))
  (values (hasheq 'frames (length renumbered)
                  'skipped skipped
                  'first-skipped first-skipped)
          renumbered))

(define (read-asc path)
  (read-asc-bytes (file->bytes path)))