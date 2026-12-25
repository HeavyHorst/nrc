---- MODULE Combined ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
Clients == {0,1}
\* The initial CLI died after publication, before its HTTP reply.
Initial == [pc |-> 0, first |-> 0, cut |-> 0, peer |-> 0, dead |-> {},
            saved |-> 0, posts |-> 1, busy |-> 0, snapshots |-> <<>>,
            staged |-> 0, receipt |-> 0, writes |-> 0, cleaned |-> {},
            pending |-> {0}, ready |-> {}, replied |-> {}, fresh |-> 0, replay |-> 0]
Init == s=Initial
Interrupt(k) == /\ s.pc=0
                /\ s'=[s EXCEPT !.pc=1, !.first=k, !.posts=@+1, !.saved=k-1, !.busy=@+1]
Begin == /\ s.pc=1
         /\ s'=[s EXCEPT !.pc=2, !.snapshots= <<s.saved,s.posts>>,
                          !.posts=@+(1-s.saved), !.saved=1, !.staged=1]
Commit == /\ s.pc=2 /\ s.staged=1
          /\ s'=[s EXCEPT !.pc=3, !.staged=0, !.receipt=1, !.writes=1]
\* Process 0 is the CLI. No COMMIT can run once the barrier is reached.
Kill(i) == /\ s.pc \in 2..4 /\ i \notin s.dead
           /\ s'=[s EXCEPT !.pc=4, !.dead=@ \cup {i}, !.staged=IF i=1 THEN 0 ELSE @,
                            !.cut=IF s.dead={} THEN s.pc+2 ELSE @,
                            !.peer=IF s.dead={} THEN i ELSE @]
Restart == /\ s.pc=4 /\ s.dead=Clients
           /\ LET restored == s.receipt IN
              s'=[s EXCEPT !.pc=5, !.receipt=restored, !.pending=Clients,
                            !.snapshots=@ \o <<s.saved,restored,s.posts>>]
Submit(i) == /\ s.pc=5 /\ i \in s.pending \ s.ready
             /\ s'=[s EXCEPT !.ready=@ \cup {i}, !.busy=@+1, !.pc=IF s.ready={} THEN 5 ELSE 6]
Apply(i) == /\ s.pc=6 /\ i \in s.ready \ s.replied
            /\ s'=[s EXCEPT !.writes=@+(1-s.receipt), !.receipt=1,
                             !.fresh=@+(1-s.receipt), !.replay=@+s.receipt,
                             !.replied=@ \cup {i}, !.pc=IF s.replied={} THEN 6 ELSE 7]
Cleanup(i) == /\ s.pc=7 /\ i \in s.pending
              /\ s'=[s EXCEPT !.pending=@ \ {i}, !.cleaned=@ \cup {i}, !.busy=@+1, !.pc=IF s.pending={i} THEN 8 ELSE 7]
Action == Begin \/ Commit \/ Restart \/ (\E i \in Clients: Interrupt(i+1) \/ Kill(i) \/ Submit(i) \/ Apply(i) \/ Cleanup(i))
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer,s.first>> \o s.snapshots \o <<s.busy,s.posts,s.fresh,s.replay,Cardinality(s.pending),s.receipt>>
Boundary == s.pc>=5 => s.snapshots[4]=s.cut-4 /\ s.staged=0
Once == s.writes=s.receipt /\ s.writes<=1
Checkpoint == s.pc>=2 => s.saved=1 /\ s.posts+s.first=4
Responses == s.pc=8 => s.fresh+s.snapshots[4]=1 /\ s.fresh+s.replay=2
Journal == (s.pc<5 => s.pending={0}) /\ (s.pc \in 5..6 => s.pending=Clients)
CleanupOrder == s.pc>=7 => s.pending=Clients \ s.cleaned /\ (s.pc=8)=(s.pending={})
NoLate == ~(s.pc=8 /\ s.peer=1 /\ s.cut=5 /\ s.replay=2 /\ s.first=2)
====
