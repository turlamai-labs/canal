# Canal

**agent 原生、不绑定任何一家的 ECU 总线工作台——观测、仿真、诊断、自动化。**

**简体中文** · [English](README.md)

[![CI](https://github.com/turlamai-labs/canal/actions/workflows/ci.yml/badge.svg)](https://github.com/turlamai-labs/canal/actions/workflows/ci.yml) [![Racket](https://img.shields.io/badge/Racket-9F1D20?logo=racket&logoColor=white)](https://racket-lang.org/) [![License: AGPL-3.0](https://img.shields.io/badge/license-AGPL--3.0-blue)](LICENSE)

> **开发预览——第一环已能跑。** P1 观测种子已上线并由 CI 验证：虚拟总线引擎（有界 latest-wins 环、可计数溢出、cursor 轮询）、家族 DBC 解码、桌面窗口里接真实路由的工作台 trace 面、无头确定性 CLI。首任务验收直接跑在真 WebView 上（`verify.rkt`；压测腿 8 000 msg/s）。尚未发布安装包；硬件适配、诊断栈与 MCP 面按下方分期落地。

## 为什么是 Canal

车辆总线工程的日常座位，长期属于一个封闭、按席授权、锁死 Windows 的工具链：自动化只能靠 COM 驱动 GUI，脚本是一门小众私有方言。开源生态的零件很好——信号数据库、总线传输、协议编解码——但没有人把它们组装成一个工程师（或一个 agent）能整天坐在里面的产品。Canal 的下注：

- **天生不绑定任何一家。** 任意适配器：SocketCAN 优先，厂商 USB 接口走薄 C 绑定；任意数据库：DBC 优先，逐步覆盖开放格式家族；任意自动化宿主：headless CLI 与 MCP 服务器和桌面工作台跑同一个 Racket 引擎。
- **agent 原生，不是给 agent 献媚。** 确定性 JSON、不撒谎的退出码、有界的失败证据——外加内建虚拟总线和模拟 ECU：整条闭环不接任何硬件就能跑、就能进 CI。
- **不发明第二门私有语言。** 领域脚本是 Racket；配置是人读得懂、agent 能写能 diff 的声明式 JSON。工作台服务人，同一引擎服务 agent。
- **Racket + C。** 领域逻辑全部纯 Racket（家族协议编解码逐位精确、零 FFI）；厂商库只经薄而可审计的 C 壳接入。

## 状态

| 阶段 | 范围 | 状态 |
| --- | --- | --- |
| P0 | 骨架：引擎面、发布管线、设计契约 | 完成 |
| P1 | 观测——虚拟总线 + SocketCAN、DBC 解码、trace/图表、日志回放、headless CLI | 进行中——引擎、CLI、trace 面、首验已测；SocketCAN、日志回放随后 |
| P2 | 仿真——DBC restbus、交互激励、场景计划 | 待做 |
| P3 | 诊断——ISO-TP/DoIP 上的 UDS 控制台、会话、安全访问、DID、DTC | 待做 |
| P4 | 格式与自动化——ARXML/LDF/ODX 导入、日志格式兼容、MCP 服务器、测试生成 | 待做 |

声明平台：Linux（深路径——SocketCAN 与 `vcan` CI）、macOS 与 Windows（厂商适配器 C 绑定）。全平台共享虚拟总线无硬件路径。支持矩阵只由实测证据扩行，不靠雄心。

## 安装

尚未发布任何 release 资产。从源码构建并运行骨架（先装 Racket，再装 glaze 与 crypto）：

```bash
git clone https://github.com/turlamai-labs/canal.git
cd canal
raco pkg install --auto --no-docs --skip-installed \
  git+https://github.com/turlamai-labs/glaze.git#e2731a3a1440c9cf705f2c0e77b945a3dec05e79
raco pkg install --auto --no-docs --skip-installed crypto
raco make main.rkt
racket main.rkt
```

发布后每个 tag 携带家族资产集（Linux `deb/rpm/AppImage/flatpak/tar.gz` ×2 架构、macOS `DMG/zip`（Apple Silicon）、Windows `MSI/zip`）、一份聚合 `SHA256SUMS`，以及由内建 updater 验签的 Ed25519 签名 `update-manifest.json`。

## 文档语言

英文为公开默认；完整中文路径在 `*.zh-CN.md`，与英文互链。

## 许可证

AGPL-3.0——见 [LICENSE](LICENSE)。
