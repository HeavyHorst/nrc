---- MODULE Recovery ----
EXTENDS Naturals, Sequences
VARIABLE s
Initial == [pc |-> 1, cut |-> 0, peer |-> 0, posts |-> 0, checkpoint |-> 0,
            pending |-> 1, live |-> 1, rev |-> 1, files |-> 0, receipts |-> 0, removed |-> 0, blob |-> 0,
            before |-> 0, writes |-> 0, result |-> 0, foreign |-> 0, wrongScope |-> FALSE]
Init == s=Initial
\* Stages 1..6: prepared, published, checkpointed, executing, committed, replying.
Publish == /\ s.pc=1 /\ s'= [s EXCEPT !.posts=@+1, !.pc=2, !.blob=1]
Checkpoint == /\ s.pc=2 /\ s'= [s EXCEPT !.checkpoint=1, !.pc=3]
Forward == /\ s.pc=3 /\ s'= [s EXCEPT !.pc=4]
Execute ==
    /\ s.pc=4
    /\ s'= IF s.receipts>0 THEN [s EXCEPT !.pc=6, !.result=2]
           ELSE IF s.rev=1 THEN [s EXCEPT !.pc=5, !.receipts=1, !.writes=@+1,
                                          !.files=1, !.rev=2, !.result=1]
           ELSE [s EXCEPT !.pc=6, !.result=IF s.live=0 THEN 4 ELSE 3]
Reply == /\ s.pc=5 /\ s'=[s EXCEPT !.pc=6]
Finish == /\ s.pc=6 /\ s'=[s EXCEPT !.pc=8, !.pending=IF s.result>=3 THEN 1 ELSE 0]
Crash == /\ s.pc \in 1..6 /\ s.cut=0
         /\ s'=[s EXCEPT !.pc=7, !.cut=s.pc, !.before=s.receipts, !.result=0]
Peer(a) == /\ s.cut#0 /\ s.pc \in {7,1,2,3,4} /\ s.peer=0
           /\ s'=IF a=1 THEN [s EXCEPT !.peer=a, !.rev=@+1]
                 ELSE [s EXCEPT !.peer=a, !.live=0, !.files=0, !.rev=0]
Quarantine == /\ s.pc=7 /\ s.checkpoint=1 /\ s.files=0 /\ s.blob=1
              /\ s'=[s EXCEPT !.removed=1, !.blob=0]
Resume(other) == /\ s.pc=7
                 /\ s' = IF other THEN [s EXCEPT !.foreign=1]
                         ELSE [s EXCEPT !.pc=IF s.checkpoint=1 /\ (s.blob=1 \/ s.rev#1) THEN 3 ELSE 1, !.wrongScope=other]
Discard == /\ s.pc=7 /\ s'=[s EXCEPT !.pending=0, !.pc=9]
Action == Publish \/ Checkpoint \/ Forward \/ Execute \/ Reply \/ Finish \/ Crash \/ Discard \/ Quarantine
          \/ (\E a \in 1..2: Peer(a)) \/ (\E other \in BOOLEAN: Resume(other))
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer,s.before,s.receipts,s.live,s.files,s.posts,s.pending,s.result,s.foreign,s.removed>>
Once == s.writes=s.receipts /\ s.writes<=1 /\ s.files=s.live*s.receipts
Guard == s.peer#0 => s.writes=s.before
Cleanup == s.pc=8 => (s.pending=0 <=> s.receipts=1)
Replay == s.pc=8 /\ s.before=1 => s.result=2
Uploads == s.posts<=IF s.cut=2 \/ s.removed=1 THEN 2 ELSE 1
Available == s.files<=s.blob
Isolation == ~s.wrongScope
NoLate == ~(s.pc=8 /\ s.cut=5 /\ s.peer=2 /\ s.foreign=1 /\ s.result=2)
====
