---- MODULE Match ----
EXTENDS Scheduler
VARIABLE d, turn, sent
vars == <<x,d,turn,sent>>
B == INSTANCE Budget WITH Mode <- 0, s <- d
Last == 17
Target == 63+(Last-2)*(Mode+1)
Init == Boot /\ B!Init /\ turn = 1 /\ sent = 0
Due == turn \in 2..(Last-1) /\ (Mode = 1 \/ (turn % 2 = 0) = (x.phase = "pre"))
Submit(j) == /\ d.pc = "quiet" /\ x.phase \in {"pre","tick"} /\ Due /\ j = d.issued+1
             /\ d' = [d EXCEPT !.pc = "single", !.issued = j, !.credits = 1]
             /\ UNCHANGED x
Lane(j) == /\ Publish(B!Width(j))
           /\ IF d.pc = "initial" THEN x.phase = "tick" /\ B!Publish(j)
              ELSE /\ d.pc = "single" /\ j = d.issued
                   /\ d' = [d EXCEPT !.pc = "run", !.awake = TRUE, !.q[IF B!Writer(j) THEN 1 ELSE 2] = 1]
Boundary(op,j) ==
    /\ j = turn /\ j <= Last /\ op = x.phase /\ Drain
    /\ d.used = x.ready-x'.ready
    /\ IF d.used > 0 THEN B!Wave(d.wave+1)
       ELSE /\ (d.pc = "initial" /\ turn = 1 /\ op = "pre") \/ (d.pc = "quiet" /\ (op = "post" \/ ~Due))
            /\ UNCHANGED d
    /\ turn' = IF op = "post" THEN turn+1 ELSE turn
    /\ UNCHANGED sent
Socket(j) == /\ j = turn /\ j <= Last /\ Tick(IF j = Last THEN 0 ELSE 1024)
             /\ d.pc = "run" \/ (d.pc = "quiet" /\ ~Due)
             /\ sent' = sent+x'.batch-x.rx /\ UNCHANGED <<d,turn>>
Done == d.pc = "done" /\ turn = Last+1 /\ x.carry = 0 /\ sent = 16384 /\ d.released = Target
Step(op,j) == CASE op \in {"pre","post"} -> Boundary(op,j)
                [] op = "tick" -> Socket(j)
                [] OTHER -> /\ UNCHANGED <<turn,sent>>
                            /\ CASE op = "publish" -> Lane(j)
                                 [] op = "submit" -> Submit(j)
                                 [] op = "release" -> /\ d.pc = "callback" /\ j = d.released+1
                                                       /\ d' = [d EXCEPT !.pc = "run", !.released = j, !.credits = @-1, !.used = @+1]
                                                       /\ UNCHANGED x
                                 [] op = "take" -> x.phase # "tick" /\ B!Take(j) /\ UNCHANGED x
                                 [] op = "fill" -> B!Fill /\ UNCHANGED x
                                 [] op = "check" -> turn = Last+1 /\ B!Check /\ UNCHANGED x
Matches(t,e,j) == CASE e.op = "tick" -> /\ t = 3 /\ e.credits = d.credits /\ e.counter = sent' /\ e.frames = 1
                                         /\ e.batch = x'.batch /\ e.tx = x'.carry /\ e.rx = x'.rx
                                         /\ e.own_slots = x'.carry /\ e.own_writes = x'.oldLeft
                                         /\ e.found = (x.ready > 0) /\ ~e.more
                    [] e.op \in {"pre","post"} -> /\ t = 3 /\ B!Rearmed(e)
                                                   /\ e.writer_depth + e.reader_depth + e.frames = x'.ready
                                                   /\ e.found = (x'.ready > 0)
                    [] e.op = "publish" -> B!Matches(t,e,j) /\ e.rows_after - e.rows_before = x'.ready - x.ready
                    [] e.op = "check" -> t = 3 /\ e.credits = 0 /\ e.bytes = 0 /\ e.writers = 0
                    [] e.op = "submit" -> t = 3 /\ e.credits = 1 /\ e.write = B!Writer(j)
                    [] OTHER -> B!Matches(t,e,j)
====
