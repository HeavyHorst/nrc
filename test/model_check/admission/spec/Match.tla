---- MODULE Match ----
EXTENDS base
RECURSIVE Mask(_)
Mask(rows) == IF rows = {} THEN 0 ELSE LET i == CHOOSE x \in rows : TRUE IN
              2^(i-1) + Mask(rows \ {i})
Matches(t,e,j) ==
    /\ t = (IF e.op \notin {"publish","write"} THEN 3 ELSE IF j \in W THEN 1 ELSE 2)
    /\ e.op = "write" => e.status = 0
    /\ t = 3 =>
        /\ e.autocommit = s'.closed
        /\ e.credits = s'.slots /\ e.bytes = s'.bytes
        /\ e.writers = s'.writers /\ e.writer_bytes = s'.wb
    /\ e.op \in {"attempt","publish","receive","release"} =>
        /\ e.key = <<"0","1","2","3","4","5","6">>[Keys[j]+1]
        /\ t = 3 =>
            /\ e.own_slots = s'.count[Keys[j]] /\ e.own_bytes = s'.cost[Keys[j]]
            /\ e.own_writes = s'.wc[Keys[j]]
    /\ e.op = "attempt" =>
        /\ e.accepted = (j \in s'.accepted) /\ e.status = s'.reason /\ e.write = (j \in W)
        /\ e.counter = Charge(j)
        /\ e.charge = (IF j \in s'.accepted THEN Charge(j) ELSE 0)
    /\ e.op \in {"publish","receive","release"} =>
        /\ e.more = More(j) /\ e.status = 0 /\ ~e.failed
    /\ e.op = "publish" => e.own_slots = 1
    /\ e.op = "receive" => (e.write = (j \in W) /\ e.counter = e.sequence - (IF More(j) THEN 1 ELSE 0))
    /\ e.op = "check" => e.counter = Mask(s'.accepted \cap W)
====
