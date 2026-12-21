#lang racket/base

;; Non-interactive native-UI acceptance check for Canal.
;;
;; Beyond the family scaffold gate (page boots, title and URL commit,
;; window captures), this drives the FIRST-RUN TASK end to end through
;; the real WebView: it navigates to `index.html?connect=1` — the
;; bootstrap query the frontend understands (family product-acceptance
;; contract; never require a human click) — and asserts from inside the
;; engine that the page's Connect action actually drove the session:
;; the virtual bus runs and the ring holds frames. A steady-state window
;; follows so the capture shows real metrics; engine stats print for the
;; measurement record in design/DESIGN.md.
;;
;; Burst gate: `CANAL_BOOT_DBC=examples/stress.dbc racket verify.rkt`
;; runs the same task against the 40-message 5 ms fixture (~8 000 msg/s).

(require racket/file
         racket/format
         glaze
         "main.rkt"
         "shared/engine/bus.rkt"
         "shared/engine/frame.rkt"
         "shared/engine/main.rkt")

(define verdicts '())

(define (deadline-for ms)
  (+ (current-inexact-milliseconds) ms))

(define (wait-until ok? ms)
  (let loop ()
    (cond
      [(ok?) #t]
      [(>= (current-inexact-milliseconds) (deadline-for ms)) #f]
      [else (sleep 0.2) (loop)])))

;; Append the bootstrap query to whatever shape the bootstrap URL has.
(define (with-connect-query url)
  (string-append url (if (regexp-match? #rx"\\?" url) "&" "?") "connect=1"))

;; The same bootstrap contract for the views: connect AND switch, so the
;; Signals/Adapters screens are acceptance-drivable without a click.
(define (with-view-query url view)
  (string-append (with-connect-query url) "&view=" view))

;; The multichannel bootstrap: two virtual channels through the same
;; first-run contract (agents and CI drive what a human would click).
(define (with-channels-query url)
  (string-append url (if (regexp-match? #rx"\\?" url) "&" "?")
                 "connect=1&channels=2"))

(define-values (_kind stop)
  (run-app #:public-dir public
           #:api api
           #:title "Canal"
           #:width 1440
           #:height 900
           #:app-id canal-app-id
           #:window-state #f
           #:on-ready
           (lambda (wv url)
             ;; Gate 1: the shell commits in the real WebView.
             (define loaded? (wait-until
                               (lambda () (equal? (webview-title wv) "Canal"))
                               15000))
             (define boot-url-ok? (and loaded? (equal? (webview-url wv) url)))

             ;; Gate 2: the first-run task. The page reloads with the
             ;; bootstrap query and performs the Connect action by
             ;; itself; the engine session must show it happened.
             (define connected? #f)
             (when loaded?
               (webview-navigate wv (with-connect-query url))
               (wait-until (lambda () (equal? (webview-title wv) "Canal")) 10000)
               (set! connected?
                     (wait-until
                       (lambda ()
                         (define bus (session-bus (current)))
                         (and (vbus-running? bus)
                              (positive? (hash-ref (vbus-stats bus) 'held))))
                       10000)))

             ;; Steady state: full metric windows plus compositor time.
             (when connected? (sleep 5.5))

             ;; Gate 3: the capture is visual evidence of the running
             ;; trace (the metrics strip numbers live in these pixels).
             (define shot (and connected? (webview-capture! wv)))
             (when shot (printf "[verify] screenshot = ~a\n" shot))

             ;; Engine-side truth printed for the measurement record.
             (when connected?
               (define stats (vbus-stats (session-bus (current))))
               (printf "[verify] engine stats = ~a\n"
                       (format "~a" stats)))

             ;; Gate 4: the Signals and Adapters screens render their
             ;; live data over the same session. Same bootstrap contract,
             ;; extended: each navigation connects AND switches the view;
             ;; the captures are the visual evidence (chart with picker
             ;; options, adapters rows with the connected state).
             (define (shot-ok? path)
               (and path (file-exists? path) (> (file-size path) 0)))

             (define signals-shot #f)
             (define adapters-shot #f)
             (define simulate-shot #f)
             (when connected?
               (webview-navigate wv (with-view-query url "signals"))
               (wait-until (lambda () (equal? (webview-title wv) "Canal")) 10000)
               ;; A few sampler windows: the chart's point ring fills and
               ;; the live-values table shows decoded signals.
               (sleep 2.5)
               (set! signals-shot (webview-capture! wv))
               (when signals-shot
                 (printf "[verify] signals screenshot = ~a\n" signals-shot))

               (webview-navigate wv (with-view-query url "adapters"))
               (wait-until (lambda () (equal? (webview-title wv) "Canal")) 10000)
               (sleep 1.0)
               (set! adapters-shot (webview-capture! wv))
               (when adapters-shot
                 (printf "[verify] adapters screenshot = ~a\n" adapters-shot))

               ;; The simulate leg: the restbus rows and the stimulus
               ;; form over the same running session.
               (webview-navigate wv (with-view-query url "simulate"))
               (wait-until (lambda () (equal? (webview-title wv) "Canal")) 10000)
               (sleep 1.5)
               (set! simulate-shot (webview-capture! wv))
               (when simulate-shot
                 (printf "[verify] simulate screenshot = ~a\n" simulate-shot)))

             ;; Gate 5: the multichannel face. ?connect=1&channels=2
             ;; connects TWO virtual channels; a channel-1 send must
             ;; land in the ring TAGGED ch 1 — the channel is born on
             ;; the bus, never painted on afterwards.
             (define mc-connected? #f)
             (define mc-tagged? #f)
             (define mc-shot #f)
             (when connected?
               (webview-navigate wv (with-channels-query url))
               (wait-until (lambda () (equal? (webview-title wv) "Canal")) 10000)
               (set! mc-connected?
                     (wait-until
                       (lambda ()
                         (and (vbus-running? (session-bus (current)))
                              (= 2 (hash-ref (bus-interfaces "en") 'channels))))
                       10000))
               (when mc-connected?
                 (bus-send-ch #x7E5 0 "C0FFEE" 1 0 1 0 "en")
                 (define mc-bus (session-bus (current)))
                 ;; Cursor-following poll: at burst rates the ring outruns
                 ;; any fixed window, so each pass resumes from its own
                 ;; next cursor (the same contract the trace view uses).
                 (define mc-cursor 0)
                 (set! mc-tagged?
                       (wait-until
                         (lambda ()
                           (define-values (mc-frames mc-next _mc-skip)
                             (vbus-poll mc-bus mc-cursor 500))
                           (set! mc-cursor mc-next)
                           (if (if (member #t
                                           (map (lambda (f)
                                                  (and (= (frame-id f) #x7E5)
                                                       (= (frame-ch f) 1)))
                                                mc-frames))
                                   #t #f)
                               #t
                               #f))
                         8000))
                 (sleep 1.0)
                 (set! mc-shot (webview-capture! wv))
                 (when mc-shot
                   (printf "[verify] multichannel screenshot = ~a\n" mc-shot))))

             ;; Gate 6: the diagnostics console. Same bootstrap contract
             ;; (?view=diagnostics), then a route-driven round trip: the
             ;; session opens with the simulated ECU, a DID read answers
             ;; the canned VIN, and the DTC fault memory reads three
             ;; decoded rows through the engine's own ring.
             (define diag-ok? #f)
             (define obd-ok? #f)
             (define dtc-ok? #f)
             (define diag-shot #f)
             (when connected?
               (webview-navigate wv (with-view-query url "diagnostics"))
               (wait-until (lambda () (equal? (webview-title wv) "Canal")) 10000)
               ;; Let the page's own first-run connect finish first: it
               ;; reaps sessions by the fresh-session contract, and the
               ;; harness's diag-open must not race it.
               (sleep 1.0)
               (define d-open (diag-open #x7E0 #x7E8 0 8 1 "en"))
               (when (hash-ref d-open 'ok #f)
                 (define d-vin (diag-send "22F190" "en"))
                 (set! diag-ok?
                       (and (hash-ref d-vin 'positive #f)
                            (if (regexp-match? "43414E414C53494D"
                                               (string-upcase
                                                (hash-ref d-vin 'payload "")))
                                #t #f)))
                 (define d-obd (diag-obd 3 0 "en"))
                 (set! obd-ok? (hash-ref d-obd 'ok #f))
                 (define d-dtc (diag-dtc 0 "en"))
                 (set! dtc-ok?
                       (and (hash-ref d-dtc 'ok #f)
                            (= (length (hash-ref d-dtc 'rows '())) 3)
                            (if (findf (lambda (r)
                                         (equal? (hash-ref r 'code) "0x010870"))
                                       (hash-ref d-dtc 'rows '()))
                                #t #f)))
                 (sleep 1.0)
                 (set! diag-shot (webview-capture! wv))
                 (when diag-shot
                   (printf "[verify] diagnostics screenshot = ~a\n" diag-shot))
                 (diag-close "en")))

             ;; Gate 7: the LIN seat. Bootstrap contract (?view=lin),
             ;; then the sample network over the routes: open, wait for
             ;; the schedule to flow, verify a spec-parity protected id
             ;; in the polled frames, capture, stop.
             (define lin-ok? #f)
             (define lin-shot #f)
             (when connected?
               (webview-navigate wv (with-view-query url "lin"))
               (wait-until (lambda () (equal? (webview-title wv) "Canal")) 10000)
               (define l-open (lin-open "" "en"))
               (when (hash-ref l-open 'ok #f)
                 (sleep 1.0)
                 (define l-t (lin-trace -1 100 "en"))
                 (set! lin-ok?
                       (and (hash-ref l-t 'ok #f)
                            (> (length (hash-ref l-t 'frames '())) 2)
                            (if (findf (lambda (f)
                                         (= (hash-ref f 'protectedId) #x50))
                                       (hash-ref l-t 'frames '()))
                                #t #f)))
                 (sleep 0.5)
                 (set! lin-shot (webview-capture! wv))
                 (when lin-shot
                   (printf "[verify] lin screenshot = ~a\n" lin-shot))
                 (lin-stop "en")))

             (set! verdicts
                   (list (cons 'page-loaded loaded?)
                         (cons 'url boot-url-ok?)
                         (cons 'first-run-connected connected?)
                         (cons 'capture (shot-ok? shot))
                         (cons 'signals-capture (shot-ok? signals-shot))
                         (cons 'adapters-capture (shot-ok? adapters-shot))
                         (cons 'simulate-capture (shot-ok? simulate-shot))
                         (cons 'multichannel-connected mc-connected?)
                         (cons 'multichannel-tagged mc-tagged?)
                         (cons 'multichannel-capture (shot-ok? mc-shot))
                         (cons 'diagnostics-roundtrip diag-ok?)
                         (cons 'diagnostics-obd obd-ok?)
                         (cons 'diagnostics-dtc dtc-ok?)
                         (cons 'diagnostics-capture (shot-ok? diag-shot))
                         (cons 'lin-running lin-ok?)
                         (cons 'lin-capture (shot-ok? lin-shot))))
             (webview-close wv))))

(void (stop))

(for ([verdict (in-list verdicts)])
  (printf "[verify] ~a = ~a\n" (car verdict) (cdr verdict)))

(unless (and (pair? verdicts) (andmap cdr verdicts))
  (eprintf "[verify] native UI verification failed\n")
  (exit 1))

(displayln "[verify] ALL PASS")
