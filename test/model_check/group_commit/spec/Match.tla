---- MODULE Match ----
EXTENDS base
Mask(rows) == (IF 1 \in rows THEN 1 ELSE 0) + (IF 2 \in rows THEN 2 ELSE 0) + (IF 3 \in rows THEN 4 ELSE 0)
RECURSIVE MembersInOrder(_)
MembersInOrder(q) == IF q = <<>> THEN 0 ELSE Head(q)*10^(Len(q)-1) + MembersInOrder(Tail(q))
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"submit","receive","release","observe","snapshot","check"} THEN 3 ELSE IF j = 4 THEN 2 ELSE 1)
    /\ t = 3 => e.credits = s'.submitted - s'.released
    /\ e.op \in {"submit","take","finish","publish","receive","release"} => e.sequence = j
    /\ e.op = "take" =>
        /\ e.counter = s'.finished
        /\ e.own_slots = (IF j = 4 THEN 1 ELSE MembersInOrder(s'.batch))
    /\ e.op = "finish" => (e.own_writes = s.finished /\ e.counter = s'.finished /\ e.accepted)
    /\ e.op = "receive" => (e.counter = s'.received /\ e.own_slots = s'.received /\ ~e.accepted)
    /\ e.op = "execute" => e.own_slots = MembersInOrder(s'.batch)
    /\ e.op \in {"stage","execute"} => e.writers = (IF s'.writer = "resolve" THEN 0 ELSE 2)
    /\ e.op \in {"stage","execute"} => e.counter = Mask(s'.rows \cup s'.staged)
    /\ e.op \in {"stage","execute","finish","publish","receive","release"} =>
        /\ ~e.write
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
    /\ e.op = "commit" => (e.counter = Mask(s'.rows \cup s'.staged) /\ e.autocommit = (s'.rc = OK))
    /\ e.op = "resolve" => e.own_slots = MembersInOrder(s'.batch)
    /\ e.op = "publish" => e.own_slots = 1
    /\ e.op = "release" => e.own_writes = s'.submitted - s'.released
    /\ e.op = "rollback" => (e.counter = Mask(s'.rows) /\ e.autocommit)
    /\ e.op = "resolve" => (e.counter = Len(s'.batch) /\ e.autocommit)
    /\ e.op \in {"observe","snapshot","check"} => e.counter = Mask(s'.rows)
    /\ e.op \in {"observe","snapshot"} => (e.rows_after = Cardinality(s'.rows) /\ e.writers = 1)
====
