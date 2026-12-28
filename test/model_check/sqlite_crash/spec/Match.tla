---- MODULE Match ----
EXTENDS base
Matches(t,e,j) ==
    /\ t = (IF e.op \in {"receive","reopen"} THEN 3 ELSE IF e.op \in {"kill","wal","recover","check"} THEN 2 ELSE 1)
    /\ e.value = (CASE e.op \in {"stage","replay"} -> s'.pending
                   [] e.op = "header" -> 32 + 24 * s'.wal
                   [] e.op = "sync" -> s'.rows
                   [] e.op = "commit" -> 0
                   [] e.op = "publish" -> s'.queued
                   [] e.op = "receive" -> s'.received
                   [] e.op = "kill" -> 9
                   [] e.op = "wal" -> s.wal
                   [] OTHER -> s.rows)
    /\ e.op = "receive" => e.queue_empty = (s'.queued = 0)
    /\ e.op = "commit" => e.returned = s'.returned /\ e.autocommit
    /\ e.op = "sync" => e.marker = (IF s'.wal = 2 THEN 1 ELSE 0)
    /\ e.op = "kill" => e.unlocked = (s'.phase = "dead")
    /\ e.op = "reopen" => e.retry = (s'.phase = "ready")
    /\ e.op \in {"sync","recover","reopen","check"} =>
        /\ e.receipts = s'.receipt /\ e.history = s'.history
    /\ e.op \in {"sync","recover","check"} =>
        /\ e.floor = s'.rows /\ e.history_floor = s'.history
====
