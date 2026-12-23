---- MODULE Match ----
EXTENDS base, Json, IOUtils
\* A writer still computing after the reader's first count cannot have
\* committed before the reader acquired its snapshot.
WriterEvents == ndJsonDeserialize(IOEnv.JSON)[1]
PossibleCommits(e) == Cardinality({i \in DOMAIN WriterEvents :
    WriterEvents[i].op = "execute" /\ WriterEvents[i].sql_stop <= e.sql_start})
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"take","execute","store","finish","publish"} THEN Lane(j) ELSE 3)
    /\ e.op \notin {"empty","miss"} => (e.sequence = seq'[j] /\ e.key = WireKey(j))
    /\ e.op = "execute" =>
        /\ e.status = 0 /\ e.rows_before = Rows' /\ e.rows_after = Rows'
        /\ t = 2 => Rows' <= PossibleCommits(e)
    /\ e.op = "finish" => e.counter = finished'[Key(j)]
    /\ e.op \in {"publish","pop","receive","release"} => (e.more = (Spool(j) /\ chunk' = 1) /\ e.failed = (j = 1 /\ failed'))
    /\ t = 3 => e.credits = credits'
    /\ e.op = "receive" => e.counter = received'[Key(j)]
====
