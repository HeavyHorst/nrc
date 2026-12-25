---- MODULE StorageRetry ----
EXTENDS Naturals, Sequences
VARIABLE s
\* One upload is in flight. The proxy has written, but not renamed, its temp file.
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, round |-> 1, snapshot |-> <<>>,
            blob |-> 0, grant |-> 0, saved |-> 0, pending |-> 1, posts |-> 1,
            staged |-> 0, receipt |-> 0, writes |-> 0, replay |-> 0,
            locks |-> 0, quarantine |-> 0, blocked |-> 0, synced |-> FALSE, refusals |-> 0]
Init == s=Initial
Rename == /\ s.pc=0 /\ s.blob=0
          /\ s'=[s EXCEPT !.blob=1]
Grant == /\ s.pc=0 /\ s.blob=1 /\ s.grant=0
         /\ s'=[s EXCEPT !.grant=1]
LoseHTTP == /\ s.pc=0
            /\ s'=[s EXCEPT !.pc=1, !.cut=1+s.blob+s.grant,
                             !.snapshot= <<1-s.blob,s.blob,s.grant,s.saved>>]
\* The first retry lacks a checkpoint. The second must replace a quarantined blob.
Publish == /\ s.pc=1 /\ s.saved=0
           /\ s'=[s EXCEPT !.pc=2, !.posts=@+1, !.saved=1, !.blob=1, !.grant=1, !.staged=1, !.synced=TRUE]
LoseRename == /\ s.pc=1 /\ s.saved=1 /\ s.blob=0
              /\ s'=[s EXCEPT !.pc=9, !.posts=@+1, !.blob=1, !.synced=FALSE]
Refuse == /\ s.pc=9 /\ ~s.synced
          /\ s'=[s EXCEPT !.pc=IF s.refusals=0 THEN 9 ELSE 10, !.refusals=@+1]
Confirm == /\ s.pc=10 /\ s.blob=1
           /\ s'=[s EXCEPT !.pc=2, !.staged=1, !.synced=TRUE,
                            !.snapshot=@ \o <<s.blob,s.posts,s.saved,s.refusals>>]
Commit == /\ s.pc=2 /\ s.round=2
          /\ s'=[s EXCEPT !.pc=3, !.receipt=1, !.writes=@+1, !.staged=0]
\* Kill CLI before the reply, then test each storage lock before killing its owner.
KillServer == /\ s.pc \in 2..3
              /\ s'=[s EXCEPT !.pc=4, !.locks=@+1, !.staged=0,
                               !.peer=IF s.round=2 THEN s.pc-1 ELSE 0]
KillProxy == /\ s.pc=4
             /\ s'=[s EXCEPT !.pc=5, !.locks=@+1]
Sweep == /\ s.pc=5
         /\ s'=[s EXCEPT !.pc=6, !.blob=IF s.receipt=0 THEN 0 ELSE @,
                          !.synced=IF s.receipt=0 THEN FALSE ELSE @,
                          !.quarantine=@+(1-s.receipt)]
Restart == /\ s.pc=6
           /\ s'=[s EXCEPT !.pc=IF s.round=1 THEN 1 ELSE 7, !.round=@+1,
                            !.snapshot=@ \o (IF s.round=1 THEN <<s.saved,s.posts,s.receipt,s.quarantine>>
                                             ELSE <<s.saved,s.locks,s.blob,s.quarantine,s.receipt>>)]
MissingSource == /\ s.pc=7 /\ s.blob=0 /\ s.blocked=0
                 /\ s'=[s EXCEPT !.blocked=1]
Restore == /\ s.pc=7 /\ s.blob=0 /\ s.blocked=1
           /\ s'=[s EXCEPT !.blob=1, !.posts=@+1, !.synced=TRUE]
Finish == /\ s.pc=7 /\ s.blob=1
          /\ s'=[s EXCEPT !.pc=8, !.writes=@+(1-s.receipt), !.receipt=1,
                           !.replay=s.receipt, !.pending=0]
Action == Rename \/ Grant \/ LoseHTTP \/ Publish \/ LoseRename \/ Refuse \/ Confirm \/ Commit \/ KillServer \/ KillProxy
          \/ Sweep \/ Restart \/ MissingSource \/ Restore \/ Finish
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer>> \o s.snapshot \o <<s.blocked,s.posts,s.replay,s.receipt,s.pending,s.blob>>
Journal == (s.pc=8)=(s.pending=0) /\ (s.posts>=2 => s.saved=1)
Boundary == s.pc \in 4..7 => s.staged=0 /\ (s.receipt=1)=(s.peer=2)
Exclusion == s.pc=6 => s.locks=2*s.round
Live == s.receipt=1 => s.blob=1 /\ s.grant=1
Once == s.writes=s.receipt /\ s.writes<=1
Restored == s.pc=8 => s.blocked+s.peer=2 /\ s.posts=3+s.blocked
Confirmed == s.staged=1 \/ s.receipt=1 => s.synced
Cleared == s.blob=0 => ~s.synced
Republished == s.pc=7 /\ s.blocked=1 /\ s.blob=1 => s.synced
Replay == s.pc=8 => s.replay=s.snapshot[17]
NoLate == ~(s.pc=8 /\ s.cut=3 /\ s.peer=2 /\ s.replay=1 /\ s.locks=4)
====
