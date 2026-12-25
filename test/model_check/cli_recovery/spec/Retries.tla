---- MODULE Retries ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
\* Round zero is the original upload. Rounds 1 and 2 lose a retry, then
\* one or two independent journals submit the remaining operation.
Initial == [pc |-> 0, round |-> 0, locked |-> FALSE, busy |-> 0,
            saved |-> 0, posts |-> 0, blob |-> FALSE, removed |-> 0, receipt |-> 0, writes |-> 0,
            cut |-> 0, second |-> 0, peer |-> 0, snapshots |-> <<>>,
            ready |-> {}, replied |-> {}, fresh |-> 0, replay |-> 0, pending |-> {0},
            owners |-> {}, confirmed |-> {}, checked |-> {}]
Init == s=Initial
Acquire == /\ s.pc=0 /\ ~s.locked /\ s.round<3
           /\ s'=[s EXCEPT !.locked=TRUE, !.pc=IF s.saved=0 \/ ~s.blob THEN 1 ELSE 2,
                            !.posts=IF s.saved=0 \/ ~s.blob THEN @+1 ELSE @, !.blob=TRUE]
Checkpoint == /\ s.pc=1 /\ s.round>0 /\ s.busy<s.round
              /\ s'=[s EXCEPT !.saved=1, !.pc=2]
Forward == /\ s.pc=2 /\ s.busy<s.round
           /\ s'=[s EXCEPT !.pc=3, !.writes=@+(1-s.receipt), !.receipt=1]
Compete == /\ s.pc \in 1..3 /\ s.busy<s.round /\ s.locked
           /\ s'=[s EXCEPT !.busy=@+1]
Kill == /\ s.pc \in 1..3 /\ s.busy=s.round
        /\ s'=[s EXCEPT !.round=@+1, !.locked=FALSE, !.pc=IF s.round=2 THEN 4 ELSE 0,
                         !.cut=IF s.round=1 THEN s.pc ELSE @,
                         !.second=IF s.round=2 THEN s.pc ELSE @,
                         !.snapshots=IF s.round=0 THEN @ ELSE Append(@,<<s.saved,s.receipt,s.posts>>)]
Remove == /\ s.pc=0 /\ s.round=2 /\ s.saved=1 /\ s.receipt=0 /\ s.blob
          /\ s'=[s EXCEPT !.blob=FALSE, !.removed=1]
Rendezvous(n) == /\ s.pc=4 /\ ~s.locked
                 /\ s'=[s EXCEPT !.pc=5, !.peer=n, !.owners=0..n, !.pending=0..n]
Submit(i) == /\ s.pc=5 /\ i \in s.owners \ s.ready /\ s.replied={}
             /\ s'=[s EXCEPT !.ready=@ \cup {i}, !.confirmed=@ \cup {i}, !.posts=@+(1-s.saved)]
Probe(i) == /\ s.pc=5 /\ i \in s.owners \ s.checked
            /\ (s.ready=0..s.peer \/ s.replied=0..s.peer)
            /\ s'=[s EXCEPT !.checked=@ \cup {i}, !.busy=s.busy+1]
\* Each executor observes the receipt at its own transaction boundary.
Execute(i) == /\ s.pc=5 /\ s.checked=0..s.peer /\ i \in s.ready
              /\ s'=[s EXCEPT !.ready=@ \ {i}, !.replied=@ \cup {i},
                               !.checked=IF s.ready={i} THEN {} ELSE @,
                               !.writes=@+(1-s.receipt), !.receipt=1,
                               !.fresh=@+(1-s.receipt), !.replay=@+s.receipt]
Cleanup(i) == /\ s.pc=5 /\ i \in s.replied /\ s.ready={} /\ s.checked=0..s.peer
              /\ s'=[s EXCEPT !.replied=@ \ {i}, !.pending=@ \ {i}, !.owners=@ \ {i},
                               !.pc=IF s.pending={i} THEN 8 ELSE 5]
Action == Acquire \/ Checkpoint \/ Forward \/ Compete \/ Kill \/ Remove
          \/ (\E i \in 0..1: Rendezvous(i) \/ Submit(i) \/ Probe(i) \/ Execute(i) \/ Cleanup(i))
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer,s.second>> \o s.snapshots[1] \o s.snapshots[2]
       \o <<s.removed,s.busy,s.posts,s.fresh,s.replay,Cardinality(s.pending),s.receipt>>
Exclusive == s.pc \in 1..3 => s.locked
Released == s.pc \in {0,4,8} => ~s.locked
Once == s.writes=s.receipt /\ s.writes<=1
Confirmed == s.pc \in {2,3} => s.saved=1 /\ s.blob
Responses == s.pc=8 => s.fresh+s.replay=1+s.peer /\ s.fresh+s.snapshots[2][2]=1
Journals == s.pc \in {5,8} => s.pending=s.owners /\ (s.ready \cup s.replied) \subseteq s.pending
Held == (s.ready \cup s.replied) \subseteq s.owners
Durable == (s.ready \cup s.replied) \subseteq s.confirmed
NoLate == ~(s.pc=8 /\ s.cut=3 /\ s.second=3 /\ s.replay=2 /\ s.busy=6)
====
