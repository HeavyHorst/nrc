---- MODULE Tickets ----
EXTENDS Records
\* Ticket creation, guarded public reply, unguarded internal note.
Refusal == IF s.kind=2 /\ s.peer#0 THEN 3 ELSE IF s.kind=3 /\ s.live=0 THEN 4 ELSE 0
Action == Common \/ (\E k \in 1..3: Prepare(k,k#1)) \/ Execute(Refusal,s.kind#1)
Next == Action \/ UNCHANGED s
Recipient == s.kind=2 /\ s.peer#0 => s.writes=s.before
Internal == s.pc=8 /\ s.kind=3 /\ s.peer=1 => s.child=1
Parent == s.pc=8 => s.child=IF s.kind=1 THEN 0 ELSE s.live*s.receipts
NoLate == ~(s.pc=8 /\ s.kind=2 /\ s.peer=2 /\ s.result=2 /\ s.child=0)
====
