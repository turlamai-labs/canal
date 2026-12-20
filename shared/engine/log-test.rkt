#lang racket/base

;; canal.log/2 contract tests: writer/reader roundtrip with the integrity
;; footer, FD frames riding the fd/brs/esi keys, /1 backward read
;; compatibility, tamper detection (a log that lies fails loudly), the
;; replay tick face's determinism, and the replay wall face's lifecycle.

(require rackunit
         racket/file
         racket/list
         racket/string
         "bus.rkt"
         "frame.rkt"
         "log.rkt")

(define tmp (make-temporary-file "canal-logtest-~a" 'directory))
(define (tmp-path name) (build-path tmp name))

(define f1 (frame 1 100 #f 8 (bytes #x64 0 0 0 0 0 0 0) 100 'classic #f #f))
(define f2 (frame 2 202 #f 8 (bytes #xD2 #x04 0 0 0 0 0 0) 150 'classic #f #f))
(define f3 (frame 3 513 #t 8 (bytes #xA5 #xA5 #xA5 #xA5 #xA5 #xA5 #xA5 #xA5) 200
                  'classic #f #f))
;; One FD frame: 64 bytes, bit-rate switch on, error passive indicator.
(define fd1
  (frame 4 #x1FD1000 #t 64 (make-bytes 64 #x5A) 250 'fd #t #f))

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

;; ---- FD frames ride the /2 keys ------------------------------------------

(define wfd (open-log-writer (tmp-path "fd.log") #:dbc-name "demo.dbc"))
(log-write-frame! wfd f1)
(log-write-frame! wfd fd1)
(check-equal? (hash-ref (close-log-writer! wfd) 'frames) 2)
(define-values (fd-meta fd-frames) (read-log (tmp-path "fd.log")))
(check-equal? (hash-ref fd-meta 'frames) 2)
(check-equal? fd-frames (list f1 fd1))
;; The FD frame keeps its kind, flags and full 64-byte payload.
(define got-fd (second fd-frames))
(check-equal? (frame-kind got-fd) 'fd)
(check-true (frame-brs got-fd))
(check-false (frame-esi got-fd))
(check-equal? (frame-dlc got-fd) 64)
(check-equal? (frame-data got-fd) (make-bytes 64 #x5A))

;; ---- /1 logs read back unchanged -----------------------------------------

;; A hand-built /1 log (no fd keys, /1 header): classic is the
;; default case, the integrity numbers still cross-check.
(call-with-output-file (tmp-path "v1.log") #:exists 'truncate
  (lambda (p)
    (display "{\"schema\":\"canal.log/1\",\"dbc\":\"old.dbc\"}\n" p)
    (display "{\"seq\":1,\"ts\":100,\"id\":100,\"ext\":false,\"dlc\":8,\"data\":\"6400008000000000\"}\n" p)
    (display "{\"end\":{\"frames\":1,\"gaps\":0,\"skipped\":0}}\n" p)))
(define-values (v1-meta v1-frames) (read-log (tmp-path "v1.log")))
(check-equal? (hash-ref v1-meta 'dbc) "old.dbc")
(check-equal? (length v1-frames) 1)
(check-equal? (frame-kind (first v1-frames)) 'classic)
(check-false (frame-brs (first v1-frames)))
(check-equal? (frame-data (first v1-frames))
              (bytes #x64 0 0 #x80 0 0 0 0))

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
  (lambda (p) (display (string-replace raw "canal.log/2" "canal.log/9") p)))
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
