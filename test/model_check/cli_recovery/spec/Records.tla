---- MODULE Records ----
EXTENDS Naturals, Sequences
VARIABLE s
Initial == [pc |-> 0, kind |-> 0, cut |-> 0, peer |-> 0, live |-> 0, child |-> 0,
            before |-> 0, receipts |-> 0, writes |-> 0, result |-> 0, pending |-> 1]
Init == s=Initial
Prepare(k, existing) == /\ s.pc=0
                        /\ s'=[s EXCEPT !.kind=k, !.live=IF existing THEN 1 ELSE 0, !.pc=1]
Lose == /\ s.pc \in {1,2} /\ s.cut=0
        /\ s'=[s EXCEPT !.cut=s.pc, !.before=s.receipts, !.pc=3]
Peer(a) == /\ s.pc \in {3,4} /\ s.peer=0 /\ s.live=1
           /\ s'=IF a=1 THEN [s EXCEPT !.peer=1]
                 ELSE [s EXCEPT !.peer=2, !.live=0, !.child=0]
Retry == /\ s.pc=3 /\ s'=[s EXCEPT !.pc=4]
Execute(refusal, entry) ==
    /\ s.pc \in {1,4}
    /\ s'=IF s.receipts=1 THEN [s EXCEPT !.pc=2, !.result=2]
          ELSE IF refusal#0 THEN [s EXCEPT !.pc=2, !.result=refusal]
          ELSE [s EXCEPT !.pc=2, !.result=1, !.writes=@+1, !.receipts=1,
                         !.live=1, !.child=IF entry THEN 1 ELSE 0]
Finish == /\ s.pc=2 /\ s.cut#0
          /\ s'=[s EXCEPT !.pc=8, !.pending=IF s.result>=3 THEN 1 ELSE 0]
Common == Lose \/ Retry \/ Finish \/ (\E a \in 1..2: Peer(a))
Obs == <<s.cut,s.peer,s.kind,s.before,s.receipts,s.live,s.result,s.pending,s.child>>
Once == s.writes=s.receipts /\ s.writes<=1
Replay == s.pc=8 /\ s.before=1 => s.result=2
Cleanup == s.pc=8 => s.pending+s.receipts=1
Deleted == s.peer=2 => s.live=0 /\ s.child=0
====
