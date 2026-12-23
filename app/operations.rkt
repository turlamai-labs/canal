#lang racket/base

;; The agent operation table (#4): every use case an agent can reach,
;; which surface exposes it (CLI, MCP or both), what goes in, what
;; comes out and what permission it needs. One table, two consumers:
;;   - app/cli.rkt   (dump / record / replay — offline, one-shot)
;;   - app/mcp.rkt   (the live workbench over stdio; keeps the bus
;;                    session across calls, which is why it is MCP)
;; The contract test (app/agent-contract-test.rkt) fails when a tool or
;; command is missing here, and when docs/AGENT-OPERATIONS.md no longer
;; matches `racket app/operations.rkt --markdown`.

(require json
         racket/list
         racket/match
         racket/string
         "cli.rkt"
         "mcp-tools.rkt")

(provide agent-operations
         operation-table-markdown
         cli-operations
         mcp-operations)

;; ---- use-case groups ----------------------------------------------------------

;; Group name -> short description. Order is the documentation order.
(define groups
  '((connect . "连接与接口：连上总线、列出接口、停止")
    (send . "发送：单帧、CAN FD、多通道、序列")
    (observe . "观察：轮询 ring、统计、实时信号、清空")
    (codec . "编解码：按 DBC 解析与构造一帧")
    (restbus . "Restbus：仿真节点状态与开关")
    (record . "记录与回放：启动/停止记录、日志状态、回放")
    (dbc . "数据库：打开 DBC、样例、当前状态")
    (diag . "诊断：UDS 会话、请求、DTC、OBD")
    (odx . "ODX：加载描述、服务目录、状态")
    (doip . "DoIP：座位、请求、发现")
    (lin . "LIN：主节点、报文、状态")
    (offline . "离线：不连总线，固定输入出固定输出")))

