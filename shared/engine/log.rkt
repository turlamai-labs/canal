#lang racket/base

;; Bus log: the record/replay persistence face of the trace.
;;
;; Format canal.log/3 — one JSON object per line:
;;   header   {"schema":"canal.log/3","dbc":"demo.dbc"}
;;   frame    {"seq":1,"ts":100,"id":100,"ext":false,"dlc":8,
;;             "data":"64000080","fd":false,"brs":false,"esi":false,
;;             "ch":0}
;;   gap      {"gap":{"skipped":12}}      — the ring outran the recorder
;;   footer   {"end":{"frames":210,"gaps":1,"skipped":12}}
;;
;; canal.log/1 (no fd/brs/esi keys) and /2 (no ch key) read back
;; unchanged: classic frames and channel 0 are the default cases. The footer is an integrity claim: the
;; reader cross-checks counted lines against it and raises on any
;; mismatch — a log that lies fails loudly, never quietly (the same
;; discipline as the ring). ts is the original session's virtual
;; timeline in ms; replay re-bases from the first frame so a log plays
;; back from its first recorded frame.

(require racket/file
         racket/format
         racket/list
         racket/path
         racket/string
         json
         "frame.rkt")

(provide log-schema
         log-writer?
         open-log-writer
         log-write-frame!
         log-write-gap!
         close-log-writer!
         log-writer-stats
         read-log
         replay-events
         log-frames-count)

(define log-schema "canal.log/3")

