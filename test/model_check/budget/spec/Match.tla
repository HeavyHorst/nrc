---- MODULE Match ----
EXTENDS base
Matches(t,e,j) ==
    /\ IF e.op = "publish" THEN t = (IF Writer(j) THEN 1 ELSE 2) /\ e.counter = Width(j)
       ELSE t = 3 /\ e.credits = s'.credits
    /\ e.op = "fill" => (e.writers = 48 /\ e.frames = 15 /\ 15*1048576 < e.bytes /\ e.bytes <= 16*1048576)
    /\ e.op \in {"take","refill"} => e.write = Writer(j)
    /\ e.op \in {"take","release"} => (e.status = 0 /\ ~e.failed /\ ~e.more)
    /\ e.op = "release" => e.counter = s'.credits
    /\ e.op = "wave" =>
        /\ e.counter = s.used /\ e.frames = s.list /\ e.found = s'.awake
        /\ e.write = (s.q[1] > 0) /\ e.more = (s.q[2] > 0)
    /\ e.op = "check" => (s.released = Target /\ e.credits = 0 /\ e.bytes = 0 /\ e.writers = 0)
====
