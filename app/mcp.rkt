#lang racket/base

;; Canal MCP server — the agent-facing surface over stdio JSON-RPC 2.0
;; (MCP stdio transport, family pattern). Exposes the SAME route
;; procedures the GUI drives: one engine, one truth — the agent sees
;; the workbench, never a parallel API. One process, sequential
;; requests, exits on EOF; nothing is written to stdout except protocol
;; responses.
;;
;; Run: racket app/mcp.rkt  (an MCP client connects over stdio)

(require json
         racket/port
         racket/string
         "../shared/engine/main.rkt"
         "mcp-tools.rkt")

(define PROTOCOL-VERSION "2024-11-05")
(provide PROTOCOL-VERSION handle)

;; ---- tool dispatch ---------------------------------------------------------

;; args helpers: JSON integers arrive exact; missing keys answer the
;; default so every tool is callable with a minimal object.
(define (arg-int args key default)
  (define v (hash-ref args key #f))
  (if (exact-integer? v) v default))

(define (arg-str args key default)
  (define v (hash-ref args key #f))
  (if (string? v) v default))

;; Canal route responses are jsexpr-shaped EXCEPT their symbol values
;; (error-key, and any symbol a future route adds): JSON wants strings.
;; One deep conversion at the protocol boundary — the routes stay as the
;; engine answers them (one truth), the wire gets legal JSON.
(define (json-safe v)
  (cond
    [(symbol? v) (symbol->string v)]
    [(hash? v)
     (for/hasheq ([(k val) (in-hash v)])
       (values k (json-safe val)))]
    [(list? v) (map json-safe v)]
    [(pair? v) (cons (json-safe (car v)) (json-safe (cdr v)))]
    [else v]))

(define (call-tool name args)
  (case name
    [("canal_connect")
     (bus-connect-iface "en" (arg-str args 'interface "virtual"))]
    [("canal_connect_channels")
     (bus-connect-channels (arg-str args 'ifaces "virtual") "en")]
    [("canal_stop") (bus-stop "en")]
    [("canal_interfaces") (bus-interfaces "en")]
    [("canal_send")
     (bus-send (arg-int args 'id 0) (arg-int args 'ext 0)
               (arg-str args 'data "") "en")]
    [("canal_send_fd")
     (bus-send-fd (arg-int args 'id 0) (arg-int args 'ext 0)
                  (arg-str args 'data "")
                  (arg-int args 'brs 1) (arg-int args 'esi 0) "en")]
    [("canal_send_ch")
     (bus-send-ch (arg-int args 'id 0) (arg-int args 'ext 0)
                  (arg-str args 'data "")
                  (arg-int args 'ch 0) (arg-int args 'fd 0)
                  (arg-int args 'brs 1) (arg-int args 'esi 0) "en")]
    [("canal_send_seq")
     (bus-send-seq (hash-ref args 'entries '()) "en")]
    [("canal_seq_stop") (seq-stop "en")]
    [("canal_trace_poll")
     (trace-poll (arg-int args 'cursor 0) (arg-int args 'limit 200) "en")]
    [("canal_trace_stats") (trace-stats (arg-int args 'bitrate 500000) "en")]
    [("canal_trace_clear") (trace-clear "en")]
    [("canal_decode")
     (trace-decode (arg-int args 'id 0) (arg-int args 'ext 0)
                   (arg-str args 'data "") "en")]
    [("canal_encode")
     (trace-encode (arg-int args 'id 0) (arg-int args 'ext 0)
                   (hash-ref args 'signals (hasheq)) "en")]
    [("canal_signals_live") (signals-live "en")]
    [("canal_restbus_state") (restbus-state "en")]
    [("canal_restbus_toggle")
     (restbus-toggle (arg-int args 'id 0) (arg-int args 'ext 0) "en")]
    [("canal_restbus_shape")
     (restbus-shape (arg-int args 'id 0) (arg-int args 'ext 0)
                    (arg-str args 'kind "counter")
                    (arg-int args 'offset 0) (arg-int args 'amplitude 100)
                    (arg-int args 'ticks 20) "en")]
    [("canal_record_start")
     (log-record-start (arg-str args 'path "") "en")]
    [("canal_record_stop") (log-record-stop "en")]
    [("canal_log_state") (log-state "en")]
    [("canal_replay") (replay-start (arg-str args 'path "") "en")]
    [("canal_dbc_open") (dbc-open-path (arg-str args 'path "") "en")]
    [("canal_diag_open")
     (diag-open (arg-int args 'txId #x7E0) (arg-int args 'rxId #x7E8)
                (arg-int args 'ch 0) (arg-int args 'dlen 8)
                (arg-int args 'sim 1) "en")]
    [("canal_diag_send") (diag-send (arg-str args 'request "") "en")]
    [("canal_diag_state") (diag-state "en")]
    [("canal_diag_close") (diag-close "en")]
    [("canal_diag_dtc") (diag-dtc (arg-int args 'clear 0) "en")]
    [("canal_diag_obd")
     (diag-obd (arg-int args 'service 1) (arg-int args 'pid 0) "en")]
    [("canal_doip_open")
     (doip-open (arg-str args 'host "127.0.0.1")
                (arg-int args 'port 13400) (arg-int args 'sim 1) "en")]
    [("canal_doip_send") (doip-send (arg-str args 'request "") "en")]
    [("canal_doip_state") (doip-state "en")]
    [("canal_doip_close") (doip-close "en")]
    [("canal_doip_discover") (doip-discover (arg-int args 'windowMs 600) "en")]
    [("canal_odx_open_path") (odx-open-path (arg-str args 'path "") "en")]
    [("canal_odx_load_sample") (odx-load-sample "en")]
    [("canal_odx_state") (odx-state "en")]
    [("canal_odx_services") (odx-services (arg-str args 'layer "") "en")]
    [("canal_lin_open") (lin-open (arg-str args 'path "") "en")]
    [("canal_lin_state") (lin-state "en")]
    [("canal_lin_stop") (lin-stop "en")]
    [("canal_lin_trace")
     (lin-trace (arg-int args 'after -1) (arg-int args 'limit 200) "en")]
    [("canal_dbc_load_sample") (dbc-load-sample "en")]
    [("canal_dbc_state") (dbc-state "en")]
    [else (error "unknown tool: ~a" name)]))

;; ---- protocol loop ------------------------------------------------------------

(define (handle msg)
  (define id (hash-ref msg 'id #f))
  (define method (hash-ref msg 'method #f))
  (case method
    [("initialize")
     (hasheq 'jsonrpc "2.0" 'id id
             'result (hasheq 'protocolVersion PROTOCOL-VERSION
                             'capabilities (hasheq 'tools (hasheq))
                             'serverInfo (hasheq 'name "canal"
                                                 'version app-version)))]
    [("notifications/initialized") (void)]
    [("tools/list")
     (hasheq 'jsonrpc "2.0" 'id id 'result (hasheq 'tools TOOL-DEFS))]
    [("tools/call")
     (define params (hash-ref msg 'params (hasheq)))
     (define name (hash-ref params 'name ""))
     (define args (hash-ref params 'arguments (hasheq)))
     (with-handlers
         ([exn:fail?
           (lambda (e)
             (hasheq 'jsonrpc "2.0" 'id id
                     'result (hasheq
                              'content
                              (list (hasheq 'type "text"
                                            'text (format "error: ~a"
                                                          (exn-message e))))
                              'isError #t)))])
       (define payload (call-tool name args))
       (hasheq 'jsonrpc "2.0" 'id id
               'result (hasheq
                        'content
                        (list (hasheq 'type "text"
                                      'text (jsexpr->string
                                             (json-safe payload)))))))]
    [("ping") (hasheq 'jsonrpc "2.0" 'id id 'result (hasheq))]
    [else
     (if id
         (hasheq 'jsonrpc "2.0" 'id id
                 'error (hasheq 'code -32601 'message "method not found"))
         (void))]))

(define (serve)
  (let loop ()
    (define line (read-line))
    (unless (eof-object? line)
      (define msg
        (with-handlers ([exn:fail? (lambda (_e) #f)])
          (string->jsexpr line)))
      (when (hash? msg)
        (define response (handle msg))
        (when (hash? response)
          (write-json response)
          (newline)
          (flush-output)))
      (loop))))

(module+ main (serve))

(module+ test
  (require rackunit
           racket/list)
  ;; The protocol contract, in process: initialize, list, and a real
  ;; workbench drive — connect, stimulus, poll, statistics, cleanup.
  (define (call method args)
    (handle (hasheq 'jsonrpc "2.0" 'id 1 'method method
                    'params args)))
  (define init (handle (hasheq 'jsonrpc "2.0" 'id 1 'method "initialize")))
  (check-equal? (hash-ref (hash-ref init 'result) 'protocolVersion)
                PROTOCOL-VERSION)
  (define listed (hash-ref (hash-ref (call "tools/list" (hasheq)) 'result) 'tools))
  (check-true (if (member "canal_connect"
                          (map (lambda (t) (hash-ref t 'name)) listed))
                  #t #f))
  (check-true (>= (length listed) 20))
  (define (payload msg)
    (define content (hash-ref (hash-ref msg 'result) 'content))
    (string->jsexpr (hash-ref (first content) 'text)))
  (define connected (payload (call "tools/call"
                                   (hasheq 'name "canal_connect"
                                           'arguments (hasheq)))))
  (check-true (hash-ref connected 'ok))
  (define sent (payload (call "tools/call"
                              (hasheq 'name "canal_send"
                                      'arguments (hasheq 'id #x123
                                                         'data "DEADBEEF")))))
  (check-true (hash-ref sent 'ok))
  (sleep 0.10)
  (define polled (payload (call "tools/call"
                                (hasheq 'name "canal_trace_poll"
                                        'arguments (hasheq 'cursor 0
                                                           'limit 500)))))
  (check-true (hash-ref polled 'ok))
  (check-true (pair? (hash-ref polled 'frames)))
  (define stats (payload (call "tools/call"
                               (hasheq 'name "canal_trace_stats"
                                       'arguments (hasheq)))))
  (check-true (hash-ref stats 'ok))
  (check-true (pair? (hash-ref stats 'ids)))
  ;; The diagnostics face: open with the sim ECU, read the VIN.
  (define d-open (payload (call "tools/call"
                                (hasheq 'name "canal_diag_open"
                                        'arguments (hasheq)))))
  (check-true (hash-ref d-open 'ok))
  (define d-vin (payload (call "tools/call"
                               (hasheq 'name "canal_diag_send"
                                       'arguments (hasheq 'request "22F190")))))
  (check-true (hash-ref d-vin 'positive))
  ;; The payload is hex: match the canned VIN's encoded prefix.
  (check-true (if (regexp-match? "43414E414C53494D"
                                 (string-upcase (hash-ref d-vin 'payload "")))
                   #t #f))
  (define d-closed (payload (call "tools/call"
                                  (hasheq 'name "canal_diag_close"
                                          'arguments (hasheq)))))
  (check-true (hash-ref d-closed 'ok))

  ;; The DTC fault memory face: read decodes the sim's canned memory;
  ;; clear moves every status to the post-clear state. (The stop above
  ;; reaped the previous session with its bus — reconnect first.)
  (define reconnected (payload (call "tools/call"
                                     (hasheq 'name "canal_connect"
                                             'arguments (hasheq)))))
  (check-true (hash-ref reconnected 'ok))
  (define d2-open (payload (call "tools/call"
                                 (hasheq 'name "canal_diag_open"
                                         'arguments (hasheq)))))
  (check-true (hash-ref d2-open 'ok))
  (define d-dtc (payload (call "tools/call"
                               (hasheq 'name "canal_diag_dtc"
                                       'arguments (hasheq)))))
  (check-true (hash-ref d-dtc 'ok))
  (check-equal? (length (hash-ref d-dtc 'rows)) 3)
  (check-equal? (hash-ref (first (hash-ref d-dtc 'rows)) 'code) "0x010870")
  (define d-dtc-c (payload (call "tools/call"
                                 (hasheq 'name "canal_diag_dtc"
                                         'arguments (hasheq 'clear 1)))))
  (check-true (hash-ref d-dtc-c 'ok))
  (check-true (andmap (lambda (r) (= (hash-ref r 'status) #x50))
                      (hash-ref d-dtc-c 'rows)))
  (define d2-closed (payload (call "tools/call"
                                   (hasheq 'name "canal_diag_close"
                                           'arguments (hasheq)))))
  (check-true (hash-ref d2-closed 'ok))

  ;; The multichannel face: two virtual channels, one send tagged onto
  ;; channel 1 — the same engine the GUI drives, over the same routes.
  (define mc (payload (call "tools/call"
                            (hasheq 'name "canal_connect_channels"
                                    'arguments (hasheq 'ifaces
                                                       "virtual,virtual")))))
  (check-true (hash-ref mc 'ok))
  (check-equal? (hash-ref mc 'channels) 2)
  (define sent-ch (payload (call "tools/call"
                                (hasheq 'name "canal_send_ch"
                                        'arguments (hasheq 'id #x404
                                                           'data "AB"
                                                           'ch 1)))))
  (check-true (hash-ref sent-ch 'ok))
  (check-equal? (hash-ref sent-ch 'ch) 1)
  (define bad-ch (payload (call "tools/call"
                               (hasheq 'name "canal_send_ch"
                                       'arguments (hasheq 'id #x404
                                                          'data "AB"
                                                          'ch 9)))))
  ;; The family contract: a bad channel answers ok=false with the
  ;; stable key (a JSON string after the boundary), never an exception.
  (check-false (hash-ref bad-ch 'ok))
  (check-equal? (hash-ref bad-ch 'error-key) "err-bad-channel")
  (define stopped (payload (call "tools/call"
                                (hasheq 'name "canal_stop"
                                        'arguments (hasheq)))))
  (check-true (hash-ref stopped 'ok))

  ;; The LIN face: the sample network over the same stdio boundary —
  ;; open, watch the schedule flow, stop.
  (define l-open (payload (call "tools/call"
                                (hasheq 'name "canal_lin_open"
                                        'arguments (hasheq)))))
  (check-true (hash-ref l-open 'ok))
  (sleep 0.25)
  (define l-trace (payload (call "tools/call"
                                 (hasheq 'name "canal_lin_trace"
                                         'arguments (hasheq 'limit 50)))))
  (check-true (hash-ref l-trace 'ok))
  (check-true (> (length (hash-ref l-trace 'frames)) 2))
  ;; Frames carry protected ids and checksums (spec parity visible:
  ;; the sample's id 16 answers PID 0x50).
  (check-true (if (findf (lambda (f)
                           (= (hash-ref f 'protectedId) #x50))
                         (hash-ref l-trace 'frames))
                  #t #f))
  (define l-state (payload (call "tools/call"
                                 (hasheq 'name "canal_lin_state"
                                         'arguments (hasheq)))))
  (check-true (hash-ref l-state 'open))
  (define l-stopped (payload (call "tools/call"
                                   (hasheq 'name "canal_lin_stop"
                                           'arguments (hasheq)))))
  (check-true (hash-ref l-stopped 'ok))

  ;; The ODX symbol layer over the same stdio boundary: sample loads,
  ;; the directory answers static requests, state says loaded.
  (define ox (payload (call "tools/call"
                            (hasheq 'name "canal_odx_load_sample"
                                    'arguments (hasheq)))))
  (check-true (hash-ref ox 'ok))
  (define ox-dir (payload (call "tools/call"
                                 (hasheq 'name "canal_odx_services"
                                         'arguments (hasheq)))))
  (check-true (hash-ref ox-dir 'ok))
  (check-equal? (hash-ref ox-dir 'layer) "DoorBase")
  (check-true (if (findf (lambda (x)
                           (and (equal? (hash-ref x 'name) "ReadVIN")
                                (equal? (hash-ref x 'request) "22F190")))
                         (hash-ref ox-dir 'services))
                  #t #f))
  (define ox-state (payload (call "tools/call"
                                  (hasheq 'name "canal_odx_state"
                                          'arguments (hasheq)))))
  (check-true (hash-ref ox-state 'loaded))

  ;; The DoIP seat over stdio: loopback sim entity, VIN read, close.
  (define dp (payload (call "tools/call"
                            (hasheq 'name "canal_doip_open"
                                    'arguments (hasheq)))))
  (check-true (hash-ref dp 'ok))
  (check-true (hash-ref dp 'sim))
  (define dp-vin (payload (call "tools/call"
                                 (hasheq 'name "canal_doip_send"
                                         'arguments (hasheq 'request
                                                            "22F190")))))
  (check-true (hash-ref dp-vin 'positive))
  (check-true (if (regexp-match? "43414E414C53494D"
                                 (string-upcase
                                  (hash-ref dp-vin 'payload "")))
                  #t #f))
  (define dp-closed (payload (call "tools/call"
                                   (hasheq 'name "canal_doip_close"
                                           'arguments (hasheq)))))
  (check-true (hash-ref dp-closed 'ok))
  ;; An unknown tool answers isError with the message, never a crash.
  (define bad (call "tools/call" (hasheq 'name "nope" 'arguments (hasheq))))
  (check-true (hash-ref (hash-ref bad 'result) 'isError))
  ;; The ping and a notification stay silent or well-formed.
  (check-true (hash? (call "ping" (hasheq))))
  (check-equal? (handle (hasheq 'jsonrpc "2.0" 'method "notifications/initialized"))
                (void)))