;; Permission: what an agent is allowed to touch through this operation.
;;   read        — reads workbench state or a file, changes nothing
;;   bus-write   — puts frames on the bus / drives the simulated ECU
;;   file-read   — reads a file the user named
;;   file-write  — writes a file the user named
(define permissions
  (hash "canal_connect" 'bus-write
        "canal_connect_channels" 'bus-write
        "canal_stop" 'bus-write
        "canal_interfaces" 'read
        "canal_send" 'bus-write
        "canal_send_fd" 'bus-write
        "canal_send_ch" 'bus-write
        "canal_send_seq" 'bus-write
        "canal_seq_stop" 'bus-write
        "canal_trace_poll" 'read
        "canal_trace_stats" 'read
        "canal_trace_clear" 'bus-write
        "canal_decode" 'read
        "canal_encode" 'read
        "canal_signals_live" 'read
        "canal_restbus_state" 'read
        "canal_restbus_toggle" 'bus-write
        "canal_restbus_shape" 'bus-write
        "canal_record_start" 'file-write
        "canal_record_stop" 'file-write
        "canal_log_state" 'read
        "canal_replay" 'file-read
        "canal_dbc_open" 'file-read
        "canal_diag_open" 'bus-write
        "canal_diag_send" 'bus-write
        "canal_diag_state" 'read
        "canal_diag_close" 'bus-write
        "canal_diag_dtc" 'bus-write
        "canal_diag_obd" 'bus-write
        "canal_odx_open_path" 'file-read
        "canal_odx_load_sample" 'read
        "canal_odx_state" 'read
        "canal_odx_services" 'read
        "canal_doip_open" 'bus-write
        "canal_doip_send" 'bus-write
        "canal_doip_state" 'read
        "canal_doip_close" 'bus-write
        "canal_doip_discover" 'bus-write
        "canal_lin_open" 'bus-write
        "canal_lin_state" 'read
        "canal_lin_stop" 'bus-write
        "canal_lin_trace" 'read
        "canal_dbc_load_sample" 'read
        "canal_dbc_state" 'read))

;; Tool -> group. Derived from the tool name so adding a tool without
;; a group is a visible failure, not a silent "misc".
(define (group-of name)
  (match name
    [(regexp #rx"^canal_(connect|stop|interfaces)") 'connect]
    [(regexp #rx"^canal_(send|seq_)") 'send]
    [(regexp #rx"^canal_(trace_|signals_live)") 'observe]
    [(regexp #rx"^canal_(decode|encode)") 'codec]
    [(regexp #rx"^canal_restbus_") 'restbus]
    [(regexp #rx"^canal_(record_|log_state|replay)") 'record]
    [(regexp #rx"^canal_diag_") 'diag]
    [(regexp #rx"^canal_odx_") 'odx]
    [(regexp #rx"^canal_doip_") 'doip]
    [(regexp #rx"^canal_lin_") 'lin]
    [(regexp #rx"^canal_dbc_") 'dbc]
    [else (error 'operations "no group for tool ~a" name)]))

;; ---- the table ----------------------------------------------------------------

(define (permission->string p)
  (case p
    [(read) "只读"]
    [(bus-write) "写总线"]
    [(file-read) "读文件"]
    [(file-write) "写文件"]))

;; One MCP tool as a row: group, name, inputs (schema properties), what
;; comes back (a JSON object as MCP text), permission.
(define (mcp-row tool)
  (define name (hash-ref tool 'name))
  (define props (hash-keys (hash-ref (hash-ref tool 'inputSchema) 'properties (hasheq))))
  (hasheq 'group (group-of name)
          'surface "MCP"
          'name name
          'inputs (sort (map symbol->string props) string<?)
          'output "JSON 对象（MCP 文本）"
          'permission (hash-ref permissions name
                                   (lambda () (error 'operations "no permission for ~a" name)))
          'description (hash-ref tool 'description "")))

;; CLI commands: fixed inputs, deterministic JSON / log output.
(define cli-operations
  (list
   (hasheq 'group 'offline 'surface "CLI" 'name "dump"
           'inputs '("--dbc" "--duration-ms" "--limit")
           'output "canal.dump/1 JSON" 'permission 'file-read
           'description "在虚拟时间线上跑一遍 tick 面，输出确定性的帧转储；不碰硬件。")
   (hasheq 'group 'record 'surface "CLI" 'name "record"
           'inputs '("--dbc" "--out" "--duration-ms" "--limit")
           'output "canal.log/1 日志文件 + 摘要 JSON" 'permission 'file-write
           'description "同样的 tick 面，写成工作台可回放的行日志。")
   (hasheq 'group 'record 'surface "CLI" 'name "replay"
           'inputs '("--log" "--dbc" "--limit")
           'output "canal.dump/1 JSON" 'permission 'file-read
           'description "读回一份行日志，走与实时相同的解码路径。")))

(define mcp-operations (map mcp-row TOOL-DEFS))

;; Every row, grouped and sorted: CLI first within a group (offline,
;; one-shot), then MCP tools by name.
(define (agent-operations)
  (define rows (append cli-operations mcp-operations))
  (define (order r)
    (cons (index-of (map car groups) (hash-ref r 'group))
          (if (string=? (hash-ref r 'surface) "CLI") 0 1)))
  (sort rows
        (lambda (a b)
          (define oa (order a))
          (define ob (order b))
          (if (= (car oa) (car ob))
              (if (= (cdr oa) (cdr ob))
                  (string<? (hash-ref a 'name) (hash-ref b 'name))
                  (< (cdr oa) (cdr ob)))
              (< (car oa) (car ob))))))

;; ---- markdown rendering -------------------------------------------------------

(define (operation-table-markdown)
  (define lines '())
  (define (out s) (set! lines (cons s lines)))
  (out "# Canal agent 操作表")
  (out "")
  (out "每个 agent 能触达的用例一行：走哪个入口、输入什么、输出什么、需要什么权限。")
  (out "CLI（`racket app/cli.rkt`）是一次性的离线入口；MCP（`racket app/mcp.rkt`）是常驻会话，")
  (out "因为 observe / simulate 需要跨调用保持总线会话。两面共用同一张表：本文件由")
  (out "`racket app/operations.rkt --markdown` 生成，`app/agent-contract-test.rkt` 校验与代码一致。")
  (out "")
  (out "| 用例组 | 操作 | 入口 | 输入 | 输出 | 权限 |")
  (out "|---|---|---|---|---|---|")
  (define last-group #f)
  (for ([r (in-list (agent-operations))])
    (define g (hash-ref r 'group))
    (unless (eq? g last-group)
      (set! last-group g)
      (out (format "| **~a** — ~a | | | | | |" g (cdr (assoc g groups)))))
    (out (format "| | `~a` | ~a | ~a | ~a | ~a |"
                 (hash-ref r 'name)
                 (hash-ref r 'surface)
                 (string-join (hash-ref r 'inputs) " ")
                 (hash-ref r 'output)
                 (permission->string (hash-ref r 'permission)))))
  (out "")
  (out "## 行为门禁")
  (out "")
  (out "- 成功：退出码 0（CLI）/ `isError` 缺省（MCP），输出为确定性 JSON，同一输入同一字节。")
  (out "- 失败：CLI 退出码 2（用法）或 3（DBC / 日志 / IO），stdout 为空或带稳定 `error` 键的 JSON；")
  (out "  MCP 以 `isError: true` 加可读消息回答，不崩溃。")
  (out "- 失败证据有界：错误输出不超过 4 KiB，不带堆栈、不带环境。")
  (string-join (reverse lines) "\n"))

(module+ main
  (define args (vector->list (current-command-line-arguments)))
  (cond
    [(member "--markdown" args) (displayln (operation-table-markdown))]
    [else (write-json (agent-operations))]))
