---- MODULE Match ----
EXTENDS base, Json, IOUtils
\* A writer still computing after the reader's first count cannot have
\* committed before the reader acquired its snapshot.
WriterEvents == ndJsonDeserialize(IOEnv.JSON)[1]
PossibleCommits(e) == Cardinality({i \in DOMAIN WriterEvents :
    WriterEvents[i].op = "execute" /\ WriterEvents[i].sql_stop <= e.sql_start})
RECURSIVE PendingIDs(_)
PendingIDs(q) == IF q = <<>> THEN 0 ELSE Head(q)*10^(Len(q)-1) + PendingIDs(Tail(q))
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"take","execute","store","finish","publish"} THEN Lane(j) ELSE 3)
    /\ e.op \notin {"empty","miss"} => (e.sequence = seq'[j] /\ e.key = WireKey(j))
    /\ e.op = "execute" =>
        /\ e.status = 0 /\ e.rows_before = Rows' /\ e.rows_after = Rows'
        /\ t = 2 => Rows' <= PossibleCommits(e)
    /\ e.op = "store" =>
        /\ e.own_writes = finished[Key(j)] /\ e.counter = finished'[Key(j)]
        /\ e.accepted
    /\ e.op = "finish" => e.counter = finished'[Key(j)]
    /\ e.op \in {"publish","pop"} => e.own_slots = 1
    /\ e.op \in {"pop","miss","receive"} => e.own_bytes = PendingIDs(pending')
    /\ e.op = "empty" => e.found = (queues'[j] # <<>>)
    /\ e.op = "miss" => e.found = (\E i \in DOMAIN pending' : Lane(pending'[i]) = 1)
    /\ e.op \in {"publish","pop","receive","release"} => (e.more = (Spool(j) /\ chunk' = 1) /\ e.failed = (j = 1 /\ failed'))
    /\ t = 3 => e.credits = credits'
    /\ e.op = "receive" => e.counter = received'[Key(j)]
====
