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

   ;; ---- 工作台控件 ----
   'btn-connect "连接"
   'btn-stop "停止"
   'btn-pause "暂停视图"
   'btn-resume "恢复视图"
   'btn-clear "清空"
   'btn-load-sample "载入示例"
   'btn-open-dbc "打开…"
   'nav-trace "Trace"
   'nav-signals "Signals"
   'nav-adapters "Adapters"
   'chip-nodbc "未加载数据库"
   'lbl-bus "总线"
   'lbl-rendered "已渲染"
   'lbl-commit "提交"
   'lbl-skipped "跳过"
   'lbl-trimmed "裁剪"
   'lbl-ring "环形"

   ;; ---- 更新检查 ----
   'update-available "有可用更新：v~a。"
   'update-uptodate "已是最新版本。"

   ;; ---- 错误（稳定键位；detail 携带原因） ----
   'err-dbc-parse "这个文件不是可读的 DBC 数据库。"
   'err-bad-hex "数据必须是整字节的十六进制（例如 01 A5 7C）。"
   'err-no-dialog "文件对话框需要桌面应用；在终端里请使用 CLI。"
   'err-unexpected "引擎内部发生错误。"
   'err-log-parse "这个文件不是可读的 canal.log/1 日志。"
   'err-encode "编码失败：请检查信号名与取值。"))
