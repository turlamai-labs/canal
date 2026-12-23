#lang racket/base

;; Agent-entry contract (#4): the operation table is the truth for both
;; surfaces, and the family gates hold — deterministic JSON, exit codes
;; that never lie, bounded failure evidence. Run with `raco test
;; app/agent-contract-test.rkt` (CI runs it on Linux and macOS: the MCP
;; server subprocess needs the SocketCAN-capable engine build).

(require json
         rackunit
         racket/file
         racket/list
         racket/port
         racket/runtime-path
         racket/string
         "cli.rkt"
         "mcp-tools.rkt"
         "operations.rkt")

;; runtime-path survives `raco test` (compiled), where syntax-source no
;; longer names the source file.
(define-runtime-path repo-root "..")

;; subprocess only takes file-stream ports; stdout and stderr land in
;; temporary files that are read back and removed.
(define (run/wait stdin . argv)
  (define out-path (make-temporary-file "canal-out-~a"))
  (define err-path (make-temporary-file "canal-err-~a"))
  (define out (open-output-file out-path #:exists 'truncate))
  (define err (open-output-file err-path #:exists 'truncate))
  ;; subprocess answers just the process when all three streams are
  ;; ports, otherwise process + the ports it created; keep the process.
  (define p
    (car (call-with-values
          (lambda () (apply subprocess out stdin err (find-executable-path "racket") argv))
          list)))
  (close-output-port out)
  (close-output-port err)
  (subprocess-wait p)
  (define status (subprocess-status p))
  (define out-text (file->string out-path))
  (define err-text (file->string err-path))
  (delete-file out-path)
  (delete-file err-path)
  (values status out-text err-text))

;; ---- the table is complete ----------------------------------------------------

(define table (agent-operations))
(define table-mcp (map (lambda (r) (hash-ref r 'name))
                       (filter (lambda (r) (string=? (hash-ref r 'surface) "MCP")) table)))
(define table-cli (map (lambda (r) (hash-ref r 'name))
                       (filter (lambda (r) (string=? (hash-ref r 'surface) "CLI")) table)))

(check-equal? (sort table-mcp string<?)
              (sort (map (lambda (t) (hash-ref t 'name)) TOOL-DEFS) string<?)
              "every MCP tool is in the table and nothing else")
(check-equal? (sort table-cli string<?) (sort CLI-COMMANDS string<?))
(for ([r (in-list table)])
  (check-true (and (member (hash-ref r 'permission) '(read bus-write file-read file-write)) #t)
              (format "permission of ~a" (hash-ref r 'name))))

;; The committed document matches the module (regenerate with
;; `racket app/operations.rkt --markdown > docs/AGENT-OPERATIONS.md`).
(define doc-path (build-path repo-root "docs" "AGENT-OPERATIONS.md"))
(check-true (file-exists? doc-path) "docs/AGENT-OPERATIONS.md exists")
(define doc (string-replace (file->string doc-path) "\r\n" "\n"))
(check-equal? (string-trim doc #:left? #f) (string-trim (operation-table-markdown) #:left? #f)
              "docs/AGENT-OPERATIONS.md is up to date")

;; ---- MCP: tools/list answers exactly the table --------------------------------

(define mcp (build-path repo-root "app" "mcp.rkt"))
(define requests
  (string-append
   (jsexpr->string (hasheq 'jsonrpc "2.0" 'id 1 'method "initialize"
                           'params (hasheq 'protocolVersion "2024-11-05"
                                           'capabilities (hasheq)
                                           'clientInfo (hasheq 'name "contract" 'version "1"))))
   "\n"
   (jsexpr->string (hasheq 'jsonrpc "2.0" 'method "notifications/initialized")) "\n"
   (jsexpr->string (hasheq 'jsonrpc "2.0" 'id 2 'method "tools/list")) "\n"))
;; subprocess needs a file-stream stdin, so the request lines go through
;; a temporary file.
(define mcp-stdin (make-temporary-file "canal-mcp-~a.jsonl"))
(call-with-output-file mcp-stdin #:exists 'truncate
  (lambda (o) (display requests o) (flush-output o)))
(define mcp-in (open-input-file mcp-stdin))
(define-values (mcp-status mcp-out mcp-err)
  (run/wait mcp-in (path->string mcp)))
(close-input-port mcp-in)
(delete-file mcp-stdin)
(check-equal? mcp-status 0 "MCP server exits cleanly on EOF")
(define replies
  (for/list ([line (in-list (string-split mcp-out "\n"))]
             #:unless (string=? (string-trim line) ""))
    (with-handlers ([exn:fail? (lambda (_) #f)]) (string->jsexpr line))))
(define listed
  (for/list ([r (in-list replies)] #:when (and (hash? r) (= (hash-ref r 'id 0) 2)))
    (hash-ref r 'result)))
(check-equal? (length listed) 1 "one tools/list answer")
(define listed-names (map (lambda (t) (hash-ref t 'name)) (hash-ref (first listed) 'tools)))
(check-equal? (sort listed-names string<?) (sort table-mcp string<?)
              "MCP tools/list equals the table's MCP rows")

;; ---- CLI: success, failure, bounded evidence -----------------------------------

(define cli (build-path repo-root "app" "cli.rkt"))
(define demo-dbc (build-path repo-root "examples" "demo.dbc"))

;; success: exit 0, deterministic JSON, the documented schema
(define-values (s1 o1 e1) (run/wait #f (path->string cli) "dump" "--dbc" (path->string demo-dbc)
                                    "--duration-ms" "60" "--limit" "20"))
(check-equal? s1 0)
(define dump (string->jsexpr o1))
(check-equal? (hash-ref dump 'schema) "canal.dump/1")
(check-true (hash-ref dump 'ok))
(define-values (s1b o1b _) (run/wait #f (path->string cli) "dump" "--dbc" (path->string demo-dbc)
                                     "--duration-ms" "60" "--limit" "20"))
(check-equal? o1 o1b "same arguments, same bytes")

;; failure: a missing DBC answers exit 3, a single error JSON object on
;; stdout (ok false, stable error key, detail naming the DBC path) and a
;; bounded stderr
(define-values (s2 o2 e2) (run/wait #f (path->string cli) "dump" "--dbc" "no-such-file.dbc"))
(check-equal? s2 3)
(define failed (string->jsexpr o2))
(check-false (hash-ref failed (quote ok)) "a failed run still answers JSON")
(check-equal? (hash-ref failed (quote error)) "dbc")
(check-true (regexp-match? "dbc" (format "~a" (hash-ref failed (quote detail)))) "the error detail names the DBC")
(check-true (< (string-length e2) 4096) "failure evidence is bounded")

;; usage errors: exit 2, empty stdout
(define-values (s3 o3 _e3) (run/wait #f (path->string cli) "record"))
(check-equal? s3 2)
(check-equal? (string-trim o3) "")
(define-values (s4 o4 _e4) (run/wait #f (path->string cli) "bogus"))
(check-equal? s4 2)
(check-equal? (string-trim o4) "")

(displayln "agent-contract-test: ok")
