---- MODULE Match ----
EXTENDS base
Owner(op,j) == CASE op = "exit" -> j
                [] op = "check" -> 3
                [] op \in {"publish","claim","write"} -> IF Exec THEN 3 ELSE j
                [] OTHER -> IF Exec THEN 1 ELSE 3
Matches(t,e,j) ==
    /\ t = Owner(e.op,j)
    /\ e.op \in {"claim","clear"} => e.found = s.pending
    /\ e.op = "drain" => e.counter = s.fd
    /\ e.op = "partial" => (s'.list = {j} /\ e.found = (Mode = 3))
    /\ e.op = "scan" => e.found = (IF j = 0 THEN 2 \in s.list ELSE j \in s.q)
    /\ e.op = "closed" => e.found = s'.seenClosed
    /\ e.op = "decision" => e.found = s'.rescan
    /\ e.op \in {"poll","sample"} => e.found = (s.fd > 0)
    /\ e.op = "take" => j = 1
    /\ e.op = "check" => (e.credits = 0 /\ e.counter = (IF Exec THEN 1 ELSE IF Mode = 3 THEN 2 ELSE 3))
====
