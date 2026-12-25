---- MODULE RestoreGate ----
EXTENDS Naturals, Sequences
VARIABLE s
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, ready |-> 0, epoch |-> 0,
            stable |-> 0, matched |-> 0, denied |-> 0, pending |-> 1, rows |-> 0, posts |-> 0]
Init == s=Initial
Choose == /\ s.pc=0 /\ \E c \in 1..2, f \in 1..7: s'=[s EXCEPT !.cut=c, !.peer=f, !.pc=1]
Descriptor == /\ s.pc=1 /\ s'=[s EXCEPT !.pc=IF s.peer=4 THEN 8 ELSE 2]
Archives == /\ s.pc=2 /\ s'=[s EXCEPT !.pc=IF s.peer \in {2,3} THEN 8 ELSE 3]
References == /\ s.pc=3 /\ s'=[s EXCEPT !.pc=IF s.peer \in {5,6} THEN 8 ELSE 4]
Stage == /\ s.pc=4 /\ s'=[s EXCEPT !.pc=5, !.epoch=1, !.rows=s.cut, !.ready=1]
\* Old journal lives under epoch zero. No matching entry in the new scope.
Retry == /\ s.pc \in {5,7}
         /\ s'=[s EXCEPT !.pc=@+1, !.matched=s.epoch, !.denied=s.epoch, !.pending=s.epoch,
                          !.posts=@+(1-s.epoch)*(2-s.rows)]
Restart == /\ s.pc=6 /\ s'=[s EXCEPT !.pc=7, !.stable=s.epoch]
Action == Choose \/ Descriptor \/ Archives \/ References \/ Stage \/ Retry \/ Restart
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer,s.ready,s.stable,s.matched,s.denied,s.pending,s.rows,s.posts>>
Generation == s.peer=4 => s.ready=0
Pair == s.peer \in {2,3} => s.ready=0
Content == s.peer \in {5,6} => s.ready=0
Channels == s.ready=1 /\ s.pc>=6 => s.matched=1
Journal == s.pending=1 /\ s.posts=0
Stable == s.pc=8 /\ s.ready=1 => s.stable=1 /\ s.denied=1 /\ s.rows=s.cut
NoLate == ~(s.pc=8 /\ s.cut=2 /\ s.stable=1 /\ s.denied=1)
====
