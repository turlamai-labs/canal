#lang racket/base

;; ASC import contract tests: classic and extended frame lines, remote
;; frames, header lines ignored, FD lines counted (never silently
;; dropped), and the seq/ts/data field mapping.

(require rackunit
         racket/list
         "asc.rkt"
         "frame.rkt")

(define sample #<<EOF
date Mon Dec 20 12:00:00.000 2026
base hex timestamps relative
no internal events logged

// version 8.2.0
Begin Triggerblock Mon Dec 20 12:00:00.000 2026
   0.000000 1  100 Rx   d 8 64 00 00 80 00 00 00 00
   0.002100 1  202 Rx   d 8 D2 04 00 00 00 00 00 00
   0.004000 1  1ABCDEFx Tx  d 2 55 AA
   0.006000 1  300 Rx   r 0
CANFD 0.008000 1  400 Rx F 64 00 01 02 03 04 05 06 07 08 09 0A 0B 0C 0D 0E 0F 10 11 12 13 14 15 16 17 18 19 1A 1B 1C 1D 1E 1F 20 21 22 23 24 25 26 27 28 29 2A 2B 2C 2D 2E 2F 30 31 32 33 34 35 36 37 38 39 3A 3B 3C 3D 3E 3F
End Triggerblock
EOF
)

(define-values (meta frames) (read-asc-bytes (string->bytes/utf-8 sample)))

(check-equal? (hash-ref meta 'frames) 4)
;; The FD line is counted as skipped, first sample named — never silent.
(check-equal? (hash-ref meta 'skipped) 1)
(check-true (regexp-match? #rx"^CANFD" (hash-ref meta 'first-skipped)))

(define f1 (first frames))
(define f2 (second frames))
(define f3 (third frames))
(define f4 (fourth frames))

;; seq in file order, ts seconds -> ms. ASC ids are HEX: "100" = #x100.
(check-equal? (frame-seq f1) 1)
(check-equal? (frame-ts f1) 0.0)
(check-equal? (frame-id f1) #x100)
(check-equal? (frame-dlc f1) 8)
(check-equal? (frame-data f1) (bytes #x64 0 0 #x80 0 0 0 0))
(check-equal? (frame-kind f1) 'classic)
;; The ASC channel number rides through as given (files number from 1).
(check-equal? (frame-ch f1) 1)
(check-equal? (frame-ch f3) 1)

(check-equal? (frame-ts f2) 2.1)
(check-equal? (frame-id f2) #x202)
(check-equal? (frame-data f2) (bytes #xD2 #x04 0 0 0 0 0 0))

;; The trailing x marks a 29-bit id; direction is preserved nowhere
;; (a log face records, it does not editorialize).
(check-true (frame-extended? f3))
(check-equal? (frame-id f3) #x1ABCDEF)
(check-equal? (frame-dlc f3) 2)
(check-equal? (frame-data f3) (bytes #x55 #xAA))

;; A remote frame: dlc 0 data, never an error.
(check-equal? (frame-id f4) #x300)
(check-equal? (bytes-length (frame-data f4)) 0)

;; An empty input answers empty frames, nothing skipped.
(let-values ([(m0 f0) (read-asc-bytes #"")])
  (check-equal? (hash-ref m0 'frames) 0)
  (check-equal? (hash-ref m0 'skipped) 0)
  (check-equal? f0 '()))