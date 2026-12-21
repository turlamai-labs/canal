#lang racket/base

;; LDF (LIN Description File) import — the read-only symbol face for the
;; LIN bus. The subset we read, honestly scoped:
;;   LIN_description_file / protocol+language version / speed
;;   Nodes { Master: name, ... ; Slaves: a, b ; }
;;   Signals { name: size, init, pub, subs ; }
;;   Frames  { name: id, publisher, size { signal, offset ; } }
;;   Schedule_tables { name { Frame delay N ms ; } }
;; Anything else (node attributes, sporadic frames, diagnostic frames,
;; signal encoding types) is COUNTED with a first sample — never
;; silently dropped (the ASC import discipline).

(require racket/file
         racket/list
         racket/string)

(provide (struct-out ldf-signal)
         (struct-out ldf-frame)
         (struct-out ldf-schedule)
         (struct-out ldf-db)
         read-ldf
         read-ldf-bytes
         ldf-summary)

(struct ldf-signal (name size init publisher subscribers) #:transparent)
(struct ldf-frame (name id publisher size signals) #:transparent)
;; signals: (list (list signal-name offset-bit) ...)
(struct ldf-schedule (name entries) #:transparent)
;; entries: (list (list frame-name delay-ms) ...)
(struct ldf-db (protocol-version speed master slaves signals frames
                               schedules)
  #:transparent)

(define unread-section-rx
  #px"^(Node_attributes|Sporadic_frames|Signal_encoding_types|Signal_representation|Diagnostic_frames|Diagnostic_schedules)")

;; ---- line-level helpers -------------------------------------------------------

(define (strip-statement l)
  ;; drop a trailing statement semicolon; interior semicolons survive
  (string-trim (regexp-replace #px";[[:space:]]*$" l "")))

(define (index-of-char l ch)
  (let loop ([i 0])
    (cond
      [(= i (string-length l)) (error 'ldf "no ~a in ~a" ch l)]
      [(eqv? (string-ref l i) ch) i]
      [else (loop (add1 i))])))

;; The header line may open and close its block inline (the common LDF
;; shape `Frame: 1, pub, 2 { sig, 0 ; }`): everything after the opening
;; brace belongs to the block.
(define (after-brace l)
  (substring l (add1 (index-of-char l #\{))))

(define (read-ldf-lines raw)
  (filter (lambda (l) (non-empty-string? l))
          (map string-trim
               (string-split (bytes->string/utf-8 raw #f) #px"\r?\n"))))

;; One element per LDF statement: a compact line may carry several
;; `a ; b ; c` statements inside one block (no quoted string in our
;; subset holds a semicolon).
(define (statements-of lines)
  (filter (lambda (x) (non-empty-string? x))
          (map string-trim
               (append-map (lambda (l) (string-split l ";")) lines))))

;; Fold lines until a closing brace. The brace may ride at the END of a
;; content line (the single-line block shape `..., 0 ; }`) — strip it,
;; keep the content, close the block there. Answers (values inner rest).
(define (read-until-brace lines)
  (let loop ([acc '()] [more lines])
    (cond
      [(null? more) (values (reverse acc) '())]
      [else
       (define raw (first more))
       (define closed? (string-suffix? raw "}"))
       (define l (strip-statement
                  (if closed?
                      (substring raw 0 (sub1 (string-length raw)))
                      raw)))
       (cond
         [(string=? l "")
          (if closed?
              (values (reverse acc) (rest more))
              (loop acc (rest more)))]
         [(string-prefix? l "}")
          (define tail (string-trim (substring l 1)))
          (values (reverse acc)
                  (if (string=? tail "")
                      (rest more)
                      (cons tail (rest more))))]
         [closed? (values (reverse (cons l acc)) (rest more))]
         [else (loop (cons l acc) (rest more))])])))

(define (parse-num v)
  (define t (string-trim v))
  (or (string->number t)
      (and (regexp-match? #px"^0[xX][0-9a-fA-F]+$" t)
           (string->number (substring t 2) 16))
      0))

;; ---- Signals --------------------------------------------------------------

(define signal-rx
  #px"^([A-Za-z0-9_]+)[[:space:]]*:[[:space:]]*([0-9]+),[[:space:]]*([^,]+?),[[:space:]]*([A-Za-z0-9_]+),[[:space:]]*(.*?)[[:space:]]*;?[[:space:]]*$")

(define (parse-signal-line l)
  (define m (regexp-match signal-rx l))
  (and m
       (ldf-signal (second m)
                   (parse-num (third m))
                   (parse-num (fourth m))
                   (fifth m)
                   (filter (lambda (x) (non-empty-string? x))
                           (map string-trim (string-split (sixth m) ","))))))

;; ---- Frames ------------------------------------------------------------------

(define frame-head-rx
  #px"^([A-Za-z0-9_]+)[[:space:]]*:[[:space:]]*([0-9]+),[[:space:]]*([A-Za-z0-9_]+),[[:space:]]*([0-9]+)[[:space:]]*\\{")
(define frame-sig-rx
  #px"^([A-Za-z0-9_]+)[[:space:]]*,[[:space:]]*([0-9]+)[[:space:]]*;?[[:space:]]*$")

(define (parse-frame-body inner)
  (filter
   values
   (for/list ([il (statements-of inner)])
     (define sm (regexp-match frame-sig-rx il))
     (and sm (list (second sm) (parse-num (third sm)))))))

;; Stops at the section's own closing brace — the walker needs the rest.
(define (parse-frames-section lines)
  (let loop ([lines lines] [frames '()])
    (if (null? lines)
        (values (reverse frames) '())
        (let* ([l (string-trim (first lines))]
               [m (regexp-match frame-head-rx l)])
          (cond
            [(string-prefix? l "}")
             (values (reverse frames) (rest lines))]
            [(and (not m) (string-suffix? l "}"))
             (values (reverse frames) (rest lines))]
            [(or (string=? l "") (not m)) (loop (rest lines) frames)]
            [else
             (let-values ([(inner more)
                           (read-until-brace
                            (cons (after-brace l) (rest lines)))])
               (loop more
                     (cons (ldf-frame (second m)
                                      (parse-num (third m))
                                      (fourth m)
                                      (parse-num (fifth m))
                                      (parse-frame-body inner))
                           frames)))])))))

;; ---- Schedule tables -----------------------------------------------------------

(define sched-head-rx #px"^([A-Za-z0-9_]+)[[:space:]]*\\{")
(define sched-entry-rx
  #px"^([A-Za-z0-9_]+)[[:space:]]+delay[[:space:]]+([0-9]+)[[:space:]]*ms[[:space:]]*;?[[:space:]]*$")

(define (parse-schedule-body inner)
  (filter
   values
   (for/list ([il (statements-of inner)])
     (define em (regexp-match sched-entry-rx il))
     (and em (list (second em) (parse-num (third em)))))))

;; Same discipline as the frames section: stop at the closing brace.
(define (parse-schedules-section lines)
  (let loop ([lines lines] [schedules '()])
    (if (null? lines)
        (values (reverse schedules) '())
        (let* ([l (string-trim (first lines))]
               [m (regexp-match sched-head-rx l)])
          (cond
            [(string-prefix? l "}")
             (values (reverse schedules) (rest lines))]
            [(and (not m) (string-suffix? l "}"))
             (values (reverse schedules) (rest lines))]
            [(or (string=? l "") (not m)) (loop (rest lines) schedules)]
            [else
             (let-values ([(inner more)
                           (read-until-brace
                            (cons (after-brace l) (rest lines)))])
               (loop more
                     (cons (ldf-schedule (second m)
                                         (parse-schedule-body inner))
                           schedules)))])))))

;; ---- the file walker ------------------------------------------------------------

(define (read-ldf path)
  (read-ldf-bytes (file->bytes path)))

(define (read-ldf-bytes raw)
  (define lines (read-ldf-lines raw))
  (define protocol-version #f)
  (define speed #f)
  (define master #f)
  (define slaves '())
  (define signals '())
  (define frames '())
  (define schedules '())
  (define skipped 0)
  (define first-skipped #f)
  (define (skip! what)
    (set! skipped (add1 skipped))
    (unless first-skipped (set! first-skipped what)))
  (let loop ([lines lines])
    (unless (null? lines)
      (define l (strip-statement (first lines)))
      (cond
        [(string=? l "") (loop (rest lines))]
        [(regexp-match? #px"^LIN_description_file" l) (loop (rest lines))]
        [(regexp-match? #px"^LIN_protocol_version" l)
         (define m (regexp-match #px"=[[:space:]]*\"([^\"]+)\"" l))
         (when m (set! protocol-version (second m)))
         (loop (rest lines))]
        [(regexp-match? #px"^LIN_language_version" l) (loop (rest lines))]
        [(regexp-match? #px"^LIN_speed" l)
         (define m (regexp-match #px"=[[:space:]]*([0-9]+)" l))
         (when m (set! speed (parse-num (second m))))
         (loop (rest lines))]
        [(regexp-match? #px"^Nodes[[:space:]]*\\{" l)
         (define-values (inner more)
           (read-until-brace (cons (after-brace l) (rest lines))))
         (for ([il (statements-of inner)])
           (cond
             [(regexp-match? #px"^Master:" il)
              (define m (regexp-match #px"^Master:[[:space:]]*([A-Za-z0-9_]+)"
                                      il))
              (when m (set! master (second m)))]
             [(regexp-match? #px"^Slaves:" il)
              (set! slaves
                    (filter (lambda (x) (non-empty-string? x))
                            (map string-trim
                                 (string-split
                                  (substring il (string-length "Slaves:"))
                                  ","))))]))
         (loop more)]
        [(regexp-match? #px"^Signals[[:space:]]*\\{" l)
         (define-values (inner more)
           (read-until-brace (cons (after-brace l) (rest lines))))
         (set! signals
               (filter values (map parse-signal-line (statements-of inner))))
         (loop more)]
        [(regexp-match? #px"^Frames[[:space:]]*\\{" l)
         (define-values (fs more)
           (parse-frames-section (cons (after-brace l) (rest lines))))
         (set! frames fs)
         (loop more)]
        [(regexp-match? #px"^Schedule_tables[[:space:]]*\\{" l)
         (define-values (ss more)
           (parse-schedules-section (cons (after-brace l) (rest lines))))
         (set! schedules ss)
         (loop more)]
        [(string-prefix? l "}") (loop (rest lines))]
        [(regexp-match? unread-section-rx l)
         (define-values (_inner more)
           (read-until-brace (cons (after-brace l) (rest lines))))
         (skip! l)
         (loop more)]
        [else
         (skip! l)
         (loop (rest lines))])))
  (values (ldf-db protocol-version (or speed 19200) master slaves
                  signals frames schedules)
          (hasheq 'skipped skipped 'first-skipped first-skipped)))

(define (ldf-summary db)
  (hasheq 'protocol (or (ldf-db-protocol-version db) "1.x")
          'speed (ldf-db-speed db)
          'master (ldf-db-master db)
          'slaves (ldf-db-slaves db)
          'signals (length (ldf-db-signals db))
          'frames (length (ldf-db-frames db))
          'schedules (length (ldf-db-schedules db))))
