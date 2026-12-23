---- MODULE Match ----
EXTENDS base
Mask(rows) == (IF 1 \in rows THEN 1 ELSE 0) + (IF 2 \in rows THEN 2 ELSE 0)
            + (IF 3 \in rows THEN 4 ELSE 0) + (IF 4 \in rows THEN 8 ELSE 0)
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"submit","receive","release","check"} THEN 3 ELSE Lane(j))
    /\ t = 3 => e.credits = s'.credits
    /\ e.op \in {"submit","take","finish","publish","receive","release"} =>
        /\ e.sequence = SeqNo(j) /\ e.key = <<"1","2","3","4294967299">>[Key(j)]
    /\ e.op = "receive" => e.counter = s'.received[Key(j)]
    /\ e.op \in {"snapshot","reread"} => e.counter = s'.samples[Len(s'.samples)]
    /\ e.op \in {"stage","execute"} => (e.counter = Mask(s'.rows \cup s'.staged) /\ ~e.autocommit)
    /\ e.op \in {"stage","execute","finish","publish","receive","release"} =>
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
    /\ e.op = "rollback" => (e.counter = Mask(s'.rows) /\ e.autocommit)
    /\ e.op = "resolve" => (e.counter = Len(s'.batch) /\ e.autocommit)
    /\ e.op = "check" => e.counter = Mask(s'.rows)
====
