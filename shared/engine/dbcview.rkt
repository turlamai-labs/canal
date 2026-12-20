#lang racket/base

;; One loaded DBC database plus decode services for the trace. Built on
;; the family `dbc` package (pure Racket, bit-exact against cantools).
;; Every database in this repository is synthetic.

(require racket/list
         dbc
         "bus.rkt"
         "frame.rkt")

(provide dbc-session?
         dbc-session-name
         dbc-session-by-id
         load-dbc-text
         load-dbc-bytes
         session-summary
         session-decode
         session-encode
         session-signal-names
         session-cycle-times
         dbc-schedule)

(struct dbc-session (name db by-id cycle-times) #:transparent)
;; by-id: (cons id extended?) -> message?
;; cycle-times: id -> period-ms, read from the Vector-standard
;; BA_ "GenMsgCycleTime" attributes.

;; Field accessor, named for callers (the struct's other accessors are
;; exported directly above).
(define (session-cycle-times session)
  (dbc-session-cycle-times session))

;; The live schedule a loaded database implies: one counter generator per
;; message at its GenMsgCycleTime (messages without one use default-ms),
;; ordered by id so the description stays deterministic. Callers fall
;; back to their own demo schedule when no database is loaded or the
;; database declares no cycle times.
(define (dbc-schedule db #:default-ms [default-ms 100])
  (schedule
   (sort
    (for/list ([m (in-hash-values (dbc-session-by-id db))])
      (spec (message-id m)
            (message-extended? m)
            (hash-ref (session-cycle-times db) (message-id m) default-ms)
            'counter
            (message-dlc m)
            (symbol->string (message-name m))))
    < #:key spec-id)))

;; Parse failure raises exn:fail — the caller maps it to a stable error
;; key with the parser's message as collapsible detail.
(define (load-dbc-text name text)
  (load-dbc-bytes name (string->bytes/utf-8 text)))

(define (load-dbc-bytes name data)
  (define db (parse-dbc (bytes->string/utf-8 data)))
  (define messages
    (for/list ([e (in-list (dbc-entries db))] #:when (entry-bo? e))
      (entry-bo-message e)))
  ;; The parser is tolerant (unrecognized sections become entry-unparsed),
  ;; so prose survives parsing. A database with no messages is not a
  ;; database — raise (callers map this to the stable err-dbc-parse key).
  (unless (pair? messages)
    (error 'load-dbc "no DBC messages found in ~a" name))
  ;; equal-based hash: cons keys are only comparable by equal? —
  ;; an eq-based table would accept the insert and miss every lookup.
  (define by-id
    (for/hash ([m (in-list messages)])
      (values (cons (message-id m) (message-extended? m)) m)))
  (define cycle-times
    (for*/hasheq ([e (in-list (dbc-entries db))]
                  #:when (and (entry-ba? e)
                              (equal? (entry-ba-name e) "GenMsgCycleTime")
                              (rational? (entry-ba-value e)))
                  [target (in-value (entry-ba-target e))]
                  #:when (and (list? target)
                              (pair? target)
                              (eq? (car target) 'bo)
                              (exact-integer? (cadr target))))
      (values (cadr target) (inexact->exact (entry-ba-value e)))))
  (dbc-session name db by-id cycle-times))

;; Trace-facing summary (route response shape).
(define (session-summary session [loaded? #t])
  (define messages (hash-values (dbc-session-by-id session)))
  (hasheq 'loaded loaded?
          'name (dbc-session-name session)
          'messages (length messages)
          'signals (for/sum ([m (in-list messages)])
                     (length (message-signals m)))
          'cycleTimes (hash-count (dbc-session-cycle-times session))))

;; Decode one frame payload against the loaded database. #f when the id
;; is unknown — unknown ids are normal on a real bus, never an error.
;; Payloads shorter than the message dlc are zero-padded (a short frame
;; on the wire is data, not an error); longer payloads pass as-is.
(define (session-decode session id extended? data)
  (define m (hash-ref (dbc-session-by-id session) (cons id extended?) #f))
  (cond
    [(not m) #f]
    [else
     (define dlc (message-dlc m))
     (define payload
       (if (< (bytes-length data) dlc)
           (bytes-append data (make-bytes (- dlc (bytes-length data)) 0))
           data))
     (hasheq 'message (message-name m)
             'dlc dlc
             'signals (message-decode m payload #:decode-choices? #t))]))

;; Signal names of one message, as strings — the encode form's field
;; list. Unknown ids answer '() (normal on a real bus, same contract as
;; decode).
(define (session-signal-names session id extended?)
  (define m (hash-ref (dbc-session-by-id session) (cons id extended?) #f))
  (if m
      (for/list ([sig (in-list (message-signals m))])
        (symbol->string (signal-name sig)))
      '()))

;; Encode a signal-value map (symbol -> real) into a DLC-sized payload —
;; the other half of the DBC full chain. Unknown ids answer #f (never an
;; error, same as decode); a signal name the message does not carry, or
;; an inactive multiplexed signal, raises exn:fail from the family codec
;; and the caller maps it to a stable key. Signals absent from the map
;; stay at zero bits (the codec's documented behavior).
;;
;; Enumerated signals accept either the raw number or the choice NAME
;; the decode face answers ("on", "off") — decode's exact inverse, so a
;; decoded view can be edited and sent back (the stimulus round-trip).
;; A name the signal's VAL_ table does not carry raises; a string on a
;; non-enumerated signal raises (never a silent zero).
(define (encode-choice-raw sig value)
  (for/first ([(raw name) (in-hash (signal-choices sig))]
              #:when (equal? name value))
    raw))

(define (encode-value m name value)
  (define sig (message-signal m name))
  (cond
    [(not (string? value)) value]
    [(and sig (signal-choices sig))
     (or (encode-choice-raw sig value)
         (error 'session-encode "~a is not a VAL_ choice of ~a"
                value name))]
    [sig (error 'session-encode
                "signal ~a is not enumerated; ~a must be a raw number"
                name value)]
    ;; Unknown signal name: the codec owns that error.
    [else value]))

(define (session-encode session id extended? values)
  (define m (hash-ref (dbc-session-by-id session) (cons id extended?) #f))
  (and m
       (hasheq 'message (message-name m)
               'dlc (message-dlc m)
               ;; NB: the parameter is `values`, so racket's values
               ;; function is shadowed here — for/fold, not for/hasheq.
               'data (message-encode m
                        (for/fold ([acc (hasheq)])
                            ([(name value) (in-hash values)])
                          (hash-set acc name (encode-value m name value)))))))
