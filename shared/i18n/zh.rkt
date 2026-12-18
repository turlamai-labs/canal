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

   ;; ---- update check ----
   'update-available "有可用更新：v~a。"
   'update-uptodate "已是最新版本。"))
