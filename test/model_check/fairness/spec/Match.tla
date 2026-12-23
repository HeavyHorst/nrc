---- MODULE Match ----
EXTENDS base
Offset(j) == IF j = Peer(Hot) /\ s.spool = 3 THEN 3 ELSE 0
Matches(t,e,j) ==
    /\ t = (IF e.op = "visit" THEN Lane(j) ELSE 3)
    /\ e.op = "refill" => (j = Peer(Hot) /\ s.spool = 3 /\ e.credits = Batch(j))
    /\ e.op = "visit" =>
        /\ e.counter = s.q[j] - s'.q[j]
        /\ e.sequence = (IF e.counter = 0 THEN 0 ELSE 100*j+Offset(j)+Batch(j)-s.q[j]+1)
        /\ e.frames = (IF j = Hot /\ s.spool \in {2,4} THEN s.spool ELSE 0)
        /\ e.more = (j = Hot /\ s'.spool # 0)
    /\ e.op = "return" =>
        /\ j = 100*Hot+1 /\ e.more = (s.spool = 1)
        /\ e.credits = (IF s.spool = 1 THEN 2 ELSE 1)
        /\ \A i \in Queues \ {Hot} : s.q[i] = 0
    /\ e.op = "check" => (e.credits = 0 /\ e.counter = Batch(1)+Batch(2)+(IF Stream THEN 3 ELSE 0))
====
