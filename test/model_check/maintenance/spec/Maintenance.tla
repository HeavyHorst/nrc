---- MODULE Maintenance ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
Zero == <<0,0,0>>
Init == s=[pc |-> "start", run |-> 0, size |-> Zero, stale |-> Zero,
           cursor |-> Zero, next |-> 1, budget |-> 8, tick |-> 1, jobs |-> 0,
           graphs |-> 0, index |-> 1, round |-> 0, event |-> <<>>]
Move(pc,e) == [s EXCEPT !.pc=pc, !.event=e]
Rotation == s.run=4
Choose == /\ s.pc="start"
          /\ \E r \in 1..4, a,b,c \in {193,257,321}:
               /\ Cardinality({a,b,c})=3
               /\ s'=[Move("seed",<<0,r>>) EXCEPT !.run=r,
                       !.size=IF r=4 THEN <<a,b,c>> ELSE <<65,0,0>>]
View(i) == <<1,i-1,s.stale[i],s.graphs>>
Audit == /\ s.pc \in {"seed","finish"}
         /\ LET last == ~Rotation \/ s.index=3
                next == IF ~last THEN s.pc ELSE IF s.pc="finish" THEN "done"
                        ELSE IF Rotation THEN "scan" ELSE "queue"
            IN s'=[Move(next,View(s.index)) EXCEPT !.index=IF last THEN 1 ELSE @+1]
Queue == /\ s.pc="queue"
         /\ s'=[Move(IF s.index=3 THEN "before" ELSE "queue",<<4,s.index-1>>)
                 EXCEPT !.index=IF @=3 THEN 1 ELSE @+1]
Gate == /\ s.pc="before" /\ s'=Move("uncommitted",<<5,0>>)
Inspect == /\ s.pc \in {"uncommitted","committed","reopen","drained","retried"}
           /\ LET next == CASE s.pc="uncommitted" -> IF s.run=2 THEN "kill" ELSE "commit"
                            [] s.pc="committed" -> IF s.run=3 THEN "kill" ELSE "ack"
                            [] s.pc="reopen" -> "scan"
                            [] OTHER -> "retry"
              IN s'=[Move(next,View(1)) EXCEPT !.round=IF next="retry" THEN @+1 ELSE @]
Commit == /\ s.pc="commit"
          /\ s'=[Move("committed",<<5,1>>) EXCEPT !.stale[1]=64, !.graphs=2]
Kill == /\ s.pc="kill"
        /\ s'=[Move("reopen",<<6>>) EXCEPT !.cursor=Zero]
Reply == /\ s.pc \in {"ack","retry"}
         /\ LET next == IF s.index=1 THEN s.pc ELSE CASE s.round=0 -> "scan"
                                                      [] s.round=1 -> "retried" [] OTHER -> "finish"
                cid == (IF s.round=2 THEN 200 ELSE 100)+s.index
            IN s'=[Move(next,<<3,s.index-1,cid,s.index>>) EXCEPT !.index=3-@,
                    !.graphs=IF s.index>@ THEN @+1 ELSE @]

\* A committed page has not necessarily published its cursor. After a kill
\* the next query starts at zero and skips rows already marked stale.
Pending == {i \in 1..3: s.stale[i]<s.size[i]}
Distance(i) == (i+3-s.next)%3
Scan == /\ s.pc="scan"
        /\ \E i \in Pending:
             /\ (\A j \in Pending: Distance(i)<=Distance(j))
             /\ LET start == s.cursor[i]
                    limit == s.size[i]
                    offset == IF s.run=1 THEN start ELSE s.stale[i]
                    more == offset+64<limit
                    stop == IF more THEN offset+64 ELSE limit
                    tick == IF s.budget=0 THEN s.tick+1 ELSE s.tick
                    left == IF s.budget=0 THEN 7 ELSE s.budget-1
                    next == IF more \/ Pending#{i} THEN "scan" ELSE IF Rotation THEN "finish" ELSE "drained"
                    e == <<2,i-1,start,IF start=0 THEN 0 ELSE limit,IF more THEN stop ELSE 0,
                           IF more THEN limit ELSE 0,tick,left>>
                IN s'=[Move(next,e) EXCEPT !.stale[i]=stop, !.cursor[i]=IF more THEN stop ELSE 0,
                       !.tick=tick, !.budget=left, !.jobs=@+1, !.next=(i%3)+1]
Done == s.pc="done"
Step == Choose \/ Audit \/ Queue \/ Gate \/ Inspect \/ Commit \/ Kill \/ Reply \/ Scan
Next == Step \/ (Done /\ UNCHANGED s)
Atomic == s.pc \in {"committed","reopen"} =>
          IF s.run=2 THEN s.graphs=0 /\ s.stale=Zero ELSE s.graphs=2 /\ s.stale[1]=64
Budget == s.jobs+ s.budget=8*s.tick /\ s.budget<=8
RotationBound == Rotation /\ s.jobs \in {3,6,9} => (\A i \in 1..3: 3*s.stale[i]=64*s.jobs)
Reset == s.pc="reopen" => s.cursor=Zero
Exact == /\ s.graphs<=2
         /\ (Done => s.stale=s.size /\ s.graphs=(IF Rotation THEN 0 ELSE 2) /\ s.cursor=Zero)
====
