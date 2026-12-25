---- MODULE MultiFile ----
EXTENDS Naturals, Sequences
VARIABLE s
Initial == [pc |-> 1, cut |-> 0, fault |-> 0, saved |-> 0, atLoss |-> 0,
            a |-> 0, b |-> 0, blobs |-> {}, blocked |-> 0, receipts |-> 0,
            files |-> 0, pending |-> 1]
Init == s=Initial
\* Each HTTP save precedes its journal checkpoint. A restore does not move the cursor.
SaveA == /\ s.pc=1 /\ s'=[s EXCEPT !.pc=2, !.a=@+1, !.blobs=@ \cup {1}]
SaveB == /\ s.pc=3 /\ s'=[s EXCEPT !.pc=4, !.b=@+1, !.blobs=@ \cup {2}]
Checkpoint == /\ s.pc \in {2,4} /\ s'=[s EXCEPT !.saved=@+1, !.pc=@+1]
Kill == /\ s.pc \in 1..4 /\ s.cut=0
        /\ s'=[s EXCEPT !.cut=s.pc, !.atLoss=s.saved, !.pc=6]
Fault(f) == /\ s.pc=6 /\ (f#2 \/ s.saved=1)
            /\ s'=[s EXCEPT !.pc=7, !.fault=f, !.blobs=IF f=2 THEN @ \ {1} ELSE @]
Refuse == /\ s.pc=7 /\ s.fault=1 /\ s.blocked=0
          /\ s'=[s EXCEPT !.blocked=1]
Restore == /\ s.pc=7 /\ s.saved=1 /\ 1 \notin s.blobs
           /\ s'=[s EXCEPT !.a=@+1, !.blobs=@ \cup {1}]
Resume == /\ s.pc=7 /\ (s.fault#1 \/ s.blocked=1) /\ (s.saved=0 \/ 1 \in s.blobs)
          /\ s'=[s EXCEPT !.pc=IF s.saved=1 THEN 3 ELSE 1]
Commit == /\ s.pc=5 /\ s.cut#0
          /\ s'=[s EXCEPT !.pc=8, !.receipts=@+1, !.files=s.saved, !.pending=0]
Action == SaveA \/ SaveB \/ Checkpoint \/ Kill \/ (\E f \in 0..2: Fault(f)) \/ Refuse \/ Restore \/ Resume \/ Commit
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.fault,s.atLoss,s.a,s.b,s.receipts,s.files,s.pending,s.blocked>>
Atomic == s.files=2*s.receipts /\ s.pending+s.receipts=1
Available == s.files>0 => s.blobs={1,2}
Digest == s.pc=8 /\ s.fault=1 => s.blocked=1
Prefix == s.pc=8 => s.a=(IF s.cut=2 \/ s.fault=2 THEN 2 ELSE 1) /\ s.b=(IF s.cut=4 THEN 2 ELSE 1)
NoLate == ~(s.pc=8 /\ s.cut=4 /\ s.fault=2 /\ s.files=2)
====
