---- MODULE Match ----
EXTENDS base
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"publish","claim","write"} THEN j ELSE 3)
    /\ e.op = "publish" => (e.found /\ e.counter = s.ids[j])
    /\ e.op \in {"claim","clear"} => e.found = s.pending
    /\ e.op = "drain" => e.counter = s.fd
    /\ e.op = "scan" => e.found = Ready(j)
    /\ e.op \in {"poll","sample"} => e.found = (s.fd > 0)
    /\ e.op = "pop" => (e.found = (j \in s.q) /\ e.counter = (IF e.found THEN s.ids[j] ELSE 0))
    /\ e.op = "deliver" => e.counter = (IF j = 0 THEN 0 ELSE s.ids[j])
    /\ e.op = "refill" => e.counter = s'.ids[j]
    /\ e.op \in {"deliver","refill","join","check"} => e.credits = Cardinality(s'.active)
    /\ e.op = "check" => (s.ids = <<11,12>> /\ s.fd = 0 /\ ~s.pending)
====
