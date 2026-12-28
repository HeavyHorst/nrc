---- MODULE Staging ----
EXTENDS Naturals, Sequences
VARIABLE s
\* The second schedule key is the published blob at the proxy cut.
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, src |-> 0, q |-> 0,
            eligible |-> FALSE, log |-> <<>>]
Init == s=Initial
Recover(k) == /\ s.pc=0
              /\ s'=[s EXCEPT !.pc=1, !.cut=k, !.peer=k-1, !.src=3, !.log= <<3>>]
Record(step,a,b) == s'=[s EXCEPT !.pc=step, !.src=a, !.q=b, !.log=@ \o <<a,b>>]
PreviewStep == Record(2,s.src,s.q)
Partial == s.pc=2 /\ \E f \in 1..2: Record(3,s.src-f,f)
Stop == s.pc=3 /\ s'=[s EXCEPT !.pc=4]
Sweep == s.pc=4 /\ Record(5,0,s.src+IF s.eligible THEN 0 ELSE s.q)
Age == s.pc=5 /\ s'=[s EXCEPT !.pc=6, !.eligible=TRUE]
Purge == s.pc=6 /\ Record(7,s.src,IF s.eligible THEN 0 ELSE s.q)
Repeat == s.pc=7 /\ Record(8,s.src,s.q)
Action == \/ \E k \in 1..2: Recover(k)
          \/ /\ s.pc=1 /\ PreviewStep
          \/ Partial \/ Stop \/ Sweep \/ Age \/ Purge \/ Repeat
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer>> \o s.log
Preview == s.pc=2 => s.src=3 /\ s.q=0
Atomic == s.pc \in 3..4 => {s.src,s.q}={1,2}
Retained == s.pc \in 5..6 => s.q=3 /\ s.src=0
Purged == s.pc=7 => s.src+s.q=0
Stable == s.pc=8 => s.src+s.q=0
NoLate == ~(s.pc=8 /\ s.cut=2 /\ s.log[5]=2 /\ s.q=0)
====
