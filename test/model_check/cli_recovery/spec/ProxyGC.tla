---- MODULE ProxyGC ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, blob |-> 0, grant |-> 0, temps |-> {},
            published |-> {}, granted |-> {}, receipts |-> {}, pending |-> {},
            posts |-> 0, confirmed |-> 0, locks |-> 0, quarantine |-> 0,
            blocked |-> 0, replay |-> 0, snapshot |-> <<>>, server |-> TRUE, proxy |-> TRUE]
Init == s=Initial
\* Both writers finish their own temp file before either rename in the race.
Stage(n) == /\ s.pc=0
            /\ s'=[s EXCEPT !.pc=1, !.peer=n, !.temps=1..n, !.pending=1..n, !.posts=n]
Rename(i) == /\ s.pc=1 /\ i \in s.temps
             /\ s'=[s EXCEPT !.temps=@ \ {i}, !.published=@ \cup {i}, !.blob=1]
Grant(i) == /\ s.pc=1 /\ i \in s.published \ s.granted
            /\ s'=[s EXCEPT !.granted=@ \cup {i}, !.grant=1]
RaceCommit(i) == /\ s.pc=1 /\ s.peer=2 /\ i \in s.granted \ s.receipts
                 /\ s'=[s EXCEPT !.receipts=@ \cup {i}, !.pending=@ \ {i}]
Checkpoint == /\ s.pc=1 /\ s.peer=1 /\ s.grant=1
              /\ s'=[s EXCEPT !.pc=2, !.confirmed=1]
Commit == /\ s.pc=2 /\ s'=[s EXCEPT !.pc=3, !.receipts={1}]
\* Observe the interrupted publication, both completed writers, or the
\* frozen receipt transaction. The CLI cannot receive a SQL reply at pc 2/3.
Observe == /\ s.pc \in 1..3 /\ (s.peer=1 \/ s.receipts={1,2})
           /\ s'=[s EXCEPT !.cut=IF s.peer=2 THEN 4 ELSE IF s.pc=1 THEN 1+s.blob+s.grant ELSE s.pc+3,
                            !.pc=IF s.pc=1 THEN 5 ELSE 4, !.proxy=~(s.pc=1 /\ s.peer=1),
                            !.snapshot= <<Cardinality(s.temps),s.blob,s.grant,s.confirmed>>]
RefuseServer == /\ s.pc=4 /\ s.server
                /\ s'=[s EXCEPT !.locks=@+1, !.server=FALSE]
RefuseProxy == /\ s.pc=4 /\ ~s.server /\ s.proxy
               /\ s'=[s EXCEPT !.locks=@+1, !.proxy=FALSE]
Sweep == /\ s.pc=4 /\ ~s.server /\ ~s.proxy
         /\ s'=[s EXCEPT !.pc=5, !.blob=IF s.receipts={} THEN 0 ELSE @,
                          !.quarantine=IF s.receipts={} THEN 1 ELSE 0]
Resume == /\ s.pc=5
          /\ s'=[s EXCEPT !.pc=IF s.pending={} THEN 7 ELSE 6, !.server=TRUE, !.proxy=TRUE,
                           !.snapshot=@ \o <<s.locks,s.blob,s.quarantine,Cardinality(s.receipts)>>]
MissingSource == /\ s.pc=6 /\ s.confirmed=1 /\ s.blob=0 /\ s.blocked=0
           /\ s'=[s EXCEPT !.blocked=1]
Republish == /\ s.pc=6 /\ (s.confirmed=0 \/ (s.blob=0 /\ s.blocked=1))
             /\ s'=[s EXCEPT !.posts=@+1, !.blob=1, !.grant=1, !.confirmed=1]
Retry == /\ s.pc=6 /\ s.confirmed=1 /\ s.blob=1
         /\ s'=[s EXCEPT !.pc=7, !.replay=Cardinality(s.receipts), !.receipts=@ \cup {1}, !.pending={}]
Shutdown == /\ s.pc=7 /\ (s.server \/ s.proxy)
            /\ s'=[s EXCEPT !.server=FALSE, !.proxy=FALSE]
FinalSweep == /\ s.pc=7 /\ ~s.server /\ ~s.proxy
              /\ s'=[s EXCEPT !.pc=8, !.blob=IF s.receipts={} THEN 0 ELSE @]
Action == (\E i \in 1..2: Stage(i) \/ Rename(i) \/ Grant(i) \/ RaceCommit(i))
          \/ Checkpoint \/ Commit \/ Observe \/ RefuseServer \/ RefuseProxy \/ Sweep
          \/ Resume \/ MissingSource \/ Republish \/ Retry \/ Shutdown \/ FinalSweep
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer>> \o s.snapshot \o <<s.blocked,s.posts,s.replay,Cardinality(s.receipts),Cardinality(s.pending),s.blob>>
Publication == s.grant=1 /\ s.quarantine=0 => s.blob=1
Exclusion == s.pc>=5 /\ s.cut>=5 => s.locks=2
Offline == (s.pc=8 \/ (s.pc=5 /\ s.cut>=5)) => ~s.server /\ ~s.proxy
Live == s.receipts#{} => s.grant=1 /\ s.blob=1
Distinct == s.pc=8 => s.receipts=1..s.peer /\ s.pending={}
Restored == s.pc=8 /\ s.cut=5 => s.blocked=1 /\ s.posts=2
Replay == s.pc=8 /\ s.cut=6 => s.replay=1 /\ s.posts=1
NoLate == ~(s.pc=8 /\ s.quarantine=1 /\ s.blocked=1 /\ s.receipts={1})
====
