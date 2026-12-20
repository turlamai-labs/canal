#lang racket/base

;; 简体中文字符串。键与 en.rkt 一一对应（中英同源）。
;; 键名是稳定标识符；界面真源 = design/prototype/。
;; 说明文案是产品核心资产，不是注释——保持教学级质量。

(provide strings)

(define strings
  (hasheq
   ;; ---- app ----
   'app-name "Canal"
   'tagline "agent 原生、不绑定任何一家的 ECU 总线工作台"

   ;; ---- 总线与 trace 短语 ----
   'bus-virtual-label "虚拟总线（进程内，合成流量）"
   'bus-socketcan-label "SocketCAN：~a（Linux 原生）"
   'phrase-connected-iface "总线已连接：~a。"
   'err-iface "这台机器上没有可用的总线接口。"
   'phrase-connected "虚拟总线已按示例调度运行。"
   'phrase-stopped "总线已停止，trace 保留现有内容。"
   'phrase-cleared "已清空 trace。"
   'phrase-dbc-loaded "数据库已加载。"
   'note-unknown-id "当前加载数据库里没有这个 id 的报文。"
   'filter-dbc "DBC 数据库"
   'dialog-open-dbc "打开 DBC 数据库"
   'dialog-save-log "保存总线日志"
   'dialog-open-log "打开总线日志"
   'filter-log "Canal 总线日志"
   'note-sampling "环形缓冲已跑过客户端；跳过的帧已计数，视图保持在最新帧。"
   'status-idle "空闲。连接以启动虚拟总线。"
   'phrase-record-started "正在把总线流量记录到 ~a。"
   'phrase-record-stopped "记录已停止：~a 帧、~a 个断点标记、跳过 ~a 帧。"
   'phrase-replay-started "回放日志：~a 帧。"
   'phrase-sent "帧 ~a 已发送（~a 字节）。"
   'phrase-restbus-toggled "报文 ~a：~a。"
   'rb-on "发送中"
   'rb-off "已静默"
   'rb-note-virtual "静默保留环与时钟，仅该 id 停发。"
   'rb-note-other "Restbus 只驱动虚拟调度——当前驱动：~a。"

   ;; ---- 工作台控件 ----
   'btn-connect "连接"
   'btn-stop "停止"
   'btn-pause "暂停视图"
   'btn-resume "恢复视图"
   'btn-clear "清空"
   'btn-record "记录"
   'btn-stop-record "停止记录"
   'btn-replay "回放…"
   'btn-load-sample "载入示例"
   'btn-open-dbc "打开…"
   'nav-trace "Trace"
   'nav-signals "Signals"
   'nav-adapters "Adapters"
   'nav-simulate "仿真"
   'chip-nodbc "未加载数据库"
   'lbl-bus "总线"
   'lbl-rendered "已渲染"
   'lbl-commit "提交"
   'lbl-skipped "跳过"
   'lbl-trimmed "裁剪"
   'lbl-ring "环形"

   ;; ---- 仿真视图 ----
   'sim-restbus-head "Restbus——调度报文"
   'sim-stim-head "刺激——发送一帧"
   'lbl-period "周期"
   'btn-mute "静默"
   'btn-unmute "恢复"
   'sim-signals-note "原始值或 VAL_ 名——编码面两者都收。"
   'sim-pick-none "选择报文…"
   'btn-send "发送"
   'sim-raw-head "原始帧"
   'sim-data "数据（十六进制）"
   'sim-ext "29 位扩展帧"
   'sim-fd "CAN FD"
   'lbl-kind "类型"
   'kind-classic "CAN 经典帧"
   'kind-fd "CAN FD 帧"

   ;; ---- Signals 与 Adapters 视图 ----
   'sig-head "实时数值"
   'sig-nodbc-note "未加载数据库——装载 DBC 后此处解码数值。"
   'sig-nothing "总线上暂无流量。连接总线，每条报文的最新一帧会落到这里。"
   'sig-chart-none "—"
   'ad-iface-head "总线接口"
   'ad-virtual-desc "进程内合成流量；所有平台共享的无硬件路径。"
   'ad-socketcan-desc "Linux 原生——经内核的真实 CAN 套接字（CI 用 vcan）。"
   'ad-usb-name "厂商 USB（PCAN · Kvaser）"
   'ad-usb-desc "macOS / Windows 经厂商库走 C 绑定。支持矩阵行只在硬件实测后出现。"
   'st-connected "运行中"
   'st-idle "已停止"
   'st-planned "规划中"
   'ad-dbc-head "数据库"
   'ad-rec-head "记录器"
   'rec-idle "未在记录。"
   'kv-file "文件"
   'kv-messages "报文"
   'kv-signals "信号"
   'kv-cycle "周期时间"
   'kv-path "路径"
   'kv-frames "帧数"
   'kv-gaps "断点标记"
   'kv-skipped "跳过帧数"

   ;; ---- 更新检查 ----
   'update-available "有可用更新：v~a。"
   'update-uptodate "已是最新版本。"

   ;; ---- 错误（稳定键位；detail 携带原因） ----
   'err-dbc-parse "这个文件不是可读的 DBC 数据库。"
   'err-bad-hex "数据必须是整字节的十六进制（例如 01 A5 7C）。"
   'err-no-dialog "文件对话框需要桌面应用；在终端里请使用 CLI。"
   'err-unexpected "引擎内部发生错误。"
   'err-log-parse "这个文件不是可读的 canal.log/1 日志。"
   'err-encode "编码失败：请检查信号名与取值。"
   'err-not-running "总线未运行——请先连接。"
   'err-bad-id "id 超出帧格式（11 位，或 29 位扩展）。"
   'err-bad-dlc "经典 CAN 最多 8 字节。"
   'err-bad-dlc-fd "CAN FD 最多 64 字节。"))
