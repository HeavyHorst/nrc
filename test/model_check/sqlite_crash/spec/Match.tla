---- MODULE Match ----
EXTENDS base
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"receive","reopen"} THEN 3 ELSE IF e.op \in {"kill","wal","recover","check"} THEN 2 ELSE 1)
    /\ e.value = (CASE e.op \in {"stage","replay"} -> s'.pending
                   [] e.op = "header" -> 24
                   [] e.op = "sync" -> 1
                   [] e.op = "commit" -> 0
                   [] e.op = "publish" -> s'.queued
                   [] e.op = "receive" -> s'.received
                   [] e.op = "kill" -> 9
                   [] e.op = "wal" -> s.wal
                   [] OTHER -> s.rows)
    /\ e.op = "receive" => e.queue_empty = (s'.queued = 0)
    /\ e.op \in {"recover","check"} =>
        /\ e.receipts = s.receipt
        /\ e.history = s.history /\ e.floor = s.rows /\ e.history_floor = s.history
====
