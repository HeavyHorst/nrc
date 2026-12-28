---- MODULE Match ----
EXTENDS base
Ring == IF Mode = 7 THEN 7 ELSE 41
Offset(j) == IF j = Peer(Hot) /\ s.spool = 3 THEN 3 ELSE 0
Matches(t,e,j) ==
    /\ t = (CASE e.op = "visit" -> Lane(j) [] e.op \in {"enqueue","receive","release","close","refuse"} -> 2+Port(j) [] OTHER -> 3)
    /\ Rolling /\ e.op \in {"enqueue","receive","release","close","refuse"} =>
        e.credits = Live(Port(j)) + Live(Port(j)+2) + (IF e.op = "enqueue" THEN 1 ELSE 0)
                    - (IF e.op = "release" THEN 1 ELSE 0)
    /\ e.op \in {"receive","release"} => e.sequence = 100*j + s.released[j]+1
    /\ e.op = "receive" => e.counter = s.released[j]+1
    /\ e.op = "release" => e.own_slots = Live(j)-1
    /\ e.op = "enqueue" =>
        /\ e.sequence = 100*j + s'.loaded[j]
        /\ e.own_slots = s'.loaded[j] % Ring
        /\ ~Rolling => e.credits = s'.loaded[j] + (IF j > 2 THEN Batch(j-2) ELSE 0)
    /\ e.op = "refuse" => (e.status = (IF Mode = 7 THEN 3 ELSE 1) /\ e.sequence = 100*j + s.loaded[j]+1)
    /\ e.op = "close" => (e.found = (j \in s'.closed) /\ s.q[j] = 3 /\ s.q[j+2] = 3 /\ e.credits = 6)
    /\ e.op = "start" => IF Rolling THEN (\A i \in Queues : s.q[i] = Window(i))
                          ELSE (s.loaded = s.q \/ (\A i \in Queues : s.loaded[i] = 0))
    /\ e.op = "refill" => (j = Peer(Hot) /\ s.spool = 3 /\ e.credits = Batch(j) /\ e.own_slots = s'.q[j])
    /\ e.op = "visit" =>
        /\ e.own_slots = (IF Rolling THEN (s.loaded[j]-s'.q[j]) % Ring ELSE s'.q[j])
        /\ e.counter = s.q[j] - s'.q[j]
        /\ e.sequence = (IF e.counter = 0 THEN 0 ELSE 100*j+(IF Rolling THEN s.loaded[j] ELSE Offset(j)+Batch(j))-s.q[j]+1)
        /\ e.frames = (IF j = Hot /\ s.spool \in {2,4} THEN s.spool ELSE 0)
        /\ e.more = (j = Hot /\ s'.spool # 0)
    /\ e.op = "return" =>
        /\ j = 100*Hot+1 /\ e.more = (s.spool = 1)
        /\ e.own_slots = s'.spool \div 2
        /\ e.credits = (IF s.spool = 1 THEN 2 ELSE 1)
        /\ \A i \in Queues \ {Hot} : s.q[i] = 0
    /\ e.op = "check" => (e.credits = 0 /\ e.counter = (IF Rolling THEN Total(1)+Total(2) ELSE Batch(1)+Batch(2)+(IF Stream THEN 3 ELSE 0)))
====
