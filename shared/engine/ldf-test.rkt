#lang racket/base

;; The LDF import: the subset we read (nodes, signals, frames,
;; schedule tables) in both block shapes — multi-line and single-line —
;; and the unread-section discipline (counted with a first sample,
;; never silently dropped).

(module+ test
  (require racket/list
           rackunit
           "ldf.rkt")

  (define sample
    #<<END
LIN_description_file;
LIN_protocol_version = "2.1";
LIN_language_version = "2.1";
LIN_speed = 19200;

Nodes {
  Master: CEM, 0.1, 32 ;
  Slaves: Motor, Switch ;
}

Signals {
  MotorPos: 10, 0, Motor, CEM ;
  MotorControl: 8, 0, CEM, Motor ;
 SwitchState: 1, 0, Switch, CEM ;
}

Frames {
  MotorControl: 1, CEM, 3 {
    MotorControl, 0 ;
  }
  MotorPos: 2, Motor, 3 { MotorPos, 0 ; }
  SwitchState: 3, Switch, 1 { SwitchState, 0 ; }
}

Node_attributes {
  Motor {
    protocol_version = "2.1";
  }
}

Sporadic_frames {
  Collision : CEM { Motor ; }
}

Schedule_tables {
  MotorScheduler {
    MotorControl delay 100 ms ;
    MotorPos delay 100 ms ;
    SwitchState delay 50 ms ;
  }
  FastPoll { MotorPos delay 10 ms ; }
}
END
)

  (define-values (db info) (read-ldf-bytes (string->bytes/utf-8 sample)))

  (test-case "header and nodes"
    (check-equal? (ldf-db-protocol-version db) "2.1")
    (check-equal? (ldf-db-speed db) 19200)
    (check-equal? (ldf-db-master db) "CEM")
    (check-equal? (ldf-db-slaves db) '("Motor" "Switch")))

  (test-case "signals"
    (define sigs (ldf-db-signals db))
    (check-equal? (length sigs) 3)
    (check-equal? (ldf-signal-name (first sigs)) "MotorPos")
    (check-equal? (ldf-signal-size (first sigs)) 10)
    (check-equal? (ldf-signal-init (first sigs)) 0)
    (check-equal? (ldf-signal-publisher (first sigs)) "Motor")
    (check-equal? (ldf-signal-subscribers (first sigs)) '("CEM")))

  (test-case "frames in both block shapes"
    (define frames (ldf-db-frames db))
    (check-equal? (length frames) 3)
    ;; Multi-line block:
    (check-equal? (ldf-frame-name (first frames)) "MotorControl")
    (check-equal? (ldf-frame-id (first frames)) 1)
    (check-equal? (ldf-frame-publisher (first frames)) "CEM")
    (check-equal? (ldf-frame-size (first frames)) 3)
    (check-equal? (ldf-frame-signals (first frames)) '(("MotorControl" 0)))
    ;; Single-line blocks carry their signals too:
    (check-equal? (ldf-frame-signals (second frames)) '(("MotorPos" 0)))
    (check-equal? (ldf-frame-signals (third frames)) '(("SwitchState" 0))))

  (test-case "schedule tables"
    (define scheds (ldf-db-schedules db))
    (check-equal? (length scheds) 2)
    (check-equal? (ldf-schedule-name (first scheds)) "MotorScheduler")
    (check-equal? (ldf-schedule-entries (first scheds))
                  '(("MotorControl" 100) ("MotorPos" 100) ("SwitchState" 50)))
    ;; A single-line schedule table block works like the frames'.
    (check-equal? (ldf-schedule-entries (second scheds))
                  '(("MotorPos" 10))))

  (test-case "unread sections are counted, never silent"
    (check-equal? (hash-ref info 'skipped) 2)
    (check-true (regexp-match? #px"^Node_attributes"
                               (hash-ref info 'first-skipped))))

  (test-case "summary face"
    (define sum (ldf-summary db))
    (check-equal? (hash-ref sum 'protocol) "2.1")
    (check-equal? (hash-ref sum 'master) "CEM")
    (check-equal? (hash-ref sum 'signals) 3)
    (check-equal? (hash-ref sum 'frames) 3)
    (check-equal? (hash-ref sum 'schedules) 2))

  (test-case "empty-ish file answers defaults, not errors"
    (define-values (db2 _i2)
      (read-ldf-bytes (string->bytes/utf-8 "LIN_description_file;\n")))
    (check-equal? (ldf-db-speed db2) 19200)
    (check-false (ldf-db-master db2))
    (check-equal? (ldf-db-frames db2) '()))

  (test-case "LIN 1.3 protocol string survives the same subset"
    (define old
      #<<END
LIN_description_file;
LIN_protocol_version = "1.3";
LIN_speed = 9600;
Signals { A: 1, 0, P, S ; }
END
)
    (define-values (db3 _i3) (read-ldf-bytes (string->bytes/utf-8 old)))
    (check-equal? (ldf-db-protocol-version db3) "1.3")
    (check-equal? (ldf-db-speed db3) 9600)
    (check-equal? (length (ldf-db-signals db3)) 1)))