;; The reader accepts every schema it has ever emitted — a log is a
;; persistence artifact and outlives the writer that made it.
(define log-schemas '("canal.log/3" "canal.log/2" "canal.log/1"))

;; ---- writer -----------------------------------------------------------------

(struct log-writer (path port [frames #:mutable] [gaps #:mutable]
                             [skipped #:mutable])
  #:transparent)

(define (open-log-writer path
                         #:dbc-name [dbc-name #f]
                         #:exists [exists 'truncate])
  (define dir (path-only path))
  (when (and dir (not (directory-exists? dir)))
    (make-directory* dir))
  (define port (open-output-file path #:exists exists))
  (write-json-line port (hasheq 'schema log-schema
                                'dbc (or dbc-name "unknown")))
  (log-writer path port 0 0 0))

(define (write-json-line port jsexpr)
  (write-bytes (jsexpr->bytes jsexpr) port)
  (write-byte #x0A port)
  (flush-output port))

;; A frame line, hand-formatted for pinned byte order (the roundtrip and
;; CLI determinism tests depend on it). The fd/brs/esi/ch keys ride every
;; line in /3 — uniform bytes, classic frames carry false, single-channel
;; frames carry 0.
(define (log-write-frame! w f)
  (define port (log-writer-port w))
  (fprintf port "{\"seq\":~a,\"ts\":~a,\"id\":~a,\"ext\":~a,\"dlc\":~a,\"data\":\"~a\",\"fd\":~a,\"brs\":~a,\"esi\":~a,\"ch\":~a}\n"
           (frame-seq f)
           (frame-ts f)
           (frame-id f)
           (if (frame-extended? f) "true" "false")
           (frame-dlc f)
           (bytes->hex (frame-data f))
           (if (eq? (frame-kind f) 'fd) "true" "false")
           (if (frame-brs f) "true" "false")
           (if (frame-esi f) "true" "false")
           (frame-ch f))
  (flush-output port)
  (set-log-writer-frames! w (add1 (log-writer-frames w))))

;; A gap marker: N frames the ring sacrificed while the recorder was
;; writing. The log says so instead of pretending continuity.
(define (log-write-gap! w skipped)
  (write-json-line (log-writer-port w)
                   (hasheq 'gap (hasheq 'skipped skipped)))
  (set-log-writer-gaps! w (add1 (log-writer-gaps w)))
  (set-log-writer-skipped! w (+ (log-writer-skipped w) skipped)))

(define (log-writer-stats w)
  (hasheq 'path (path->string (log-writer-path w))
          'frames (log-writer-frames w)
          'gaps (log-writer-gaps w)
          'skipped (log-writer-skipped w)))

(define (close-log-writer! w)
  (write-json-line (log-writer-port w)
                   (hasheq 'end (hasheq 'frames (log-writer-frames w)
                                        'gaps (log-writer-gaps w)
                                        'skipped (log-writer-skipped w))))
  (close-output-port (log-writer-port w))
  (log-writer-stats w))

;; ---- reader -----------------------------------------------------------------

;; Read and validate: every line must parse, the footer must be present
;; and its claims must match what was counted. Returns
;; (values meta frames): meta carries the dbc name and the integrity
;; numbers (frames/gaps/skipped from the footer); frames are frame
;; structs in log order.
(define (read-log path)
  (define raw (file->bytes path))
  (read-log-bytes raw))

(define (read-log-bytes raw)
  (define lines (filter (lambda (l) (non-empty-string? l))
                        (string-split (bytes->string/utf-8 raw) #rx"\r?\n")))
  (define meta (make-hash))
  (define frames '())
  (define (fail msg)
    (error 'read-log "~a" msg))
  (define seen-end? #f)
  (for ([line (in-list lines)] [n (in-naturals 1)])
    (when seen-end? (fail (format "content after the footer (line ~a)" n)))
    (define j
      (with-handlers ([exn:fail? (lambda (e) (fail (format "line ~a: ~a" n (exn-message e))))])
        (string->jsexpr line)))
    (cond
      [(hash? j)
       (cond
         [(hash-ref j 'schema #f)
          (unless (member (hash-ref j 'schema) log-schemas)
            (fail (format "unknown schema: ~a" (hash-ref j 'schema))))
          (hash-set! meta 'dbc (hash-ref j 'dbc "unknown"))]
         [(hash-ref j 'gap #f)
          (hash-set! meta 'gaps (add1 (hash-ref meta 'gaps 0)))
          (hash-set! meta 'skipped
                     (+ (hash-ref meta 'skipped 0)
                        (hash-ref (hash-ref j 'gap) 'skipped)))]
         [(hash-ref j 'end #f)
          (set! seen-end? #t)
          (define end (hash-ref j 'end))
          (hash-set! meta 'footer (hasheq 'frames (hash-ref end 'frames)
                                          'gaps (hash-ref end 'gaps)
                                          'skipped (hash-ref end 'skipped)))]
         [(hash-has-key? j 'seq)
          (define data (hex->bytes (hash-ref j 'data)))
          (unless data (fail (format "line ~a: data is not whole hex bytes" n)))
          ;; /1 lines carry no fd keys, /2 no ch — classic and channel 0
          ;; are the default cases.
          (set! frames
                (cons (frame (hash-ref j 'seq)
                             (hash-ref j 'id)
                             (hash-ref j 'ext)
                             (hash-ref j 'dlc)
                             data
                             (hash-ref j 'ts)
                             (if (hash-ref j 'fd #f) 'fd 'classic)
                             (hash-ref j 'brs #f)
                             (hash-ref j 'esi #f)
                             (hash-ref j 'ch 0))
                      frames))]
         [else (fail (format "line ~a: unrecognized record" n))])]
      [else (fail (format "line ~a: not a JSON object" n))]))
  (unless (hash-has-key? meta 'dbc) (fail "missing header"))
  (unless seen-end? (fail "missing footer (truncated log?)"))
  ;; The footer is a claim; verify it.
  (define footer (hash-ref meta 'footer))
  (define counted (hasheq 'frames (length frames)
                          'gaps (hash-ref meta 'gaps 0)
                          'skipped (hash-ref meta 'skipped 0)))
  (define claimed (hasheq 'frames (hash-ref footer 'frames)
                          'gaps (hash-ref footer 'gaps)
                          'skipped (hash-ref footer 'skipped)))
  (unless (equal? counted claimed)
    (fail (format "footer mismatch: claims ~a, counted ~a" claimed counted)))
  (values (hasheq 'dbc (hash-ref meta 'dbc)
                  'frames (hash-ref footer 'frames)
                  'gaps (hash-ref footer 'gaps)
                  'skipped (hash-ref footer 'skipped))
          (reverse frames)))

(define (log-frames-count frames) (length frames))

;; ---- replay -----------------------------------------------------------------

;; Pure tick face: the frames due by until-ms, in log order. Deterministic
;; — the same frames and the same order on every call.
(define (replay-events frames [until-ms +inf.0])
  (for/list ([f (in-list frames)]
             #:when (<= (frame-ts f) until-ms))
    f))
