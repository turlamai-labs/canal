# Canal 立项决策记录

> 本文件是 Canal 的立项真源：定位、平台承诺、技术线、取舍、分期与待实测项。行为契约进 `design/DESIGN.md`，API 契约进 `glaze-schema.json`，验证证据进产品 issue。商业化资格以产品总仓 `PORTFOLIO.md` 为准（Automotive 组：质量优先、非收费）。

## 定位

**agent 原生、不绑定任何一家的 ECU 总线工作台**，四个闭环：

1. **观测** — 接上（或虚拟）总线，DBC 符号层解码，trace 窗、信号图表、日志与回放；
2. **仿真** — 从 DBC 做 restbus、交互式激励、场景编排；内建虚拟总线 + 模拟 ECU，无硬件全链路可跑（agent-native 的地基，CI 可测）；
3. **诊断** — UDS 控制台（ISO-TP/DoIP、会话与安全访问、DID 读写、DTC）；
4. **自动化** — 以上全部能力经 headless CLI（确定性 JSON + 退出码不撒谎 + 有界失败证据）与 MCP stdio 暴露；领域脚本是 Racket，配置是声明式 JSON。**不发明第二门私有脚本语言。**

差异化主张（对市场上封闭的席位授权工具链与其自动化缺口）：

- 跨平台真硬件（Linux SocketCAN 深路径 + macOS/Windows 厂商 C 绑定）而非单平台 + 仿真凑数；
- 纯 Racket 自包含编解码，不依赖用户机上的外部解释器运行时；
- agent 面与 GUI 同引擎：人看工作台，agent 拿 CLI/MCP，同一套语义；
- 开放格式为正本（DBC 先行），专有格式只做读兼容（迁入路径）。

## 家族边界

| 产品 | 边界 |
| --- | --- |
| Autarx | ARXML 交付分析（Windows），不动 |
| FlashPilot | 只管刷写，明确不做总线工作台（「Not a CANoe clone」），互补 |
| gPTP Studio | gPTP/802.1AS 时间同步（Linux），互补 |
| Bitsmith | 固件镜像工场，互补 |
| **Canal** | 日常总线观测/仿真/诊断的工作台座位（本产品） |

共享协议库按标准包依赖复用，不进仓复制：`dbc`（DBC 编解码）、`canbus`（SocketCAN）、`someip`、`dds`、`s2s`。ISO-TP/UDS 能力在 P3 前决定是否从 FlashPilot 引擎抽为共享家族包（先查 catalog 无等价物再立项）。

## 声明平台

**Linux + macOS + Windows。**

- Linux：深路径——SocketCAN（`canx` 一等公民）、`vcan` 进 CI、CAN XL 内核能力随上游自然继承；
- macOS / Windows：厂商适配器（PCAN-Basic、Kvaser CANlib 等）经薄 C 绑定；
- 全平台：虚拟总线 + 模拟 ECU 的无硬件路径；
- 支持矩阵只由硬件在环实测证据扩行（对齐 FlashPilot 的 DoIP 验证模式：issue 里留证据报告）。

## 技术线

- **Racket 引擎**（领域逻辑）：总线引擎、符号解码、仿真、诊断、项目模型、CLI/MCP 面；对家族协议库以标准包依赖；
- **C**（平台低层）：厂商 USB 适配器绑定壳与平台低层接口，薄而可审计；
- **Glaze 桌面壳**（复杂工作区，家族选型矩阵第 1 行）：系统 WebView + HTML/CSS/JS 单实现三平台；设计质量由家族设计标准兜底；
- **Keel**：单宿主阶段不引入；出现第二宿主（除 Glaze 外）或多端共享业务类型时再评估；
- 许可证：AGPL-3.0（同 FlashPilot）。

## 取舍

- 不做 CAPL 兼容层：赌 agent 时代，不赌私有语言生态存量；
- 专有日志格式（BLF/ASC）只读不写，作为迁入兼容（P4）；
- **CAN FD 不在取舍之列**（一等公民，P1.5 全链）；LIN 为车身电子主线能力，进 P3 而非 P4 尾巴；
- FlexRay / CAN XL / J1939 后置但不砍：格式规范与硬件证据到位即立项；
- 标定（XCP/A2L，即测量标定工具的座位）进 roadmap，不进 P1–P3；
- 公开门面自定品类，不提对标物引流（家族纪律）。

## 分期与验收门禁

**产品纪律（北极星）**：车载总线开发工作台该有的功能矩阵**一个不能少、一项不将就**——对标数十年商业席位工具的完整功能面，再以 agent 原生、开放许可与跨平台实现超越。每个功能以契约测试 + 实测证据收口后才算「有」；未落地的能力在支持矩阵与公开文案里如实缺席，不预支。

