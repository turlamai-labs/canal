#lang racket/base

;; LIN (Local Interconnect Network) — the body-electronics bus.
;;
;; Model: one master polls a schedule table; each slot sends a header
;; (break + sync 0x55 + protected id) and exactly one slave answers the
;; response (1..8 data bytes + checksum). The protected id carries the
;; frame id (0..59) with two parity bits; the checksum is enhanced
;; (includes the protected id, LIN 2.x) or classic (data only, 1.x).
;;
;; The virtual face: the engine runs the schedule and answers from the
;; LDF's signal init values — a LIN bus at rest IS static state, and the
;; schedule cadence is the visible heartbeat. Real transport (serial
;; TTY / SocketCAN LIN) lands with its hardware slice.

(require racket/list)

(provide (struct-out lin-frame)
         lin-id->protected
         lin-protected->id
         lin-protected-ok?
         lin-checksum
         lin-checksum-ok?
         encode-lin-response
         decode-lin-response)

;; seq: the lin bus's monotonic number; id: the frame id 0..59; data:
;; the response bytes (1..8, WITHOUT the checksum); ts: ms since the
;; lin session start; checksum-kind: 'enhanced or 'classic; checksum:
;; the response's checksum byte; response-ok?: parity and checksum
;; verified at decode (a virtual face always answers true).
(struct lin-frame (seq id data ts checksum-kind checksum response-ok?)
  #:transparent)

;; ---- protected id (LIN 1.3/2.x parity) ---------------------------------------
;; P0 = ID0 ^ ID1 ^ ID2 ^ ID4 ; P1 = ~(ID1 ^ ID3 ^ ID4 ^ ID5) ; bits 6..7.
;; (Pinned against the spec's published vectors: 0->0x80, 1->0xC1,
;; 2->0x42, 3->0x03, 0x3B->0xFB.)

(define (lin-id->protected id)
  (define (bit n) (bitwise-and (arithmetic-shift id (- n)) #x01))
  (define p0 (bitwise-xor (bit 0) (bit 1) (bit 2) (bit 4)))
  (define p1 (bitwise-and #x01
                          (bitwise-not (bitwise-xor (bit 1) (bit 3)
                                                    (bit 4) (bit 5)))))
  (bitwise-ior id (arithmetic-shift p0 6) (arithmetic-shift p1 7)))

(define (lin-protected->id pid)
  (bitwise-and pid #x3F))

;; Parity check: recompute from the id bits and compare.
(define (lin-protected-ok? pid)
  (= pid (lin-id->protected (lin-protected->id pid))))

;; ---- checksums -----------------------------------------------------------------
;; Enhanced (LIN 2.x): sum with carry over data + protected id.
;; Classic (LIN 1.x): data only. Answer is the sum's complement.

(define (sum-with-carry bytes*)
  (let loop ([bs bytes*] [acc 0])
    (cond
      [(null? bs) acc]
      [else
       (define v (+ acc (car bs)))
       (loop (cdr bs) (+ (bitwise-and v #xFF) (arithmetic-shift v -8)))])))

(define (lin-checksum pid data [kind 'enhanced])
  (define base (if (eq? kind 'enhanced) (cons pid data) data))
  (bitwise-and #xFF (bitwise-not (sum-with-carry base))))

(define (lin-checksum-ok? pid data checksum kind)
  (= checksum (lin-checksum pid data kind)))

;; ---- response codec ---------------------------------------------------------------
;; On the wire (after the header): data bytes then the checksum byte.

(define (encode-lin-response pid data [kind 'enhanced])
  ;; The response carries the PROTECTED id's checksum but the data alone
  ;; in the payload; parity rides the header.
  (append data (list (lin-checksum pid data kind))))

;; -> (values data response-ok?): decodes data + checksum, verifying
;; parity (against the header's protected id) and the checksum.
(define (decode-lin-response pid bytes* [kind 'enhanced])
  (define n (length bytes*))
  (cond
    [(or (< n 2) (> n 9))
     (values (take bytes* (min 8 n)) #f)]
    [else
     (define data (take bytes* (sub1 n)))
     (define checksum (last bytes*))
     (values data
             (and (lin-protected-ok? pid)
                  (lin-checksum-ok? pid data checksum kind)))]))
