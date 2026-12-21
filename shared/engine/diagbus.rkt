#lang racket/base

;; The family diagnostics binding: Canal's bus as a diag can-bus.
;;
;; diag's ISO-TP/UDS layers speak gen:can-bus — a PUSH interface (one
;; listener per bus view, called on every arriving frame). Canal's
;; engine is a PULL ring: bounded latest-wins, cursor polling, one ring
;; per session with channels as frame fields. This adapter bridges the
;; two worlds: one pump thread per view polls the ring and dispatches
;; every retained frame to the listener, so the family protocol stack
;; runs over the SAME ring the trace, the recorder and the statistics
;; see — one engine, one truth, also for diagnostics.
;;
;; Own sends land in the ring and come back through the pump (like the
;; simulated segment: the sender hears itself). ISO-TP endpoints filter
;; by their rx id, so the echo is harmless by construction — the
;; request id is never the response id.
;;
;; Lifecycle: each view owns its pump thread under its own custodian;
;; can-bus-dispose! (or vbus-stop! reaping nothing here — the pump is
;; adapter-owned) stops it. Dispose views when the diagnostic session
;; ends.

(require racket/list
         diag/isotp/codec
         diag/transport/can-bus
         "bus.rkt"
         "frame.rkt")

(provide make-canal-diag-bus
         canal-diag-bus?
         canal-diag-bus-pump-alive?)

(struct canal-diag-bus
        (name bus ch send! listener-box pump-box cust-box cursor-box)
  #:methods gen:can-bus
  [(define (can-bus-name b) (canal-diag-bus-name b))
   (define (can-bus-open! b) (canal-pump-start! b))
   (define (can-bus-send! b frame)
     ;; Through the ENGINE's write face for this channel: virtual sends
     ;; land in the ring tagged with ch; socketcan sends go out that
     ;; channel's own fd. FD is implied by the payload length.
     ((canal-diag-bus-send! b)
      (can-frame-id frame)
      (can-frame-extended? frame)
      (list->bytes (can-frame-data frame))))
   (define (can-bus-on-frame! b listener)
     (set-box! (canal-diag-bus-listener-box b) listener))
   (define (can-bus-dispose! b) (canal-pump-stop! b))])

;; One pump per view: poll the ring from a private cursor and hand every
;; retained frame to the listener (a diag can-frame: byte-list data).
(define (canal-pump-start! b)
  (unless (unbox (canal-diag-bus-pump-box b))
    (define cust (make-custodian))
    (define stop-sema (make-semaphore 0))
    (define thd
      (parameterize ([current-custodian cust])
        (thread
         (lambda ()
           (let loop ()
             (cond
               [(sync/timeout 0 stop-sema) (void)]
               [else
                (define-values (frames next _skipped)
                  (vbus-poll (canal-diag-bus-bus b)
                             (unbox (canal-diag-bus-cursor-box b))
                             256))
                (define listener (unbox (canal-diag-bus-listener-box b)))
                (set-box! (canal-diag-bus-cursor-box b) next)
                (when listener
                  (for ([f (in-list frames)])
                    (with-handlers ([exn:fail? (lambda (_) (void))])
                      (listener (can-frame (frame-id f)
                                           (frame-extended? f)
                                           (bytes->list (frame-data f)))))))
                (unless (pair? frames) (sleep 0.002))
                (loop)]))))))
    (set-box! (canal-diag-bus-cust-box b) cust)
    (set-box! (canal-diag-bus-pump-box b) (cons thd stop-sema))))

(define (canal-pump-stop! b)
  (define pump (unbox (canal-diag-bus-pump-box b)))
  (when pump
    (semaphore-post (cdr pump))
    (custodian-shutdown-all (unbox (canal-diag-bus-cust-box b)))
    (set-box! (canal-diag-bus-pump-box b) #f)))

(define (canal-diag-bus-pump-alive? b)
  (and (unbox (canal-diag-bus-pump-box b)) #t))

;; bus: the session vbus. ch: the channel frames are sent on (the P2.5
;; multichannel face — every diagnostic view pins its channel). send!:
;; (id extended? bytes -> void) — the engine's write face for that
;; channel (virtual: vbus-push! tagged ch; socketcan: that channel's fd).
;; name: for diagnostics of the diagnostics.
(define (make-canal-diag-bus bus ch send! [name "canal-diag"])
  ;; The view joins the bus NOW: cursor at the current sequence, so the
  ;; pump delivers only frames pushed after this view existed. A cursor
  ;; of 0 replayed the whole retained ring into every fresh endpoint —
  ;; stale requests re-triggered replies and stale answers mismatched
  ;; the next exchange (found over the reopen race).
  (define join-cursor
    (sub1 (hash-ref (vbus-stats bus) 'nextSeq)))
  (canal-diag-bus name bus ch send! (box #f) (box #f) (box #f)
                  (box join-cursor)))
