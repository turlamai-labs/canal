# Changelog

All notable changes to Canal are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions are
semver. The signed update feed (update-manifest.json) is produced from
this file's release section.

## [Unreleased]

### Changed

- macOS is Apple Silicon only: the release workflow builds and verifies the arm64 package alone and the READMEs describe the macOS assets as `DMG/zip` (Apple Silicon). No Intel macOS package is produced.

### Added

- Agent operation table (#4): pp/operations.rkt lists every use case an agent can reach with its surface (CLI / MCP), inputs, output and permission; docs/AGENT-OPERATIONS.md is generated from it. pp/agent-contract-test.rkt pins the family gates — MCP 	ools/list equals the table, CLI subcommands equal the table, the document has no drift, exit codes 0/2/3, bounded failure evidence. The MCP tool table moved to the pure module pp/mcp-tools.rkt so both the server and the operation table read one copy. AGENTS.md registers the agent entries.

## [0.1.0]

Unreleased project skeleton — established at 立项 (project initiation).

### Added

- **DoIP 座位（P3 车用以太网传输）+ 家族包 `doip` 立项（github.com/
  turlamai-labs/doip，acf0d73，AGPL-3.0）**: 纯 Racket ISO 13400-2 传输层，
  自 FlashPilot 实测实现抽取并解 wire 缠绕——刷写引擎与 UDS 处理器
  留产品侧，模拟实体改**注入式处理器**（请求→(响应 . 延迟ms)，#f 沉
  默）。四模块：frame（字节忠实帧编解码 + 名字面）、wire（TCP 客户
  端：路由激活握手、alive-check 自动应答、负确认上浮 + UDP 车辆发现；
  **每次接收带明确期限**——无预算阻塞读是家族在 ISO-TP 交过学费的
  洞）、sim（close-on-reset? + refuse-seconds 模拟重启进 boot loader
  的 ECU）、channel（连接级错误在全新客户端里重试**整条往返**——发送
  进死链缓冲只在接收侧报错；UDS 失败直穿产品策略）。Canal 集成：
  追加命令 api/doip/{open,send,state,close,discover}（内置回环模拟
  实体答**与 CAN 侧同款罐头**——一个故事两种传输）；诊断视图 DoIP
  行（host/port/Open/Close/经 DoIP 发送/发现）；MCP canal_doip_*
  （44 工具）。DoIP 座位独立于 CAN 总线与诊断会话（以太网不是
  CAN）。FlashPilot 迁移 require doip 排它自家仓切片。

- **ODX 符号层（P3 诊断目录）+ 家族包 `odx` 立项（github.com/turlamai-labs/
  odx，082d8b2，AGPL-3.0）**: 纯 Racket ISO 22901 2.x 读取器——
  DIAG-LAYER-CONTAINER 的 BASE/ECU 变体、DIAG-SERVICE 目录（短名/
  请求响应引用/语义）、REQUEST/RESPONSE 参数布局（语义/字节位/位长；
  CODED-CONST 定值、VALUE/RESERVED 动态）；**编码面** odx-service-
  request 按字节跨度大端铺静态请求（动态参数 00 占位并报告字节位
  置）；未读元素计数带首样本。Canal 集成：追加命令 api/odx/{open-
  path,load-sample,state,services}（内置门控 ECU 样例：ReadVIN/
  WriteDID）；诊断视图 ODX 行（路径加载/样例/服务下拉/送入控制台，
  服务静态请求直填 console 输入）；MCP canal_odx_{open_path,
  load_sample,state,services}（39 工具）。ODX 是纯数据：不建会话、
  不随总线回收（与 DBC 对 trace 的关系同构）。CDD（Vector 私有二
  进制）如实排期后置——无公开规范不硬猜。

- **OBD 面（ISO 15031 over 同一诊断座位）**: `api/diag/obd`（追加命令，
  service/pid 为参）——物理寻址、请求填充至经典帧；模式 01（MIL/确
  认数、转速、车速、PID 支持位图）、03（存储码 **P 码形**：b1[7:6]
  类 + 半字节直读数字，0x0108 读作 P0108）、04（清除与 UDS 清除同库
  相干）、09 02（VIN 多帧）。模拟 ECU 同对讲 OBD（前缀匹配容忍填
  充）；OBD 可见性按状态位掩码 0x0D（潜伏清后条目不上报）。UI：
  诊断视图 DTC 表下五枚快捷读按钮（MIL/转速/车速/存储码/VIN，解码
  行落 DTC 表）；MCP 增 canal_diag_obd（35 工具）；verify 增
  diagnostics-obd 判定（16 判定双连全过）。make-diag-session 不再
  硬编码 0x7E0/0x7E8（路由的 tx/rx 参数真正生效）。

### Fixed

- **重开竞态三连根因收口**：① canal-diag-bus 泵游标初始化为 0——
  新视图把环上全部保留帧重放进新 ISO-TP 端点（陈旧应答顶掉下一交
  换、陈旧请求重触发应答、多帧重组装错位→早前 verify 挂起）；入队
  语义修正为「视图加入即现在」（游标 = 当前 nextSeq-1）。② 族包
  diag 8333146：emit-flow-control! 内联化——分离 FC 线程跨拆卸晚
  到乱序（环上出现先于请求的应答）；CI pin 前移。③ verify 门架
  等页面 first-run 连接落定再驱动 diag-open（页面重连按 fresh-session
  契约回收会话是引擎合法语义，竞的是门架时序）。压测：清+重开+
  四模式 OBD 往返 0/32 失败。

- **DTC Fault Memory 面板（P3 诊断深化第一块）**: `api/diag/dtc`（追加
  命令）——读按状态掩码（19 02 FF）、clear=1 先清（14 FF FF FF）再
  重读；行带 ISO 14229 状态位解码（TF/TFCOC/PDTC/CONF/TNCSLC/
  TFSLC/TNCTOC/WIR 缩写）。内置模拟 ECU 的故障存储从单条布尔升级
  为**三条有序库**（0x010870 活动故障 0x2F / 0x020911 存储 0x28 /
  0x03041A 潜伏 0x50），掩码过滤按位与实现，0x19 0x0A 应答全部支
  持码，0x14 清除后全部转 0x50 清后态，未知子功能答 NRC 0x12；罐
  头码带引擎侧含义注记（真实 ECU 只答码与状态，名字答 #f）。
  UI：诊断视图转写表下新增 Read DTCs / Clear memory + 故障表（码/
  状态位解码/含义）；MCP 增 canal_diag_dtc（34 工具）；verify 诊断
  腿扩 diagnostics-dtc 判定（16 判定）。**诊断收发超时修复（verify 三连挂起的根因）**：
  diag 包的 isotp-endpoint-receive! 无自身超时（取消令牌制），
  uds-send 的 P2/P2* 计时只对 pendingNRC 生效——丢一条回复，
  diag-session-send 就永久自旋（在 webview 负载时序下可复现）。
  修复：diagface 给每次请求配 P2+P2* 预算（6 s）的 cancel 令牌，
  到期抛族包中性 exn:diag，main.rkt 路由面包裹为稳定键
  err-diag-timeout（边界纪律）；同时 sim ECU 服务循环加事务级
  容错——单次交换失败（迟到的流控制）跳过续服，不再静默死线程
  把座位变成哑巴。修复后 verify 三连全过零假判定。修复：19 02 FF 是三字节请
  求（初版子句按四字节写答了 NRC 0x12）。顺手清掉 en.rkt 一处
  lbl-diag-payload 重复键（LIN 批次插入时残留，Racket hash 后者
  覆盖故无行为差异）。

- **LIN 工作台座位（P3 车身电子主线）**: `shared/engine/lin.rkt`（受
  保护标识/校验/响应编解码——PID 奇偶公式按规范公开向量钉死
  P0=ID0^ID1^ID2^ID4、P1=¬(ID1^ID3^ID4^ID5)，增强含 PID、经典仅数
  据，进位和取补）+ `shared/engine/ldf.rkt`（LDF 子集导入：协议
  版本/速率/Nodes/Signals/Frames/Schedule_tables，多行与单行两种
  块形、`;` 语句切分、未读节计数带首样本永不静默）+
  `shared/engine/linface.rkt`（**虚拟 master 排程 runner**：跑 LDF
  首个排程表，响应自信号 init 值按 LIN LSB-first 位序打包，协议
  1.x 自动经典校验、2.x 增强；**独立 ring**——LIN 不是 CAN，座位
  不随 CAN 总线生命周期回收）+ `api/lin/{open,state,stop,trace}`
  （追加命令，空路径跑内置样例网络）+ 第六视图 LIN（路径输入/
  Run/Stop/排程流表：Time/Id/PID/Data/Chk/Kind，游标轮询与 trace
  同纪律）+ MCP canal_lin_{open,state,stop,trace}（33 工具）+
  verify 第七腿（?view=lin + 路由驱动排程流验证含 PID 0x50 规范
  奇偶抽查）。**顺手修复一个存量缺陷**：boot 视图白名单漏
  diagnostics 与 lin，导致 verify 的 ?view= 截图实际落在 Trace 视
  图——已在白名单收编两视图并重验截图。glaze pin 前移至 3d350ca
  （update-artifact 规范签名定稿加 component 尾字段，测试与发布
  脚本同步补 'app）。521 测试绿；schema 收编四追加命令、无 breaking。

- **UDS 诊断控制台（P3 第一块产品面）**: `shared/engine/diagface.rkt`
  + `api/diag/{open,send,state,close}`（追加命令）+ 第五视图
  Diagnostics。**一个座位一个诊断会话**：tester endpoint 经 diagbus
  挂在引擎自己的环上（tx/rx 默认经典诊断对 0x7E0/0x7E8、通道、经典
  或 FD 数据长度）；虚拟面默认带**内置模拟 ECU**（罐头但诚实——
  VIN 式 DID、一条 DTC、可清除、seed/key 用公开测试算法=每字节+1、
  未知 SID 答 NRC 0x11、长度错答 0x13），控制台开箱即用；真实 ECU
  经 socketcan 通道同一面。**负响应是数据不是错误**：响应带 NRC 码
  与 ISO 名（requestOutOfRange 这类），控制台照实转写。fresh-session
  语义：connect/stop/replay 连同诊断会话与模拟 ECU 一并回收。UI：
  请求输入 + 转写表（请求/服务名/结果/载荷或 NRC 名）；MCP 增
  canal_diag_{open,send,state,close}（29 工具）；verify 第六腿
  （?view=diagnostics + 路由驱动 DID 往返）。修复过程中锚定的教训：
  模拟 ECU 的 P2* 定时值 #x01F4 必须拆两字节（字节表里塞 500 直接
  炸 u8 转换）。441 测试绿；schema 收编四追加命令、无 breaking。

- **家族诊断绑定（P3 第一块产品面地基）**: `shared/engine/diagbus.rkt`
  ——拉环↔推监听桥。家族 `diag` 包（新仓 github.com/turlamai-labs/diag）的
  ISO-TP/UDS 层说 gen:can-bus（推监听），Canal 引擎是拉环（游标轮
  询）；本适配器为每个视图起一个泵线程，从私有游标轮询环并把每个保
  留帧交给监听器——家族协议栈跑在 trace/记录器/统计所见的**同一个
  环**上（一个引擎、一份真源，诊断也不例外）。自发送落环回流（同
  模拟段语义：发送者听见自己；ISO-TP 端点按 rx id 过滤，请求 id 永远
  不是响应 id，回声天然无害）。每视图独立监听槽与游标（两个端点=
  两个视图共读一环）；can-bus-dispose! 停泵（独立 custodian）。测试：
  环上 ISO-TP 单帧+多帧双向、ch 通道分离（全帧带 ch 标签）、虚拟总
  线上完整 UDS 事务（会话控制+DID 读、响应路径强制多帧）、FD dlen 64
  走统一帧模型（FC 帧按经典 8 字节发射=endpoint 血统行为，锚进测
  试）、dispose 停泵。CI 增钉 diag 家族依赖（同 glaze/dbc 模式）。
  416 测试绿。

- **多通道总线（P2.5 收官）**: 通道成为帧的一等属性——`frame` 增
  `ch` 字段（连接表中的位置；单通道面恒 0；ASC 导入按文件原值保
  真），贯穿环、游标、trace、统计、日志与重放。**`api/bus/connect-
  channels`**（追加命令）：逗号分隔通道表（`virtual,vcan0,vcan1`，
  也接受 adapters 行 id）——通道号即表位；混合清单是重点：发电机
  群跑在第一个 virtual 通道（纯 socketcan 清单=纯听诊台，无发电
  机），每个 socketcan 通道独立套接字与读线程，帧自诞生即带通道；
  **先校验后拆台**——坏清单绝不杀掉运行中的会话；套接字开败关
  闭全部半开集。**`api/bus/send-ch`**（追加命令）：带通道收发
  （fd=0 经典 / fd=1 FD≤64B、BRS 默认开），socketcan 通道走该通
  道自己的 fd、virtual 通道落环带 ch 标签；越界通道答稳定键
  err-bad-channel。`api/bus/send-seq` 条目增可选 `ch`（缺省 0）。
  SocketCAN 增 `#:ch`/fds 哈希盒/`socketcan-close-all!`。**canal.log/3**：
  帧行加 ch 键（/1、/2 向后兼容读，缺省通道 0），重放按日志自
  报通道数开会话并逐帧保真 ch（重放面同时补上此前的 FD kind/brs
  保真缺口）。ASC 帧行的通道号接线入帧。UI：trace 与统计表加
  Ch 列、过滤匹配通道号、详情面板通道行、刺激表单通道输入（经
  典/FD 统一走 send-ch）、Adapters 面板多通道连接表单、引导
  `?connect=1&channels=N`。MCP 增 `canal_connect_channels`/
  `canal_send_ch`（并在协议边界加 json-safe：路由响应的符号值落
  JSON 为字符串——此前错误键响应会令 stdio 面炸 JSON 编码）。
  CI ubuntu 腿增建 vcan1，socketcan 测试腿双套接字入同环断言通
  道隔离与 close-all。409 测试绿；schema 收编两追加命令、无
  breaking；verify 四腿十一断言 demo+burst 双夹具 ALL PASS。

- **测量基本功 + MCP 服务器 + ASC 导入（P2.5/P4 一次性批次）**: 让
  agent 与人共用同一引擎的批次。**统计窗口**：`vbus-counts`（bus 环上
  最新 1024 帧的 per-id 计数与位估计——47/67 起步加 8×DLC、不含填充
  模型），`api/trace/stats`（追加命令）：窗口帧率、按声明位速率的
  负载百分比、per-id 速率行（DBC 名优先）；trace 头部过滤输入为纯视
  图面子（id/名/数据子串，`filtered` 计数只报不丢——环、记录器、统计
  皆不见过滤）。Statistics 面板 1 Hz 池化渲染。**`api/dbc/open-path`**
  （追加命令）：agent 显式路径打开 DBC（err-dbc-path / err-dbc-parse
  稳定键）。**MCP stdio 服务器**（`app/mcp.rkt`）：23 个 canal_* 工具
  包装 GUI 所驱动的同一批 route 过程——一个引擎、一份真源，行式
  JSON-RPC 2.0（protocol 2024-11-05），13 项进程内契约测试含
  connect→send→poll→stats→stop 真驱动。**ASC 只读导入**
  （`shared/engine/asc.rkt`）：经典帧行（含扩展帧尾 x、远程 r、hex
  id）解析入帧模型；FD 行与未知行**计数并报首样**（绝不静默丢弃）；
  replay 对 `.asc` 嗅探切换、响应带 source 与 skipped 诚实值；
  canal.log 始终是真源格式，Canal 永不写出 ASC。370 测试绿；schema
  收编 api/trace/stats 与 api/dbc/open-path、无 breaking。

- **波形整形与序列刺激（P2 仿真收尾）**: restbus 的值面与脚本化激励。
  `api/restbus/shape`（追加命令）：逐报文波形——counter（诚实默认，移除描
  述符）、const、sine、ramp、square，参数 offset/amplitude/ticks；经
  `vbus-start!` 的 `#:payload-hook` **每次发射时活查询**——不重启、不跳
  时钟，下一拍即生效；整形值落 counter 同字节道（前 4 字节 LE），DBC 信
  号即见波形；连接面重置整形集（fresh-session 语义）。`api/bus/send-seq`
  + `api/seq/stop`（追加命令）：帧序列 {id, ext, data, delayMs, fd?,
  brs?} 由一个注册线程行走（先验证后发送——坏条目全或无、绝不半发；
  新序列替换旧序列；bus/stop 照常回收）。Simulate 视图 restbus 表加
  Waveform 下拉。306 测试绿；schema 收编三个追加命令、无 breaking。

- **CAN FD 全链（P1.5，产品纪律下的第一片）**: classic 与 FD 同一帧模型
  —— `kind`('classic/'fd) + BRS/ESI 标志贯穿环、游标、最新帧面、日志
  与 trace。SocketCAN 套接字统一开 `CAN_RAW_FD_FRAMES`：canfd_frame
  (72B) 一种读路径承载两种帧（经典帧即 flags 0、len ≤ 8 的 canfd 帧；
  kind 判据 = len>8 或 flags≠0，DBC VFrameFormat 元数据在符号切片精化）。
  `canal.log/2`：帧行加 fd/brs/esi 键（逐行统一、字节确定），读取向后
  兼容 /1（无键即经典）；完整性 footer 语义不变。`api/bus/send-fd`
  （追加命令，GLZ1 冻结 bus/send）：≤64 字节、BRS 默认开、ESI 可选，
  虚拟落环（trace/信号/记录器全可见）、SocketCAN 经同一 fd 写上线。
  trace 的 DLC 列带 FD 徽标、详情面板有类型行、刺激表单原始帧行加
  FD 开关（≤64 字节）。CI 套接字腿在真 vcan 上注入 64 字节 BRS 帧并
  断言 kind/brs/dlc/data 全链保真。FD DBC 符号层（家族 `dbc` 包无 FD
  解析面）随后单独立项。

- **Restbus + the Simulate view (P2 simulate face)**: the generator
  schedule as a per-message control surface. `api/restbus/state`
  lists every scheduled message with its period, state and — with a
  database — its signal names; `api/restbus/toggle` mutes or resumes
  one message: on the virtual face the generators restart with the
  survivors under a preserved clock (`vbus-start!` `#:preserve-clock?`
  — the ring, cursor and sequence stay untouched, the trace's time
  column stays monotone, only the muted id goes quiet); on any other
  driving face (socketcan, replay, idle) a toggle is state for the
  next virtual connect, and `driving` in the response says which.
  Fresh-connect semantics reset the muted set. The Simulate view adds
  the fourth workbench screen: restbus rows (state pill + mute/resume
  per message) and a stimulus form — a signal map encoded through the
  DBC (raw values or VAL_ names, chained encode→send) or a raw frame
  straight onto the bus. Bootstrap query `?view=simulate`; verify.rkt
  asserts all four legs on both fixtures.

- **Stimulus — the P2 write path (`api/bus/send`)**: send one frame
  onto the live bus. On the virtual bus it lands in the ring — trace,
  signals and the recorder all consume it on the generators' own
  relative clock; on a SocketCAN session it is written to the wire
  through the transport's own fd (every other socket on the interface
  receives it; the sender never receives its own frame, CAN_RAW
  default — the trace shows what the bus delivers to us, and what we
  send is not that). Frame-format honesty: an id over the 11-bit (or
  29-bit extended) ceiling, a classic DLC over 8, bad hex, or a
  stopped bus each answer a stable key (`err-bad-id`, `err-bad-dlc`,
  `err-bad-hex`, `err-not-running`). The fd now belongs to the engine
  (`#:fd-box` + idempotent `socketcan-close-open!`): custodian
  termination never runs the reader's close tail, so every stop and
  connect face closes it explicitly — no leaked descriptors, and the
  CI socket legs pin the own-frame-is-not-echoed semantics with a
  second reader on the same vcan.
