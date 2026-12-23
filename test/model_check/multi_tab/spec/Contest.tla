---- MODULE Contest ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
\* Both composers captured the same predecessor before either acquired the lock.
Init == s = [slot |-> 0, expected |-> 0, seen |-> {}, sent |-> {}, event |-> 0, round |-> 0]
Save(t) == /\ t \notin s.seen
           /\ LET ok == s.slot = s.expected IN
              s' = [s EXCEPT !.seen = @ \cup {t}, !.sent = IF ok THEN @ \cup {t} ELSE @,
                     !.slot = IF ok THEN 2*s.round+t ELSE @, !.event = IF ok THEN t ELSE 10+t]
Reopen == /\ s.seen = {1,2} /\ s.round = 0
          /\ s' = [s EXCEPT !.expected = s.slot, !.round = 1, !.seen = {}, !.sent = {}, !.event = 0]
Action == Reopen \/ (\E t \in 1..2 : Save(t))
Next == Action \/ UNCHANGED s
Single == Cardinality(s.sent) <= 1
Done == s.round = 1 /\ s.seen = {1,2} /\ s.slot = 3 /\ s.sent = {1}
====
