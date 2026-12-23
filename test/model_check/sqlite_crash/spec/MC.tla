---- MODULE MC ----
EXTENDS base
Next == (\E op \in {"stage","replay","header","sync","commit","publish","receive","kill","wal","recover","reopen","check"} : Step(op,s.generation))
        \/ (Done /\ UNCHANGED vars)
Atomic == s.history = s.rows /\ s.receipt = (IF Keyed THEN s.rows ELSE 0)
Acknowledged == s.received <= s.returned /\ s.queued <= s.returned /\ s.returned <= s.rows
Recovered == s.phase = "recovered" => s.queued = 0 /\ s.pending = 0 /\ s.rows = (IF Mode < 2 THEN 0 ELSE 1)
Finished == Done => s.received = s.rows /\ s.rows \in 1..2
AtMostOnce == s.rows <= 1
====
