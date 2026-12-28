---- MODULE Match ----
EXTENDS base
Owner(op,j) == CASE op = "exit" -> j
                [] op = "check" -> 3
                [] op \in {"publish","claim","write"} \/ (op = "sample" /\ j # 0) -> IF Exec THEN 3 ELSE j
                [] OTHER -> IF Exec THEN 1 ELSE 3
Matches(t,e,j) ==
    /\ t = Owner(e.op,j)
    /\ e.op = "publish" => (e.found = (j \in s'.q) /\
          IF Exec /\ j = 2 THEN e.counter = 0 /\ e.own_slots = 0
          ELSE e.counter = j /\ e.own_slots = Cardinality(s'.q \ s.q))
    /\ e.op \in {"claim","clear"} => e.found = s.pending
    /\ e.op = "write" => (e.found /\ s'.fd = s.fd + e.counter)
    /\ e.op = "drain" => e.counter = s.fd
    /\ e.op = "partial" => (s'.list = {j} /\ e.own_bytes = j /\ e.found = (Mode = 3)
                            /\ e.counter = (IF Mode = 3 THEN 1 ELSE 0)
                            /\ e.own_slots = (IF 1 \in s'.q THEN 1 ELSE 0) + (IF 2 \in s'.q THEN 2 ELSE 0))
    /\ e.op = "scan" => e.found = (IF j = 0 THEN 2 \in s.list ELSE j \in s.q)
    /\ e.op = "closed" => e.found = s'.seenClosed
    /\ e.op = "decision" => e.found = s'.rescan
    /\ e.op \in {"poll","sample"} => e.found = (s.fd > 0)
    /\ e.op = "poll" => (j = 0 /\ e.counter = (IF s'.awake THEN 1 ELSE 0))
    /\ e.op = "sample" => e.counter = s.fd
    /\ e.op = "take" => (j = 1 /\ e.counter = j /\ e.found = s'.taken /\ e.own_slots = 1)
    /\ e.op = "check" => (e.credits = 0 /\ e.counter = (IF Exec THEN 1 ELSE IF Mode = 3 THEN 2 ELSE 3))
====
