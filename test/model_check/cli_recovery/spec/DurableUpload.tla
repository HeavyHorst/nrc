---- MODULE DurableUpload ----
EXTENDS Naturals, Sequences
VARIABLE s
\* A bit for each syscall, ordered by the handler. Names are visible after
\* rename. A power cut may discard any name lacking durable data or parents.
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, op |-> 1, done |-> {}, mask |-> 0,
            names |-> 0, stable |-> 0, failed |-> FALSE, ack |-> 0, log |-> <<>>]
Init == s=Initial
BeginUpload(k,e) == /\ s.pc=0
              /\ s'=[s EXCEPT !.pc=1, !.cut=k, !.peer=e, !.op=IF e>=4 THEN 2 ELSE 1,
                       !.names=IF e>=4 THEN 3 ELSE 0, !.stable=IF e>=4 THEN 3 ELSE 0]
Busy == s.pc \in {1,2} /\ s.op<=10
Fault == s.pc=1 /\ s.cut=s.op
Fail == /\ Busy /\ Fault
        /\ s'=[s EXCEPT !.op=11, !.failed=TRUE]
\* 1..4 and 5..8: write, file sync, rename, directory sync. Reuse skips
\* write and rename. 9 and 10 sync the two parents of the grant directory.
Advance == IF (s.op=2 /\ s.names>0) \/ (s.op=6 /\ s.names=3) THEN s.op+2
           ELSE IF s.op=4 /\ s.names=3 THEN 6 ELSE s.op+1
Success == /\ Busy /\ ~Fault
           /\ LET completed == s.done \cup {s.op} IN
              s'=[s EXCEPT !.op=Advance, !.done=completed, !.mask=@+2^(s.op-1),
                  !.names=IF s.op=3 THEN 1 ELSE IF s.op=7 THEN 3 ELSE @,
                  !.stable=IF {2,4,6,8,9,10} \subseteq completed THEN 3
                           ELSE IF {2,4} \subseteq completed /\ @=0 THEN 1 ELSE @]
Reply == /\ s.pc \in {1,2} /\ s.op=11
         /\ LET ok == IF s.failed THEN 0 ELSE 1 IN
            s'=[s EXCEPT !.pc=IF s.pc=1 THEN 3 ELSE 8, !.ack=ok,
                !.log=@ \o <<s.mask,ok,s.names>>]
Retry == /\ s.pc \in {3,10}
         /\ s'=[s EXCEPT !.pc=2, !.failed=FALSE, !.mask=0, !.done={},
                !.op=IF s.names=0 THEN 1 ELSE 2, !.log=Append(@,IF s.peer=3 THEN 3 ELSE 0)]
PowerLoss == /\ s.pc \in {1,2,3,8}
             /\ \E kept \in {0,1,3}: /\ s.stable<=kept /\ kept<=s.names
                                     /\ s'=[s EXCEPT !.pc=IF s.pc=1 THEN 10 ELSE 9, !.names=kept]
Action == BeginUpload(0,0) \/ BeginUpload(1,3) \/ (\E k \in 1..10,e \in 1..2: BeginUpload(k,e))
          \/ (\E k \in {2,4,6,8,9,10},e \in 4..5: BeginUpload(k,e))
          \/ Success \/ Fail \/ Reply \/ Retry \/ PowerLoss
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer>> \o s.log
Durable == s.pc=9 /\ s.ack=1 => s.names=3
Refusal == s.pc=3 => (s.ack=1)=(s.cut=0)
Complete == s.pc=1 /\ s.peer<4 /\ s.names>0 => {1,2,3} \subseteq s.done
Restart == s.pc=8 => s.names=3 /\ s.ack=1 /\ {2,4,6,8,9,10} \subseteq s.done
NoLate == ~(s.pc=9 /\ s.cut=10 /\ s.peer=2 /\ s.ack=1 /\ s.names=3)
====
