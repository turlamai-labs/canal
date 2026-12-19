#lang racket/base

;; canal.log/1 contract tests: writer/reader roundtrip with the integrity
;; footer, tamper detection (a log that lies fails loudly), the replay
;; tick face's determinism, and the replay wall face's lifecycle.

(require rackunit
         racket/file
         racket/list
         racket/string
         "bus.rkt"
         "frame.rkt"
         "log.rkt")

(define tmp (make-temporary-file "canal-logtest-~a" 'directory))
(define (tmp-path name) (build-path tmp name))

(define f1 (frame 1 100 #f 8 (bytes #x64 0 0 0 0 0 0 0) 100))
(define f2 (frame 2 202 #f 8 (bytes #xD2 #x04 0 0 0 0 0 0) 150))
(define f3 (frame 3 513 #t 8 (bytes #xA5 #xA5 #xA5 #xA5 #xA5 #xA5 #xA5 #xA5) 200))

;; ---- roundtrip ------------------------------------------------------------

(define w (open-log-writer (tmp-path "good.log") #:dbc-name "demo.dbc"))
(log-write-frame! w f1)
(log-write-frame! w f2)
(log-write-gap! w 7)
(log-write-frame! w f3)
(define stats (close-log-writer! w))
(check-equal? (hash-ref stats 'frames) 3)
(check-equal? (hash-ref stats 'gaps) 1)
(check-equal? (hash-ref stats 'skipped) 7)

(define-values (meta frames) (read-log (tmp-path "good.log")))
(check-equal? (hash-ref meta 'dbc) "demo.dbc")
(check-equal? (hash-ref meta 'frames) 3)
(check-equal? (hash-ref meta 'gaps) 1)
(check-equal? (hash-ref meta 'skipped) 7)
(check-equal? frames (list f1 f2 f3))

;; ---- tampering fails loudly -------------------------------------------------

(define raw (file->string (tmp-path "good.log")))

;; Truncated: no footer.
(call-with-output-file (tmp-path "trunc.log") #:exists 'truncate
  (lambda (p)
    (display (string-join (drop-right (string-split raw "\n") 2) "\n") p)))
(check-exn exn:fail? (lambda () (read-log (tmp-path "trunc.log"))))

;; A footer that lies about its counts.
(call-with-output-file (tmp-path "liar.log") #:exists 'truncate
  (lambda (p) (display (string-replace raw "\"frames\":3" "\"frames\":4") p)))
(check-exn exn:fail? (lambda () (read-log (tmp-path "liar.log"))))

;; Garbage between records.
(call-with-output-file (tmp-path "garbage.log") #:exists 'truncate
  (lambda (p) (display (string-replace raw "{\"gap\":{\"skipped\":7}}" "NOT JSON") p)))
(check-exn exn:fail? (lambda () (read-log (tmp-path "garbage.log"))))

;; Unknown schema.
(call-with-output-file (tmp-path "schema.log") #:exists 'truncate
  (lambda (p) (display (string-replace raw "canal.log/1" "canal.log/9") p)))
(check-exn exn:fail? (lambda () (read-log (tmp-path "schema.log"))))

;; ---- replay tick face --------------------------------------------------------

(check-equal? (replay-events (list f1 f2 f3) 150) (list f1 f2))
(check-equal? (replay-events (list f1 f2 f3)) (list f1 f2 f3))
(check-equal? (replay-events (list f1 f2 f3) 0) '())
(check-equal? (replay-events '()) '())
;; Deterministic: the same input, the same output.
(check-equal? (replay-events (list f1 f2 f3) 150) (replay-events (list f1 f2 f3) 150))

;; ---- replay wall face ---------------------------------------------------------

(define bus (make-vbus #:capacity 64))
;; Empty log: nothing to play, the bus stays idle.
(vbus-play-start! bus '())
(check-false (vbus-running? bus))

;; A recorded sequence plays with its inter-frame timing (re-based to
;; the first frame); the recorded ts rides through unchanged.
(vbus-play-start! bus (list f1 f2 f3))
(check-true (vbus-running? bus))
(sleep 0.30)
(define-values (got next skipped) (vbus-poll bus 0 100))
(check-equal? skipped 0)
(check-equal? (length got) 3)
(check-equal? (map frame-id got) (list 100 202 513))
(check-equal? (map frame-ts got) (list 100 150 200))
(vbus-stop! bus)
(check-false (vbus-running? bus))

(delete-directory/files tmp)
