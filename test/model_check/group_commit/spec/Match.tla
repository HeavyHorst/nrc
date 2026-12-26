---- MODULE Match ----
EXTENDS base
Mask(rows) == (IF 1 \in rows THEN 1 ELSE 0) + (IF 2 \in rows THEN 2 ELSE 0) + (IF 3 \in rows THEN 4 ELSE 0)
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"submit","receive","release","observe","snapshot","check"} THEN 3 ELSE IF j = 4 THEN 2 ELSE 1)
    /\ t = 3 => e.credits = s'.submitted - s'.released
    /\ e.op \in {"submit","take","finish","publish","receive","release"} => e.sequence = j
    /\ e.op = "receive" => e.counter = s'.received
    /\ e.op \in {"stage","execute"} => e.counter = Mask(s'.rows \cup s'.staged)
    /\ e.op \in {"stage","execute","finish","publish","receive","release"} =>
        /\ e.status = s'.status[j]
        /\ ~e.failed /\ ~e.more
        /\ e.frames = (IF j \in s'.frames THEN 1 ELSE 0)
        /\ e.frames = 1 =>
            /\ e.scope = j /\ e.audience = 1
            /\ e.size = 2 /\ e.payload = 160+j
        /\ e.found = (j = 4 /\ s'.found)
        /\ e.found => e.task_id = 1
    /\ e.op \in {"stage","execute"} => e.autocommit = (s'.writer = "resolve")
    /\ e.op \in {"finalize","commit","resolve"} => e.status = s'.rc
    /\ e.op = "rollback" => (e.counter = Mask(s'.rows) /\ e.autocommit)
    /\ e.op = "resolve" => (e.counter = Len(s'.batch) /\ e.autocommit)
    /\ e.op \in {"observe","snapshot","check"} => e.counter = Mask(s'.rows)
====
