---- MODULE Match ----
EXTENDS Naturals, Sequences
CONSTANT Mode
VARIABLE d, l
vars == <<d,l>>
Workload == <<0,0,0,2,3>>[Mode+1]
B == INSTANCE Budget WITH Mode <- Workload, s <- d
Sends == IF Mode = 4 THEN 1024 ELSE 0
Receive == IF Mode \in {1,2,4} THEN 1 ELSE 0
Rounds == IF Mode = 4 THEN 2 ELSE 1
Init == /\ B!Init
        /\ l = [phase |-> "pre", turn |-> 1, fd |-> FALSE, pending |-> FALSE,
                 sent |-> 0, received |-> 0, batch |-> 0]
\* Initial producers run at the fixture gate. A ring-only wake can race
\* database publication on either side of tick return.
Open == CASE Mode = 3 -> l.phase = "pre"
          [] Mode = 2 -> l.phase \in {"polled","post"}
          [] OTHER -> l.phase = "tick"
Stable == d.pc # "initial" \/ (~Open /\ B!Ready = 0)
Database(op,j) ==
    /\ CASE op = "fill" -> l.phase = "pre"
         [] op = "publish" -> IF d.pc = "initial" THEN Open ELSE l.phase \in {"pre","post"}
         [] op = "check" -> l.phase = "end"
         [] OTHER -> l.phase \in {"pre","post"}
    /\ B!Step(op,j)
    /\ l' = [l EXCEPT !.fd = IF op = "publish" THEN TRUE ELSE @]
Boundary(op,j) ==
    /\ l.phase = op /\ j = l.turn /\ Stable /\ d.pc # "new"
    /\ IF d.used > 0 THEN B!Wave(d.wave+1)
       ELSE d.pc = "initial" /\ UNCHANGED d
    /\ l' = [l EXCEPT !.fd = d'.awake,
             !.phase = IF op = "pre" THEN "tick" ELSE IF j = Rounds THEN "end" ELSE "pre",
             !.turn = IF op = "post" THEN @+1 ELSE @,
             !.pending = (op = "pre" /\ Mode = 1)]
\* A queued callback batch bypasses ppoll. Otherwise ppoll reads both
\* external counters, leaving the DB list itself for the post-tick drain.
Backlog == l.sent < Sends
Poll(j) == /\ l.phase = "tick" /\ Stable /\ j = l.turn /\ ~Backlog
           /\ l.fd \/ l.pending \/ l.received < Receive
           /\ UNCHANGED d
           /\ l' = [l EXCEPT !.phase = "polled", !.fd = FALSE, !.pending = FALSE]
Tick(j) == /\ j = l.turn
           /\ (l.phase = "tick" /\ Backlog /\ Stable) \/ (l.phase = "polled" /\ (d.pc # "initial" \/ B!Ready = 0))
           /\ UNCHANGED d
           /\ LET rx == Receive-l.received
                  tx == IF Sends-l.sent > 1024-rx THEN 1024-rx ELSE Sends-l.sent
              IN l' = [l EXCEPT !.phase = "post", !.received = @+rx, !.sent = @+tx, !.batch = rx+tx]
Done == B!Done /\ l.phase = "end"
Step(op,j) == CASE op = "poll" -> Poll(j) [] op = "tick" -> Tick(j)
               [] op \in {"pre","post"} -> Boundary(op,j) [] OTHER -> Database(op,j)
Matches(t,e,j) ==
    IF e.op \in {"pre","post","poll","tick"} THEN
       /\ t = 3 /\ e.credits = d'.credits
       /\ CASE e.op = "poll" -> e.found = l.fd /\ e.more = l.pending /\ e.write = (l.received < Receive)
                                /\ e.db_ready = l'.fd /\ e.pending_ready = l'.pending
            [] e.op = "tick" -> /\ e.counter = l'.sent /\ e.frames = l'.received
                                /\ e.batch = l'.batch /\ e.tx = Sends-l'.sent /\ e.rx = Receive-l'.received
                                /\ e.own_slots = Sends+Receive-l'.sent-l'.received
                                /\ e.found = l'.fd /\ e.more = l'.pending
            [] OTHER -> B!Rearmed(e) /\ e.found = l'.fd /\ e.pending_ready = l'.pending
    ELSE B!Matches(t,e,j)
====
