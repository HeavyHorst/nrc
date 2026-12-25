---- MODULE BackupPublish ----
EXTENDS Naturals, Sequences
VARIABLE s
Initial == [pc |-> 0, cut |-> 0, peer |-> 1, stop |-> 0, resumed |-> 0,
            preserved |-> 1, archives |-> 0, success |-> 0]
Init == s=Initial
Select == /\ s.pc=0 /\ \E c \in 1..8: s'=[s EXCEPT !.cut=c, !.pc=1]
Discover == /\ s.pc=1 /\ s'=[s EXCEPT !.pc=IF s.cut=2 THEN 8 ELSE 2]
Reserve == /\ s.pc=2 /\ s'=[s EXCEPT !.pc=IF s.cut \in {3,4} THEN 8 ELSE 3]
Stop == /\ s.pc=3 /\ s'=[s EXCEPT !.stop=1, !.pc=4]
\* Failed copy uses the EXIT trap; success restarts before compression.
Resume == /\ s.pc=4 /\ s'=[s EXCEPT !.resumed=1, !.pc=IF s.cut=5 THEN 8 ELSE 5]
Verify == /\ s.pc=5 /\ s'=[s EXCEPT !.pc=IF s.cut=6 THEN 8 ELSE 6]
Publish == /\ s.pc=6 /\ s'=(IF s.cut>=7 THEN [s EXCEPT !.pc=8]
                           ELSE [s EXCEPT !.pc=8, !.success=1, !.archives=4,
                                          !.preserved=IF s.cut=8 THEN 0 ELSE 1])
Action == Select \/ Discover \/ Reserve \/ Stop \/ Resume \/ Verify \/ Publish
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer,s.stop,s.resumed,s.preserved,s.archives,s.success>>
Discovery == s.cut=2 /\ s.pc=8 => s.stop=0
Exclusive == s.cut \in {3,4} => s.stop=0
Restart == s.pc=8 => s.resumed=s.stop
Verified == s.cut \in {5,6} => s.archives=0
Published == s.preserved=1 /\ (s.pc=8 => (s.success=1)=(s.cut=1) /\ s.archives=4*s.success)
NoLate == ~(s.pc=8 /\ s.cut=7 /\ s.resumed=1)
====
