#lang racket/base

;; Canal MCP tool table: names, descriptions and input schemas.
;; Pure data, no engine dependency, so the agent operation table
;; (app/operations.rkt) and the docs can load it on any platform.
;; app/mcp.rkt requires it for tools/list and dispatch.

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
(provide TOOL-DEFS)
