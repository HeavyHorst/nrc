---- MODULE Match ----
EXTENDS base
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"receive","retry","release","observe","check","restart"} THEN 3 ELSE IF j = 3 THEN 2 ELSE 1)
    /\ e.op = "stage" => e.found = ~s.discarded /\ ~e.autocommit
    /\ e.op \in {"stage","flush"} => e.frames = Cardinality(s'.frames)
    /\ e.op = "flush" => e.txn_state = (IF s'.staged = 0 THEN 0 ELSE 2)
    /\ e.op \in {"stage","flush","result"} /\ e.frames = 1 =>
        /\ e.scope = j /\ e.audience = 0 /\ e.size = 2 /\ e.payload = 257 * j
    /\ e.op \in {"stage","reject","commit","rollback"} => e.counter = s'.rows + s'.staged
    /\ e.op \in {"reject","commit","rollback","flush"} =>
        /\ e.autocommit = (s'.staged = 0)
        /\ e.status = (IF e.op = "rollback" THEN (IF Mode = 10 THEN 23 ELSE 0)
                       ELSE IF j = 1 THEN FailureCode ELSE 0)
        /\ e.fault_code = (CASE e.op = "flush" -> 778
                            [] Mode = 9 /\ j = 1 /\ e.op = "commit" -> 1034
                            [] Mode = 10 /\ e.op = "rollback" -> 23
                            [] OTHER -> 0)
    /\ e.op = "discard" => ~e.found /\ e.status = 0
    /\ e.op = "restart" => e.status = 0 /\ s'.restarted
    /\ e.op \in {"snapshot","reread"} => e.counter = s'.snapshot
    /\ e.op \in {"observe","restart"} => e.counter = s'.rows /\ e.children = 0
    /\ e.op = "observe" => e.autocommit
    /\ e.op = "result" => e.found = ~(j = 1 /\ s.discarded) /\ e.autocommit = e.found
    /\ e.op \in {"result","receive"} =>
        /\ e.key = (IF j = 3 THEN "22" ELSE "11")
        /\ e.status = (IF j \in s'.failed THEN FailureCode ELSE 0)
        /\ e.frames = (IF j \in s'.frames THEN 1 ELSE 0)
        /\ ~e.more /\ ~e.failed
    /\ e.op \in {"retry","result","receive"} => e.sequence = (IF j = 3 THEN 1 ELSE j)
    /\ e.op = "receive" => e.counter = e.sequence
    /\ e.op \in {"retry","receive","release","check"} => e.credits = Cardinality(s'.pending)
    /\ e.op \in {"release","check"} =>
        /\ e.writers = Cardinality(s'.pending \cap {1,2})
        /\ e.counter = Cardinality({IF k = 3 THEN 22 ELSE 11 : k \in s'.pending})
    /\ e.op = "check" => e.bytes = 0 /\ e.writer_bytes = 0
====
