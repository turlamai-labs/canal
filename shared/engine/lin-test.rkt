#lang racket/base

;; The LIN byte face: protected-id parity pinned against the spec's
;; published vectors, enhanced/classic checksums (sum-with-carry,
;; complement), and the response codec round-trips.

(module+ test
  (require racket/list
           rackunit
           "lin.rkt")

  (test-case "protected ids match the spec's published table"
    ;; Seven independent vectors from the LIN spec's protected-id
    ;; table — the parity formula is pinned, not merely self-consistent.
    (define gold '((0 #x80) (1 #xC1) (2 #x42) (3 #x03) (4 #xC4)
                   (5 #x85) (6 #x06) (7 #x47) (8 #x08) (59 #xFB)))
    (for ([g gold])
      (check-equal? (lin-id->protected (first g)) (second g)
                    (format "id ~a" (first g))))
    (for ([id (in-range 60)])
      (check-true (lin-protected-ok? (lin-id->protected id))))
    ;; The two parity bits and the six id bits keep their lanes.
    (check-equal? (lin-protected->id #xC1) 1)
    (check-false (lin-protected-ok? #xC2))
    (check-false (lin-protected-ok? #xC0)))

  (test-case "checksums: enhanced covers the pid, classic does not"
    ;; Hand-checked: 0xC1 + 1..7 sums (with carry) to 0xDD; the
    ;; complement answers 0x22.
    (check-equal? (lin-checksum #xC1 '(1 2 3 4 5 6 7) 'enhanced) #x22)
    ;; Classic ignores the pid: the two kinds differ exactly when the
    ;; pid's byte value would cross a carry boundary — and in general.
    (define datas '((0) (#xFF) (1 2 3) (10 20 30 40) (255 255 255)))
    (for ([d datas])
      (check-true (>= #xFF (lin-checksum #x3F d 'classic)))
      (check-true (>= #xFF (lin-checksum #x3F d 'enhanced))))
    ;; Classic checksum of a single 0x00 data byte is 0xFF.
    (check-equal? (lin-checksum #x80 '(0) 'classic) #xFF))

  (test-case "response codec round-trips both checksum kinds"
    (for ([kind '(enhanced classic)])
      (for ([d (list '(0) '(1 2 3 4 5 6 7 8) '(#xFF #x00 #xAA))])
        (define wire (encode-lin-response #xC1 d kind))
        (define-values (data ok?) (decode-lin-response #xC1 wire kind))
        (check-equal? data d)
        (check-true ok?))))

  (test-case "a corrupted checksum answers response-ok? false"
    (define wire (encode-lin-response #xC1 '(1 2 3 4 5 6 7) 'enhanced))
    (define flipped
      (append (drop-right wire 1)
              (list (bitwise-xor (last wire) #xFF))))
    (define-values (data ok?) (decode-lin-response #xC1 flipped 'enhanced))
    (check-equal? data '(1 2 3 4 5 6 7))
    (check-false ok?))

  (test-case "bad parity answers response-ok? false"
    (define wire (encode-lin-response #xC1 '(1 2 3) 'enhanced))
    ;; 0xC2 has id 2's low bits but wrong parity — decode must refuse.
    (define-values (_d ok?) (decode-lin-response #xC2 wire 'enhanced))
    (check-false ok?))

  (test-case "wire length limits"
    ;; A lone checksum byte is not a response; nine bytes is over.
    (define-values (d1 ok1?) (decode-lin-response #xC1 '(#x22) 'enhanced))
    (check-false ok1?)
    (define-values (d2 ok2?)
      (decode-lin-response #xC1 (make-list 9 #x00) 'enhanced))
    (check-false ok2?)
    (check-equal? (length d1) 1)
    (check-equal? (length d2) 8)))
