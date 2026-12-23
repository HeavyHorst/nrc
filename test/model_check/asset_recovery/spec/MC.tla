---- MODULE MC ----
EXTENDS Naturals
VARIABLE s
Init == s \in {[phase |-> "lookup", keyed |-> k, crashes |-> 0,
               rows |-> 0, receipts |-> 0, history |-> 0, id |-> 0,
               hit |-> 0, recovered |-> 0, prior |-> 0] : k \in BOOLEAN}
Lookup == /\ s.phase = "lookup"
          /\ s' = [s EXCEPT !.phase = "pending", !.hit = s.receipts,
                   !.id = IF s.receipts = 0 THEN s.rows+1 ELSE s.receipts]
Commit == /\ s.phase = "pending"
          /\ s' = [s EXCEPT !.phase = "committed", !.rows = s.id,
                   !.history = @ + (1-s.hit), !.receipts = IF s.keyed THEN s.id ELSE 0]
Kill == /\ s.phase \in {"pending", "committed"} /\ s.crashes < 2
        /\ s' = [s EXCEPT !.phase = "lookup", !.crashes = @+1,
                 !.recovered = s.rows, !.prior = s.receipts, !.id = 0, !.hit = 0]
Receive == /\ s.phase = "committed" /\ s' = [s EXCEPT !.phase = "done"]
Next == Lookup \/ Commit \/ Kill \/ Receive \/ (s.phase = "done" /\ UNCHANGED s)
Atomic == s.rows = s.history /\ s.receipts = (IF s.keyed THEN s.rows ELSE 0)
Once == s.keyed => s.rows <= 1
Ack == s.phase = "done" => s.id = s.rows /\ s.id > 0 /\ s.hit = s.prior
NoHitAfterTwoCrashes == ~(s.crashes = 2 /\ s.phase = "done" /\ s.hit = 1)
====
