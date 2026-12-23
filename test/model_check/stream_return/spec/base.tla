---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
Jobs == IF Mode = 5 THEN {1} ELSE {1,2}
Init == s = [phase |-> [j \in Jobs |-> "new"], chunk |-> 1, pending |-> {}, credits |-> 0,
             live |-> {1,2}, stopping |-> FALSE, detached |-> FALSE, exits |-> {}, joined |-> FALSE,
             calls |-> 0, releases |-> 0, pops |-> 0, replies |-> 0, events |-> 0]
Ready == \A j \in Jobs : s.phase[j] # "new"
Between == Ready /\ ~s.detached /\ (\A j \in Jobs : s.phase[j] \notin {"received","held"})
More(j) == j = 1 /\ s.chunk < 3
Recipient(j) == ~s.stopping /\ j \in s.live
Bit(b) == IF b THEN 1 ELSE 0

Submit(j) == /\ j \in Jobs /\ s.phase[j] = "new" /\ (j = 1 \/ s.phase[1] # "new")
             /\ s' = [s EXCEPT !.phase[j] = "queued", !.pending = @ \cup {j}, !.credits = @+1]
Disconnect(j) == /\ Between /\ j \in s.live /\ s' = [s EXCEPT !.live = @ \ {j}]
Stop == /\ Between /\ ~s.stopping /\ s' = [s EXCEPT !.stopping = TRUE]

\* executor_linux.odin:675-716. One writer; the stream holds even an unrelated key.
Take(j) == /\ 1 \notin s.exits /\ s.phase[j] = "queued"
           /\ (j = 1 \/ s.phase[1] = "done")
           /\ s' = [s EXCEPT !.phase[j] = "running"]
Publish(j) == /\ 1 \notin s.exits /\ s.phase[j] = "running"
              /\ s' = [s EXCEPT !.phase[j] = "posted"]
\* worker_db.odin:103-159. The callback borrows the job, never the send queue.
Receive(j) == /\ Between /\ s.phase[j] = "posted" /\ s' = [s EXCEPT !.phase[j] = "received"]
Callback(j) == /\ s.phase[j] = "received" /\ j \in s.pending
               /\ s' = [s EXCEPT !.phase[j] = "held", !.calls = @+Bit(j=1),
                    !.replies = @+Bit(j=1 /\ Recipient(j)), !.events = @+Bit(j=1 /\ 2 \in s.live)]
Release(j) == /\ ~s.detached /\ s.phase[j] = "held"
              /\ s' = [s EXCEPT !.phase[j] = IF j = 1 THEN "returned" ELSE "done",
                   !.pending = IF More(j) THEN @ ELSE @ \ {j}, !.credits = @-Bit(~More(j)),
                   !.releases = @+Bit(j=1)]
Consume == /\ 1 \notin s.exits /\ s.phase[1] = "returned"
           /\ s' = [s EXCEPT !.phase[1] = IF More(1) THEN "running" ELSE "cleanup",
                         !.chunk = @+Bit(More(1)), !.pops = @+1]
Dispose == /\ 1 \notin s.exits /\ s.phase[1] = "cleanup" /\ s' = [s EXCEPT !.phase[1] = "done"]

\* Worker shutdown waits for callbacks. Lane exit waits for its own spools.
Detach == /\ Between /\ s.stopping /\ s.live = {} /\ s.pending = {}
          /\ s' = [s EXCEPT !.detached = TRUE]
Exit(l) == /\ s.stopping /\ l \notin s.exits
           /\ l = 1 => (s.phase[1] = "done" /\ (\A j \in Jobs : s.phase[j] \in {"posted","received","held","done"}))
           /\ s' = [s EXCEPT !.exits = @ \cup {l}]
Join == /\ ~s.joined /\ s.detached /\ s.exits = {1,2} /\ s' = [s EXCEPT !.joined = TRUE]
Done == s.joined /\ s.credits = 0 /\ (\A j \in Jobs : s.phase[j] = "done")
Step(op,j) == CASE op = "submit" -> Submit(j) [] op = "take" -> Take(j) [] op = "publish" -> Publish(j)
               [] op = "receive" -> Receive(j) [] op = "callback" -> Callback(j) [] op = "release" -> Release(j)
               [] op = "consume" -> Consume [] op = "dispose" -> Dispose
               [] op = "disconnect" -> Disconnect(j) [] op = "stop" -> Stop [] op = "detach" -> Detach
               [] op = "exit" -> Exit(j) [] op = "join" -> Join
====
