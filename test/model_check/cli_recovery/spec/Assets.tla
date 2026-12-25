---- MODULE Assets ----
EXTENDS Records
\* Create note, update note, upload File. Only update has an existing target.
Refusal == IF s.kind#2 THEN 0 ELSE IF s.live=0 THEN 4 ELSE IF s.peer=1 THEN 3 ELSE 0
Action == Common \/ (\E k \in 1..3: Prepare(k,k=2)) \/ Execute(Refusal,s.kind=3)
Next == Action \/ UNCHANGED s
Guard == s.kind=2 /\ s.peer#0 => s.writes=s.before
Created == s.pc=8 /\ s.kind#2 => s.receipts=1 /\ (s.live=1 <=> s.peer#2)
Attachment == s.child=IF s.kind=3 THEN s.live ELSE 0
NoLate == ~(s.pc=8 /\ s.kind=2 /\ s.peer=2 /\ s.result=2 /\ s.live=0)
====
