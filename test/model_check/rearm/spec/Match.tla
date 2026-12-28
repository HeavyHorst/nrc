---- MODULE Match ----
EXTENDS base
Pending(a) == CASE Len(a.list) = 0 -> 0
                [] Len(a.list) = 1 -> a.ids[Head(a.list)]
                [] Len(a.list) = 2 -> 16*a.ids[Head(a.list)] + a.ids[a.list[2]]
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"publish","claim","write"} \/ (e.op = "sample" /\ j # 0) THEN j ELSE 3)
    /\ e.op = "publish" => (e.found = (j \in s'.q) /\ e.counter = s.ids[j] /\ e.own_slots = Cardinality(s'.q \ s.q))
    /\ e.op \in {"claim","clear"} => e.found = s.pending
    /\ e.op = "write" => (e.found /\ s'.fd = s.fd + e.counter)
    /\ e.op = "drain" => e.counter = s.fd
    /\ e.op = "scan" => e.found = Ready(j)
    /\ e.op \in {"poll","sample"} => e.found = (s.fd > 0)
    /\ e.op = "poll" => (j = 0 /\ e.counter = (IF s.fd > 0 THEN 1 ELSE 0))
    /\ e.op = "sample" => e.counter = s.fd
    /\ e.op \in {"pop","deliver","join"} => e.own_bytes = Pending(s')
    /\ e.op = "pop" => (e.found = (j \in s.q) /\ e.counter = (IF e.found THEN s.ids[j] ELSE 0)
                       /\ e.own_slots = Cardinality(s.q \ s'.q))
    /\ e.op = "deliver" => (e.counter = (IF j = 0 THEN 0 ELSE s.ids[j])
                           /\ e.writers = (IF 1 \in s'.active THEN 1 ELSE 0))
    /\ e.op = "join" => (e.own_slots = (IF s'.joined THEN Cardinality(Lanes) ELSE 0) /\ e.bytes = 0)
    /\ e.op = "refill" => e.counter = s'.ids[j]
    /\ e.op \in {"deliver","refill","join","check"} => e.credits = Cardinality(s'.active)
    /\ e.op = "check" => (s.ids = <<11,12>> /\ s.fd = 0 /\ ~s.pending)
====
