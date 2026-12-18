#lang racket/base

;; Canal engine — the typed API surface (glaze.rktd schema-module).
;;
;; Canal is an agent-native, vendor-neutral ECU bus workbench: observe,
;; simulate, diagnose, automate. This module currently carries the
;; release skeleton (health / meta / i18n / update-check); the bus engine
;; lands with the P1 slices (see docs/PRODUCT.md). Every string-bearing
;; route takes `lang` ("en" | "zh"); string tables live in ../i18n.

(require glaze
         glaze/api-macros
         glaze/types
         racket/symbol
         "../i18n/en.rkt"
         (prefix-in zh: "../i18n/zh.rkt")
         "updater.rkt")

(provide api
         canal-app-id
         app-version)

(define canal-app-id "com.turlamai.canal")
(define app-version "0.1.0")

;; ---- string tables ----------------------------------------------------------

(define en-strings strings)
(define zh-strings zh:strings)

(define (strings-for lang)
  (if (equal? lang "zh") zh-strings en-strings))

(define (s lang key)
  (hash-ref (strings-for lang) key (hash-ref en-strings key (symbol->string key))))

(define (norm-lang lang)
  (if (equal? lang "zh") "zh" "en"))

;; ---- routes -------------------------------------------------------------------
;; POST everywhere (invoke style), matching the family's bridge contract.

(define-api-routes api
  [(GET "api/health" #:returns (grecord "Health" "ok" GString
                                         "version" GString))
   (health)
   (hasheq 'ok #t 'version app-version)]

  [(POST "api/app/meta" #:returns GValue)
   (app-meta [lang GString "en"])
   (hasheq 'name (s (norm-lang lang) 'app-name) 'version app-version)]

  [(POST "api/i18n/strings" #:returns GValue)
   (i18n-strings [lang GString "en"])
   (strings-for (norm-lang lang))]

  [(POST "api/app/update-check" #:returns GValue)
   (app-update-check [lang GString "en"])
   (let ([l (norm-lang lang)])
     ;; Family notify-and-open semantics: a failed check degrades to
     ;; "up to date", never to a less-verified claim.
     (define candidate (check-update-signed app-version))
     (if candidate
         (hasheq 'ok #t 'update-available #t
                 'version (hash-ref candidate 'version)
                 'url (hash-ref candidate 'url)
                 'phrase (format (s l 'update-available)
                                 (hash-ref candidate 'version)))
         (hasheq 'ok #t 'update-available #f
                 'phrase (s l 'update-uptodate))))])

(module+ test
  (require rackunit)
  ;; Health and the string-table contract, no display needed.
  (check-equal? (hash-ref (health) 'ok) #t)
  (check-equal? (hash-ref (health) 'version) app-version)
  (check-equal? (hash-ref (app-meta "en") 'name) "Canal")
  (check-equal? (hash-ref (app-meta "en") 'version) "0.1.0")
  ;; Key parity: en and zh carry the same keys (中英同源), so no message
  ;; can fall back to its raw key in one language.
  (check-equal? (sort (hash-keys en-strings) symbol<?)
                (sort (hash-keys zh-strings) symbol<?)))