- **VAL_ choice reverse-lookup (encode's exact inverse of decode)**:
  enumerated signals accept the raw number or the choice NAME the
  decode face answers — `"on"` encodes the same bit `1` does, so a
  decoded view can be edited and sent back. A name outside the VAL_
  table, or a string on a non-enumerated signal, raises through the
  stable `err-encode` key — never a silent zero.

- **Signals & Adapters screens (the three-view workbench)**: one window,
  three views over one shared session — the trace pipeline never stops
  while another view is visible. Signals samples a new appended route
  `api/signals/live` (the engine keeps the newest retained frame per
  message, `vbus-latest` — no cursor to keep) at 10 Hz into a fixed
  240-point ring with the prototype's strip-chart draw; the live-values
  table keeps one pooled row per message, values rewritten in place.
  Adapters renders the engine's own interface inventory with per-row
  connect/stop over the same routes the strip uses, plus database and
  recorder state; the vendor USB row stays an honest `planned` pill
  until hardware-in-loop measurement. Bootstrap query extended:
  `?view=trace|signals|adapters`; `verify.rkt` now asserts all three
  legs (six verdicts) on the demo and burst fixtures. The three-leg
  acceptance run caught a real bridge-only bug: `kill-thread` across
  glaze request custodians is refused, so a re-connect over the real
  bridge raised and leaked the previous generators pushing forever (the
  Stop path carried the same landmine). Threads now live under per-start
  custodians and `vbus-stop!` shuts them down from any context, with a
  cross-custodian regression anchor; the run also surfaced three missing
  i18n keys showing as raw names on buttons (`btn-record`,
  `btn-replay`, `btn-stop-record`) — fixed en+zh.

- **SocketCAN leg — the Linux deep path**: raw CAN sockets through
  Racket FFI over libc (no C shim; the shim story stays reserved for
  vendor USB on macOS/Windows), classic frames hand-encoded 16 bytes
  little-endian. A non-blocking reader thread feeds the same ring,
  cursor and overflow accounting the virtual bus uses, registering
  itself so `bus/stop` owns its lifecycle. Platform-honest by design:
  the module compiles everywhere, `bus/interfaces` lists CAN rows only
  where they exist, and a socketcan connect on a machine without the
  interface answers the stable `err-iface` key — never a phantom row,
  never a half-open bus. Contract: `api/bus/connect-iface` (appended
  command — GLZ1 freezes existing signatures), SocketCAN row ids
  `socketcan:canX`; the write path (stimulus) lands with P2. CI runs
  the socket legs for real on the ubuntu matrix: `modprobe vcan` +
  `vcan0` up, frames injected through a second socket, received and
  decoded through the kernel; macOS prints one honest skip line.

- **Log & replay (`canal.log/1`)**: the record/replay persistence face.
  One JSON object per line (header / frame / gap / footer); the footer is
  an integrity claim the reader cross-checks — a log that lies (or was
  truncated by a crash) fails loudly, never silently. Recording is an
  engine-side cursor consumer over the same ring the trace polls: if the
  ring outruns the recorder the gap lands in the log as a counted marker.
  Replay re-bases to the first recorded frame with the original
  inter-frame timing (wall face) and is a pure function over the log
  (tick face, what the CLI and tests pin). Routes: `log/record-start`
  (explicit path = agent face, empty = desktop save dialog),
  `log/record-stop`, `log/state`, `replay/start`; connect/clear/replay
  end an active recorder first and say so in the response. CLI:
  `canal record --out <path>` and `canal replay --log <path>`, both
  byte-deterministic (tick face), roundtrip pinned — replay emits
  exactly the frames a direct dump of the same schedule reports.
- **DBC encode — the other half of the full chain**: `session-encode`
  (signal-value map → DLC-sized payload) through the family codec, with
  `api/trace/encode` mirroring decode's shape (unknown ids answer
  `known: false`; a signal name the message does not carry surfaces as
  the stable `err-encode` key with the codec's message as detail).
  Values are raw — VAL_ choice reverse-lookup lands with the P2
  stimulus work.

- **Workbench trace view (production UI over the engine)**: `public/`
  carries the real shell — connect/stop/pause/clear, DBC open and sample,
  single-frame decode against the loaded database, and the measured
  rendering pipeline (cursor poll → latest-wins backlog ring → budgeted
  commit tick → fixed 500-row pool; overflow counted on both sides of
  the wire, never silent). Bilingual surfaces through the i18n routes;
  token copy from the design baseline is CI-enforced verbatim. The
  bootstrap query `?connect=1` drives the first-run task without a human
  click (family product-acceptance contract).
- **Native-UI acceptance gate (`verify.rkt`)**: opens the real system
  WebView, performs the first-run task through the bootstrap query,
  asserts from inside the engine that the page drove the session, waits
  for steady state and captures the window with engine stats printed.
  The burst leg reruns with `CANAL_BOOT_DBC=examples/stress.dbc`
  (40 messages × 5 ms ≈ 8 000 msg/s). Results recorded in
  `design/DESIGN.md`: demo leg full fidelity (35 msg/s, commit 28/s real
  cadence); burst leg renders at the poll ceiling (5 120/s) with
  engine-side overflow counted (skipped 7 336, dropped 36 248). The
  acceptance run caught two real bugs the unit suite could not: a
  symbol-as-jsexpr-value in `schedule-describe` (route tests never cross
  the bridge encoding) and commit-budget trimming that ate half of every
  512-frame poll burst — both fixed with regression anchors.
- **First-verification pre-measurement (browser harness)**: producer/
  commit split holds the full 20 000 msg/s producer rate (the inline
  version stalled at ~998/s); fixed row pool stays at 500 rows; direct
  DOM-commit benchmark 20.9 µs/row layout-inclusive (~48 k rows/s
  ceiling). Host finding: the in-app browser clamps all JS timers to
  ~0.5–1 Hz regardless of visibility, so cadence is measurable only in
  the app's own WebView (where it measured 28 commit ticks/s).

- **P1 observe seed (engine)**: the virtual bus — a bounded latest-wins
  frame ring with observable overflow, cursor-based polling and a
  deterministic tick face (`schedule-events`, the pure-function contract
  behind the live wall-clock generator threads). The DBC view loads
  databases through the family `dbc` package (pinned commit), reads
  `GenMsgCycleTime` into the live schedule and decodes frames (short
  payloads zero-padded; unknown ids answer `known: false`, never an
  error). Typed routes: bus interfaces/connect/stop, trace poll/clear,
  DBC open/state/load-sample, single-frame decode; errors carry stable
  keys with the raw cause in collapsible `detail`. Synthetic demo
  database in `examples/demo.dbc`. 124 tests green (ring semantics,
  determinism, decode anchors, route contracts, update trust chain);
  the tests caught two real bugs before they could ship (an eq-hash
  with cons keys — every lookup would have missed — and an i18n accessor
  shadowed by a route local).
- **Headless CLI (agent face seed)**: `racket app/cli.rkt dump
  [--dbc <path>] [--duration-ms <ms>] [--limit <n>]` — runs the tick
  face over the loaded database's cycle times and prints deterministic
  JSON (`canal.dump/1`); exit codes 0/2/3 never lie; byte-identical
  output pinned across process boundaries, including the overflow
  counter and decoded names/signals.
- Project skeleton and initiation decision record (`docs/PRODUCT.md`):
  positioning, family boundaries, declared platforms, tech line
  (Racket engine + C adapter bindings + Glaze desktop), phased roadmap
  (P1 observe, P2 simulate, P3 diagnose, P4 formats/automation surface)
  and the pending-verification list (Glaze WebView trace throughput,
  adapter FFI hardware-in-loop, vcan CI determinism).
- Racket engine skeleton (`shared/engine/`): typed Glaze API surface
  with health / app-meta / i18n / update-check routes, bilingual string
  tables (`shared/i18n/`, en + zh, key-aligned), and the Ed25519
  update-manifest verifier (`updater.rkt`) with its trust-chain tests.
- Release pipeline: `release.yml` builds the family asset set (Linux
  x64/arm64 deb/rpm/AppImage/Flatpak/tar.gz, macOS arm64/x64 DMG/zip,
  Windows x64 MSI/zip), unified SHA256SUMS, fail-closed signed update
  feed, build provenance attestations. Version consistency gate
  (`scripts/check-release-version.sh`) runs in CI on every push.
- Update-signing key scripts (`scripts/update-keys.sh`,
  `scripts/make-update-manifest.sh`) following the family no-lingering
  key discipline (vault-only private key storage).
- Flatpak manifest and desktop entry (`flatpak/`).
- Design contract placeholder (`design/DESIGN.md`): planned core
  screens and exit conditions. The interactive prototype lands with the
  next design slice, ahead of any production UI.
