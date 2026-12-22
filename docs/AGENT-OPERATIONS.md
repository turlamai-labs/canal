# Canal agent 操作表

每个 agent 能触达的用例一行：走哪个入口、输入什么、输出什么、需要什么权限。
CLI（`racket app/cli.rkt`）是一次性的离线入口；MCP（`racket app/mcp.rkt`）是常驻会话，
因为 observe / simulate 需要跨调用保持总线会话。两面共用同一张表：本文件由
`racket app/operations.rkt --markdown` 生成，`app/agent-contract-test.rkt` 校验与代码一致。

| 用例组 | 操作 | 入口 | 输入 | 输出 | 权限 |
|---|---|---|---|---|---|
| **connect** — 连接与接口：连上总线、列出接口、停止 | | | | | |
| | `canal_connect` | MCP | interface | JSON 对象（MCP 文本） | 写总线 |
| | `canal_connect_channels` | MCP | ifaces | JSON 对象（MCP 文本） | 写总线 |
| | `canal_interfaces` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| | `canal_stop` | MCP |  | JSON 对象（MCP 文本） | 写总线 |
| **send** — 发送：单帧、CAN FD、多通道、序列 | | | | | |
| | `canal_send` | MCP | data ext id | JSON 对象（MCP 文本） | 写总线 |
| | `canal_send_ch` | MCP | brs ch data esi ext fd id | JSON 对象（MCP 文本） | 写总线 |
| | `canal_send_fd` | MCP | brs data esi ext id | JSON 对象（MCP 文本） | 写总线 |
| | `canal_send_seq` | MCP | entries | JSON 对象（MCP 文本） | 写总线 |
| | `canal_seq_stop` | MCP |  | JSON 对象（MCP 文本） | 写总线 |
| **observe** — 观察：轮询 ring、统计、实时信号、清空 | | | | | |
| | `canal_signals_live` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| | `canal_trace_clear` | MCP |  | JSON 对象（MCP 文本） | 写总线 |
| | `canal_trace_poll` | MCP | cursor limit | JSON 对象（MCP 文本） | 只读 |
| | `canal_trace_stats` | MCP | bitrate | JSON 对象（MCP 文本） | 只读 |
| **codec** — 编解码：按 DBC 解析与构造一帧 | | | | | |
| | `canal_decode` | MCP | data ext id | JSON 对象（MCP 文本） | 只读 |
| | `canal_encode` | MCP | ext id signals | JSON 对象（MCP 文本） | 只读 |
| **restbus** — Restbus：仿真节点状态与开关 | | | | | |
| | `canal_restbus_shape` | MCP | amplitude ext id kind offset ticks | JSON 对象（MCP 文本） | 写总线 |
| | `canal_restbus_state` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| | `canal_restbus_toggle` | MCP | ext id | JSON 对象（MCP 文本） | 写总线 |
| **record** — 记录与回放：启动/停止记录、日志状态、回放 | | | | | |
| | `record` | CLI | --dbc --out --duration-ms --limit | canal.log/1 日志文件 + 摘要 JSON | 写文件 |
| | `replay` | CLI | --log --dbc --limit | canal.dump/1 JSON | 读文件 |
| | `canal_log_state` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| | `canal_record_start` | MCP | path | JSON 对象（MCP 文本） | 写文件 |
| | `canal_record_stop` | MCP |  | JSON 对象（MCP 文本） | 写文件 |
| | `canal_replay` | MCP | path | JSON 对象（MCP 文本） | 读文件 |
| **dbc** — 数据库：打开 DBC、样例、当前状态 | | | | | |
| | `canal_dbc_load_sample` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| | `canal_dbc_open` | MCP | path | JSON 对象（MCP 文本） | 读文件 |
| | `canal_dbc_state` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| **diag** — 诊断：UDS 会话、请求、DTC、OBD | | | | | |
| | `canal_diag_close` | MCP |  | JSON 对象（MCP 文本） | 写总线 |
| | `canal_diag_dtc` | MCP | clear | JSON 对象（MCP 文本） | 写总线 |
| | `canal_diag_obd` | MCP | pid service | JSON 对象（MCP 文本） | 写总线 |
| | `canal_diag_open` | MCP | ch dlen rxId sim txId | JSON 对象（MCP 文本） | 写总线 |
| | `canal_diag_send` | MCP | request | JSON 对象（MCP 文本） | 写总线 |
| | `canal_diag_state` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| **odx** — ODX：加载描述、服务目录、状态 | | | | | |
| | `canal_odx_load_sample` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| | `canal_odx_open_path` | MCP | path | JSON 对象（MCP 文本） | 读文件 |
| | `canal_odx_services` | MCP | layer | JSON 对象（MCP 文本） | 只读 |
| | `canal_odx_state` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| **doip** — DoIP：座位、请求、发现 | | | | | |
| | `canal_doip_close` | MCP |  | JSON 对象（MCP 文本） | 写总线 |
| | `canal_doip_discover` | MCP | windowMs | JSON 对象（MCP 文本） | 写总线 |
| | `canal_doip_open` | MCP | host port sim | JSON 对象（MCP 文本） | 写总线 |
| | `canal_doip_send` | MCP | request | JSON 对象（MCP 文本） | 写总线 |
| | `canal_doip_state` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| **lin** — LIN：主节点、报文、状态 | | | | | |
| | `canal_lin_open` | MCP | path | JSON 对象（MCP 文本） | 写总线 |
| | `canal_lin_state` | MCP |  | JSON 对象（MCP 文本） | 只读 |
| | `canal_lin_stop` | MCP |  | JSON 对象（MCP 文本） | 写总线 |
| | `canal_lin_trace` | MCP | after limit | JSON 对象（MCP 文本） | 只读 |
| **offline** — 离线：不连总线，固定输入出固定输出 | | | | | |
| | `dump` | CLI | --dbc --duration-ms --limit | canal.dump/1 JSON | 读文件 |

## 行为门禁

- 成功：退出码 0（CLI）/ `isError` 缺省（MCP），输出为确定性 JSON，同一输入同一字节。
- 失败：CLI 退出码 2（用法）或 3（DBC / 日志 / IO），stdout 为空或带稳定 `error` 键的 JSON；
  MCP 以 `isError: true` 加可读消息回答，不崩溃。
- 失败证据有界：错误输出不超过 4 KiB，不带堆栈、不带环境。
