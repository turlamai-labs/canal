# Canal agent contract

## 家族设计（必读入口）

- 设计/UI 任务先加载 `tlai-product`，必读 `references/policy.md` 与 `references/design-standard.md`（理念、决策规则、UI 验收）。技能缺失时读取 ZCode 真源：macOS/Linux `~/Sync/ZCode/skills/tlai-product/`；Windows `D:/ZCode/skills/tlai-product/`。无法读取须报告规范未核验，不凭记忆跳过。
- 家族规范管共性；本仓现有设计、行为与 token 真源管具体值和产品差异。例外记回原契约，不复制家族规则或新增数值表；已有界面按下一次相关切片渐进对齐。
- 改界面先改原型、落账后实现；按家族 UI 清单与本仓当前技术线的既有门禁验收，原型对照和真实交互证据都要保留；对外宣传使用验收后的实物截图。

Agent-native, vendor-neutral ECU bus workbench, glaze line. Observe,
simulate, diagnose, automate. Local by design.

Start with `raco glaze inspect --json`; run `raco glaze schema check --json`
before merging an API change.

## 实现路由（agent 按任务读真源）

- 产品定位、选线、分期与待实测项 = `docs/PRODUCT.md`（立项决策真源）。
- 引擎真源 = `shared/engine/`；引擎 API 契约 = `glaze-schema.json`（改动前跑 schema check）。
- 实现界面以 `design/prototype/` 为准（原型切片待建，见 `design/DESIGN.md` 退出条件）：对照 HTML/CSS/JS 与实物截图验收，不依赖散文复述。
- Token/几何值真源 = `design/prototype/shared.css`（原型落地后生效）；`design/DESIGN.md` 只记语义名、用途与决策。
- 改界面先改原型再改代码（tlai-product）；动共享层（design/、shared/）先 issue 声明，同 commit 落契约。

## Agent 入口（平台与入口表）

| 入口 | 平台 | 目录 | 形态 | 用例范围 |
|---|---|---|---|---|
| CLI `racket app/cli.rkt <dump\|record\|replay>` | Linux / macOS / Windows | `app/cli.rkt` | 一次性、离线、确定性 JSON；退出码 0 成功 · 2 用法 · 3 DBC/日志/IO | 离线 tick 面转储、行日志记录与回放 |
| MCP `racket app/mcp.rkt`（stdio） | Linux（SocketCAN 最厚）/ macOS | `app/mcp.rkt`，工具表 `app/mcp-tools.rkt` | 常驻会话：observe / simulate / diagnose 需要跨调用保持总线 | 连接、发送、观察、编解码、Restbus、记录回放、DBC、诊断、ODX、DoIP、LIN |

- 操作表真源 = `app/operations.rkt`（用例组、入口、输入、输出、权限），文档 `docs/AGENT-OPERATIONS.md` 由它生成；`app/agent-contract-test.rkt` 校验三件事：MCP `tools/list` 与表的 MCP 行一致、CLI 子命令与表的 CLI 行一致、文档与代码一致。
- 新增 MCP 工具或 CLI 子命令时同 PR 补 `app/operations.rkt` 的分组与权限，并重新生成文档（`racket app/operations.rkt --markdown > docs/AGENT-OPERATIONS.md`）。

## Verification floor

- `raco test shared/engine/` — engine unit tests。
- `raco glaze schema check --json` — API 变更零破坏。
- `raco make main.rkt` — 入口可编译。
- 前端 chrome 文案 `public/i18n.js` 与引擎侧 `shared/i18n/` 键位对齐（中英同源），两表同 PR 维护。
- Agent 面（CLI/MCP，P1 落地）的验收门禁：确定性 JSON、退出码不撒谎、失败证据有界——以契约测试落地，不以 Racket 单测替代：`raco test app/agent-contract-test.rkt`（含 MCP tools/list 与操作表一致、文档无漂移）。

## 常用命令

```bash
raco pkg install --auto --no-docs --skip-installed \
  git+https://github.com/turlamai-labs/glaze.git#e2731a3a1440c9cf705f2c0e77b945a3dec05e79
raco pkg install --auto --no-docs --skip-installed crypto
raco make main.rkt
raco test shared/engine/
raco test app/agent-contract-test.rkt
raco glaze schema check --json
bash scripts/check-release-version.sh
```

## Release and update discipline

- 版本同值：仓库根 `VERSION` + `shared/engine/main.rkt` 的 `app-version` + `CHANGELOG.md` 顶部段；`bash scripts/check-release-version.sh`（tag 传参时校验 tag）进 CI 常跑。发布 = 同值 + annotated tag `v*`，轻量 tag 被 validate 拒绝。
- 更新 feed 是 Ed25519 签名的 `update-manifest.json`（release 资产，`releases/latest/download/`），公钥嵌在 `shared/engine/updater.rkt`、私钥只在 CI secret 与 `~/Sync/Keys/secrets.ini` `[canal]`——缺签名密钥 release.yml 拒绝发版（fail-closed）；永不发未签名 feed。私钥散件即到即收，本地不留副本。
- 发布后复检：SHA256SUMS 抽验 + updater 验证器 `verify-manifest-signature` 验签 update-manifest.json。家族正典：termpilot（glaze 线 release 管线）。
- 发版前置门禁（首个 tag 前逐项销）：应用图标 `assets/icon-512.png`（三平台腿都消费）、`raco glaze verify` 脚本、声明平台实装冒烟。骨架期不 tag。

## Domain rules

- 任何总线样例、帧、信号、诊断序列一律合成（synthetic），零公司/项目信息进仓。
- 平台与硬件如实声明：Linux（SocketCAN 深路径）最厚，macOS/Windows 走厂商适配器 C 绑定；未实测的硬件组合不写进支持矩阵，支持矩阵只由实测证据扩行。
- 失败有据：agent 面输出确定性 JSON，错误带稳定键位（中英同源本地化）。
- 说明文案是产品核心资产，不是注释：教学级质量，中英同源（i18n 键稳定）。

## 组合定位（Portfolio placement）

本产品是 Automotive 组质量优先的非收费开发项目（组合真源 `PORTFOLIO.md`）：语义正确性、设备/硬件证据、安全工程优先，不做商业化工作流。家族分工：Autarx 管 ARXML 交付分析（Windows），FlashPilot 只管刷写（明确不做总线工作台），gPTP Studio 管时间同步（Linux），Bitsmith 管固件镜像；Canal 是日常总线观测/仿真/诊断的工作台座位。共享协议库（`dbc`、`canbus`、`someip`、`dds`、`s2s`）按标准包依赖复用，不在本仓内复制。

## Documentation languages

Public default documentation is English; maintain complete Chinese user paths in `*.zh-CN.md`, with reciprocal links. Update both languages when prices, quotas, installation, recovery, privacy or supported platforms change. API/protocol identifiers and commands remain unchanged; do not maintain a second normative protocol or implementation. Follow the [family language policy](https://github.com/turlamai-labs/turlamai.github.io/blob/main/docs/DOCUMENTATION-LANGUAGES.md). Existing internal notes are not a claim that every document is bilingual.
