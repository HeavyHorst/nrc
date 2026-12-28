---- MODULE Match ----
EXTENDS base
Queues(e) == /\ e.writer_depth = s'.q[1] /\ e.reader_depth = s'.q[2]
             /\ e.frames = s'.list
Rearmed(e) == /\ Queues(e) /\ e.counter = s.used /\ e.credits = s'.credits
              /\ e.accepted = s'.awake /\ e.found = s'.awake
              /\ e.write = (s'.q[1] > 0) /\ e.more = (s'.q[2] > 0)
Matches(t,e,j) ==
    /\ IF e.op = "publish" THEN
          /\ t = (IF Writer(j) THEN 1 ELSE 2) /\ e.counter = Width(j)
          /\ e.rows_before = s.q[t] /\ e.rows_after = s'.q[t]
          /\ e.accepted = s'.awake
       ELSE t = 3 /\ e.credits = s'.credits
    /\ e.op = "fill" => (e.writers = 48 /\ e.frames = 15 /\ 15*1048576 < e.bytes /\ e.bytes <= 16*1048576)
    /\ e.op \in {"take","refill"} => e.write = Writer(j)
    /\ e.op \in {"take","release"} => (e.status = 0 /\ ~e.failed /\ ~e.more)
    /\ e.op = "take" => Queues(e)
    /\ e.op = "release" => (e.counter = s'.credits /\ e.own_slots = s'.used)
    /\ e.op = "wave" => Rearmed(e)
    /\ e.op = "check" => (s.released = Target /\ e.credits = 0 /\ e.bytes = 0 /\ e.writers = 0)
====
