---- MODULE Match ----
EXTENDS base
Mask(rows) == (IF 1 \in rows THEN 1 ELSE 0) + (IF 2 \in rows THEN 2 ELSE 0)
            + (IF 3 \in rows THEN 4 ELSE 0) + (IF 4 \in rows THEN 8 ELSE 0)
RECURSIVE MembersInOrder(_)
MembersInOrder(q) == IF q = <<>> THEN 0 ELSE Head(q)*10^(Len(q)-1) + MembersInOrder(Tail(q))
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"submit","receive","release","check"} THEN 3 ELSE Lane(j))
    /\ t = 3 => e.credits = s'.credits
    /\ e.op \in {"submit","take","finish","publish","receive","release"} =>
        /\ e.sequence = SeqNo(j) /\ e.key = <<"1","2","3","4294967299">>[Key(j)]
    /\ e.op = "take" =>
        /\ e.counter = s'.finished[Key(j)]
        /\ e.own_slots = (IF Lane(j) = 2 THEN Cardinality(s'.reads) ELSE MembersInOrder(s'.batch))
    /\ e.op = "finish" =>
        /\ e.own_writes = s.finished[Key(j)] /\ e.counter = s'.finished[Key(j)] /\ e.accepted
    /\ e.op = "receive" =>
        /\ e.counter = s'.received[Key(j)] /\ ~e.accepted
        /\ e.own_slots = Len(s'.delivered) + (IF Mode = 2 /\ (3 \in s'.held \/ s'.spool \in {"returned","closed"} \/ s'.chunk = 2) THEN 1 ELSE 0)
    /\ e.op = "execute" => e.own_slots = MembersInOrder(s'.batch)
    /\ e.op \in {"stage","execute"} => e.writers = 2
    /\ e.op \in {"snapshot","reread"} => e.counter = s'.samples[Len(s'.samples)]
    /\ e.op \in {"stage","execute"} => (e.counter = Mask(s'.rows \cup s'.staged) /\ ~e.autocommit)
    /\ e.op \in {"stage","execute","finish","publish","receive","release"} =>
        \* Terminal Finish precedes free_completion and physical spool closure.
        /\ e.write = (j = 3 /\ s'.spool # "none")
        /\ e.status = (IF j \in s'.errors THEN 19 ELSE 0)
        /\ e.frames = (IF j \in s'.frames THEN 1 ELSE 0)
        /\ e.frames = 1 =>
            LET id == IF j = 3 /\ s'.chunk = 2 THEN 33 ELSE j IN
            /\ e.scope = id /\ e.audience = 1
            /\ e.size = 700 /\ e.payload = 160+id
        /\ e.found = (j \in s'.found) /\ ~e.failed
        /\ e.found => e.task_id = j-4
        /\ e.more = (j = 3 /\ s'.spool \in {"prepared","live","returned"} /\ s'.chunk = 1)
    /\ e.op \in {"finalize","commit","resolve"} => e.status = s'.rc
    /\ e.op = "commit" => (e.counter = Mask(s'.rows \cup s'.staged) /\ e.autocommit = (s'.rc = 0))
    /\ e.op = "resolve" => e.own_slots = MembersInOrder(s'.groups[Len(s'.groups)])
    /\ e.op = "publish" => e.own_slots = 1
    /\ e.op = "release" =>
        /\ e.own_writes = Cardinality({k \in Jobs \ s'.released : Key(k) = Key(j)})
        /\ e.own_slots = (IF Mode # 2 THEN 0 ELSE IF 3 \in s'.released THEN 2
                          ELSE IF s'.chunk = 2 \/ s'.spool = "returned" THEN 1 ELSE 0)
    /\ e.op = "rollback" => (e.counter = Mask(s'.rows) /\ e.autocommit)
    /\ e.op = "resolve" => (e.counter = Len(s'.batch) /\ e.autocommit)
    /\ e.op = "check" => e.counter = Mask(s'.rows)
====