| 阶段 | 内容 | 门禁 |
| --- | --- | --- |
| P0（本仓现状） | 骨架：引擎面 + 发布管线 + 签名信任链 + 设计契约占位 | CI 绿 + `keys audit` 无缺口 |
| P1 观测 | 虚拟总线 + SocketCAN/PCAN 绑定、DBC 全链、trace/图表、日志回放、headless CLI | 第一验证切片实测（见下）+ 契约测试 + 虚拟总线 CI |
| P1.5 CAN FD 全链 | FD 帧模型与编解码、SocketCAN FD 套接字（FD_RAW）、canal.log/2、trace FD 徽标、FD 刺激；FD DBC 符号层随后经家族 `dbc` 包 | vcan FD CI 腿过内核 + 编解码往返 + log/2 双版本读写 |
| P2 仿真 | DBC restbus（静默/恢复已交付）、信号值整形（波形档案）、序列刺激、场景计划（声明式 JSON） | 无硬件闭环可在 CI 全跑 |
| P2.5 测量基本功 | trace 过滤/掩码、统计窗（总线负载、逐 id 计数/速率）、多通道总线（已交付：通道为一等帧属性、混合 virtual/socketcan 清单、逐通道收发与统计）；通道映射（DBC 按通道绑定、逐通道位速率）归 DBC 符号层项目 | 契约测试 + 视图实测 |
| P3 诊断 | **LIN/LDF 已交付**（LDF 子集导入 + 虚拟 master 排程 + 独立 ring + 第六视图 + MCP，PID 奇偶按规范向量钉死）；**ISO-TP over CAN/FD 与 UDS 控制台已交付**（会话/安全/DID 往返 + 内置模拟 ECU）；**DTC Fault Memory 面板已交付**（状态掩码读/清除/ISO 状态位解码 + 三条码模拟故障存储）；**OBD 已交付**（ISO 15031 模式 01/03/04/09 over 同一座位，P 码解码）；**ODX 已交付**（家族包 odx：ISO 22901 2.x 读取 + 服务目录 + 静态请求编码，CDD 无公开规范如实后置）；**DoIP 已交付**（家族包 doip：ISO 13400-2 帧编解码 + TCP 客户端 + UDP 发现 + 注入式模拟实体 + 重连通道——接收带期限、整条往返重试；真实目标硬件实测挂账）；协议层走家族 `diag` 包（已立：ISO-TP codec + UDS 协议/客户端，自 FlashPilot 实测实现逐字节抽取） | 模拟 ECU 诊断栈对拍 + （有硬件时）在环证据 |
| P4 格式与自动化 | ARXML 导入、BLF/ASC 只读迁入、MCP 服务器、诊断测试生成（agent-native 杀手能力）、项目/会话持久化、SOME/IP 面复用家族 `someip` | 兼容矩阵如实声明 + agent 面验收清单 |
| 后置（如实声明，非砍掉） | XCP/A2L 标定、FlexRay、CAN XL、J1939、网关路由分析 | 格式规范与硬件/在环证据到位才立项 |

## 待实测项（立项挂账）

1. **Glaze WebView 持续 trace 渲染吞吐**——P1 第一验证切片：突发帧率下虚拟滚动 + 引擎侧节流推送的实测上限，结果记入 `design/DESIGN.md` 与 issue；
2. **macOS/Windows 厂商适配器 C FFI 硬件在环**——逐适配器实测，进支持矩阵；
3. **虚拟总线确定性与 Linux CI 上 `vcan`**——时序可复现性；
4. **ISO-TP/UDS 是否抽共享家族包**——P3 前决策（先查 catalog）。

## MVP 能力清单（对标面的中性表述）

一个可信的总线工作台座位至少要有：多 vendor 硬件抽象（适配器契约 + 至少 PCAN/SocketCAN 级真硬件 + 虚拟总线）、**CAN classic + CAN FD 双全链**、LIN/LDF、DBC/ARXML 符号层、实时可视化（trace/过滤/统计/graph/gauge）、日志与回放、restbus 仿真与激励、诊断栈（ISO-TP over CAN/FD、UDS/OBD/DoIP）、多通道、headless CLI 与 agent 面。P1–P4 按此清单推进，每一项以契约测试 + 实测证据收口；矩阵缺项即排期，不存在「将就版」。

## 市场进入（诚实声明）

存量生态以席位授权工程交付物流通，转换成本真实存在。切入口按序：测试自动化与 CI、二线团队、售后诊断、安全研究。公开文案如实声明成熟度，不预支未验收的能力。

## 发版门禁清单（首个 tag 前逐项销）

- [ ] `assets/icon-512.png`（macos/windows/linux 三腿都消费）
- [ ] `raco glaze verify` 验收脚本（工作台界面落地后）
- [ ] 声明平台实装冒烟（安装、首启、核心旅程、升级/恢复）
- [ ] `keys audit` 全绿（含 `[canal]` 节与 GitHub secret 对账）
