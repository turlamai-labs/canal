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
         "../shared/engine/main.rkt")

(define PROTOCOL-VERSION "2024-11-05")

;; ---- tool schemas ----------------------------------------------------------

(define (schema-of properties required)
  (hasheq 'type "object"
          'properties properties
          'required required
          'additionalProperties #f))

(define (str-schema desc)
  (hasheq 'type "string" 'description desc))

(define (int-schema desc)
  (hasheq 'type "integer" 'description desc))

(define (tool-def name desc schema)
  (hasheq 'name name 'description desc 'inputSchema schema))

(define TOOL-DEFS
  (list
   (tool-def
    "canal_connect"
    "Connect the bus: 'virtual' (the synthetic restbus, hardware-free) or a SocketCAN row id like 'socketcan:vcan0' (Linux). Fresh session: the ring clears and a running recorder ends."
    (schema-of (hasheq 'interface (str-schema "Interface row id; omit for the virtual bus"))
               '()))
   (tool-def
    "canal_connect_channels"
    "Connect MULTIPLE channels at once: a comma list of 'virtual' and/or SocketCAN names (e.g. 'virtual,vcan0,vcan1'); channel index = list position. Mixed rigs run the generators on the first virtual channel and one socket per SocketCAN entry."
    (schema-of (hasheq 'ifaces (str-schema "Comma-separated channel list, e.g. 'virtual,vcan0'"))
               '("ifaces")))
   (tool-def
    "canal_stop"
    "Stop the bus. The trace keeps what it holds." (schema-of (hasheq) '()))
   (tool-def
    "canal_interfaces"
    "The adapter inventory: virtual always, SocketCAN rows only where they exist on this machine." (schema-of (hasheq) '()))
   (tool-def
    "canal_send"
    "Send one classic CAN frame (up to 8 data bytes) onto the live bus."
    (schema-of (hasheq 'id (int-schema "11-bit id, or 29-bit with ext=1")
                       'ext (int-schema "1 for a 29-bit extended id, 0 (default) classic")
                       'data (str-schema "Data hex, e.g. '01A57C' or '01 A5 7C'"))
               '("id" "data")))
   (tool-def
    "canal_send_fd"
    "Send one CAN FD frame (up to 64 data bytes, BRS/ESI flags)."
    (schema-of (hasheq 'id (int-schema "11-bit id, or 29-bit with ext=1")
                       'ext (int-schema "1 for a 29-bit extended id")
                       'data (str-schema "Data hex, up to 64 bytes")
                       'brs (int-schema "1 to switch to the fast data phase (default 1)")
                       'esi (int-schema "1 to set the error-state indicator"))
               '("id" "data")))
   (tool-def
    "canal_send_ch"
    "Send one frame on an explicit channel: fd=0 classic (<= 8 bytes) or fd=1 CAN FD (<= 64 bytes, brs default on). Socketcan channels write to the wire; virtual channels land in the ring tagged with ch."
    (schema-of (hasheq 'id (int-schema "11-bit id, or 29-bit with ext=1")
                       'ext (int-schema "1 for a 29-bit extended id")
                       'data (str-schema "Data hex")
                       'ch (int-schema "Channel index (default 0)")
                       'fd (int-schema "1 = CAN FD frame (default 0)")
                       'brs (int-schema "1 = bit-rate switch (FD only, default 1)")
                       'esi (int-schema "1 = error-state indicator"))
               '("id" "data")))
   (tool-def
    "canal_send_seq"
    "Send a frame sequence (scripted stimulus): entries of {id, ext, data, delayMs, fd, brs}; validated all-or-nothing, one entry at a time with its delay. A new sequence replaces the running one."
    (schema-of (hasheq 'entries
                       (hasheq 'type "array"
                               'description "Frame entries"
                               'items (hasheq 'type "object"
                                              'properties
                                              (hasheq 'id (int-schema "Frame id")
                                                      'ext (int-schema "1 = 29-bit")
                                                      'data (str-schema "Hex data")
                                                      'delayMs (int-schema "Wait before this frame")
                                                      'fd (int-schema "1 = CAN FD frame")
                                                      'brs (int-schema "1 = bit-rate switch"))
                                              'required '("id" "data"))))
               '("entries")))
   (tool-def
    "canal_seq_stop" "Stop the running frame sequence." (schema-of (hasheq) '()))
   (tool-def
    "canal_trace_poll"
    "Poll the trace by cursor: frames newer than the cursor, oldest first, with engine stats. Feed nextCursor back in; skipped > 0 means the engine ring outran you."
    (schema-of (hasheq 'cursor (int-schema "Last seen cursor (0 from the start)")
                       'limit (int-schema "Max frames (default 200)"))
               '()))
   (tool-def
    "canal_trace_stats"
    "Per-message statistics over the newest ring window: frames/s, bits/s and an estimated bus load at the declared bitrate (an estimate — no bit-stuffing model)."
    (schema-of (hasheq 'bitrate (int-schema "Bus bitrate in bit/s (default 500000)"))
               '()))
   (tool-def
    "canal_trace_clear" "Clear the ring (a fresh cursor starts at 0)." (schema-of (hasheq) '()))
   (tool-def
    "canal_decode"
    "Decode one frame's hex payload against the loaded DBC; unknown ids answer known=false, never an error."
    (schema-of (hasheq 'id (int-schema "Frame id")
                       'ext (int-schema "1 = 29-bit")
                       'data (str-schema "Data hex"))
               '("id" "data")))
   (tool-def
    "canal_encode"
    "Encode a signal map into a DLC-sized hex payload (the inverse of decode; enumerated signals accept raw numbers or VAL_ names)."
    (schema-of (hasheq 'id (int-schema "Message id")
                       'ext (int-schema "1 = 29-bit")
                       'signals (hasheq 'type "object"
                                        'description "Signal name -> value (number or VAL_ name)"
                                        'additionalProperties
                                        (hasheq 'type '("integer" "number" "string"))))
               '("id" "signals")))
   (tool-def
    "canal_signals_live"
    "The newest retained frame per message, decoded — live signal values without a cursor."
    (schema-of (hasheq) '()))
   (tool-def
    "canal_restbus_state"
    "The restbus schedule: every message with period, muted state, waveform and (with a DBC) its signal names." (schema-of (hasheq) '()))
   (tool-def
    "canal_restbus_toggle"
    "Mute or resume one scheduled message (a preserved-clock restart; the trace keeps its context)."
    (schema-of (hasheq 'id (int-schema "Message id")
                       'ext (int-schema "1 = 29-bit"))
               '("id")))
   (tool-def
    "canal_restbus_shape"
    "Set a message's waveform: counter (honest default), const, sine, ramp or square with offset/amplitude/ticks. Answers at the next emission — no restart."
    (schema-of (hasheq 'id (int-schema "Message id")
                       'ext (int-schema "1 = 29-bit")
                       'kind (str-schema "counter | const | sine | ramp | square")
                       'offset (int-schema "Waveform offset (default 0)")
                       'amplitude (int-schema "Waveform amplitude (default 100)")
                       'ticks (int-schema "Waveform period in emissions (default 20)"))
               '("id" "kind")))
   (tool-def
    "canal_record_start"
    "Record bus traffic to a canal.log/2 file (explicit path — the agent face; the file's footer is an integrity claim the reader cross-checks)."
    (schema-of (hasheq 'path (str-schema "Log file path to write"))
               '("path")))
   (tool-def
    "canal_record_stop"
    "Stop the recorder; the footer lands with the frame/gap/skipped counts." (schema-of (hasheq) '()))
   (tool-def
    "canal_log_state" "Is a recorder active, and where?" (schema-of (hasheq) '()))
   (tool-def
    "canal_replay"
    "Replay a canal.log file onto the live bus (original inter-frame timing, re-based to the first frame)."
    (schema-of (hasheq 'path (str-schema "canal.log path"))
               '("path")))
   (tool-def
    "canal_dbc_open"
    "Load a DBC database from an explicit path (decode/encode/restbus all follow it)."
    (schema-of (hasheq 'path (str-schema "DBC file path"))
               '("path")))
   (tool-def
    "canal_diag_open"
    "Open a diagnostic session: a tester endpoint over the engine's bus (default ids 0x7E0/0x7E8, channel 0, classic) with the built-in simulated ECU on the virtual face. One session at a time; opening again replaces."
    (schema-of (hasheq 'txId (int-schema "Tester transmit id (default 0x7E0)")
                       'rxId (int-schema "Tester receive id (default 0x7E8)")
                       'ch (int-schema "Channel index (default 0)")
                       'dlen (int-schema "Data length 8 or a CAN FD length (default 8)")
                       'sim (int-schema "1 = start the simulated ECU (default 1)"))
               '()))
   (tool-def
    "canal_diag_send"
    "Send one UDS request (hex). A negative response is data: the answer carries the NRC code and its ISO name, never an error."
    (schema-of (hasheq 'request (str-schema "Request hex, e.g. '22F190'"))
               '("request")))
   (tool-def
    "canal_diag_state" "The diagnostic session state (open, simulated ECU, bus running)." (schema-of (hasheq) '()))
   (tool-def
    "canal_diag_close" "Close the diagnostic session (and the simulated ECU)." (schema-of (hasheq) '()))
   (tool-def
    "canal_diag_dtc"
    "Read the DTC fault memory by status mask (0x19 02 FF); clear=1 clears first (0x14 FF FF FF) and re-reads. Rows carry decoded ISO status bits; the simulated ECU's canned codes carry their meanings."
    (schema-of (hasheq 'clear (int-schema "1 = clear the memory before reading (default 0)"))
               '()))
   (tool-def
    "canal_diag_obd"
    "One OBD (ISO 15031) request over the diagnostic seat — physical addressing, request padded to the classic frame. service/pid as ints: (1,1) MIL+count, (1,12) RPM, (1,13) speed, (3,0) stored codes (P-form), (4,0) clear, (9,2) VIN. Answers decoded rows."
    (schema-of (hasheq 'service (int-schema "OBD mode, e.g. 1 or 3")
                       'pid (int-schema "PID for mode 1/9 (default 0)"))
               '("service")))
   (tool-def
    "canal_odx_open_path"
    "Load an ODX (ISO 22901) diagnostic description from an explicit path; the console and agents read its service directory."
    (schema-of (hasheq 'path (str-schema "ODX file path"))
               '("path")))
   (tool-def
    "canal_odx_load_sample" "Load the built-in sample ODX description (door ECU: ReadVIN, WriteDID)." (schema-of (hasheq) '()))
   (tool-def
    "canal_odx_state" "The loaded ODX state: version, layer/service counts, layer names." (schema-of (hasheq) '()))
   (tool-def
    "canal_odx_services"
    "A layer's service directory with each service's static request hex and dynamic byte positions (empty layer = first)."
    (schema-of (hasheq 'layer (str-schema "Layer short name (default first)"))
               '()))
   (tool-def
    "canal_doip_open"
    "Open the DoIP (ISO 13400-2, automotive Ethernet) seat: host:port with routing activation; sim=1 (default) brings the built-in simulated entity on loopback. Independent of the CAN bus."
    (schema-of (hasheq 'host (str-schema "Target host (default 127.0.0.1)")
                       'port (int-schema "Target port (default 13400)")
                       'sim (int-schema "1 = built-in simulated entity (default 1)"))
               '()))
   (tool-def
    "canal_doip_send"
    "Send one UDS request (hex) over the DoIP channel. A negative response is data (NRC code + ISO name); transport failures answer the stable key."
    (schema-of (hasheq 'request (str-schema "Request hex, e.g. '22F190'"))
               '("request")))
   (tool-def
    "canal_doip_state" "The DoIP seat state (open, simulated entity, transport label)." (schema-of (hasheq) '()))
   (tool-def
    "canal_doip_close" "Close the DoIP seat (channel + simulated entity)." (schema-of (hasheq) '()))
   (tool-def
    "canal_doip_discover"
    "UDP vehicle discovery (DoIP vehicle identification request, loopback then broadcast)."
    (schema-of (hasheq 'windowMs (int-schema "Discovery window ms (default 600)"))
               '()))
   (tool-def
    "canal_lin_open"
    "Open the LIN seat: an explicit .ldf path loads that network; an empty path runs the built-in sample. The virtual master polls the schedule table; responses come from signal init values with spec parity and checksums."
    (schema-of (hasheq 'path (str-schema "LDF file path (empty = built-in sample)"))
               '()))
   (tool-def
    "canal_lin_state" "The LIN session state (open, LDF summary, ring health)." (schema-of (hasheq) '()))
   (tool-def
    "canal_lin_stop" "Stop the LIN master; the ring freezes." (schema-of (hasheq) '()))
   (tool-def
    "canal_lin_trace"
    "LIN frames after a cursor (seq > after), oldest first — the same cursor contract as canal_trace."
    (schema-of (hasheq 'after (int-schema "Resume after this seq (default -1)")
                       'limit (int-schema "Max frames 1..500 (default 200)"))
               '()))
   (tool-def
    "canal_dbc_load_sample"
    "Load the built-in synthetic demo database." (schema-of (hasheq) '()))
   (tool-def
    "canal_dbc_state"
    "The loaded database: name, message/signal/cycle counts." (schema-of (hasheq) '()))))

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