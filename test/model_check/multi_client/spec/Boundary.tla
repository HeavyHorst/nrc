---- MODULE Boundary ----
EXTENDS Naturals, Sequences
VARIABLE s
\* Values: seed 1, original write 2, peer 3, conflicting payload 4.
Initial == [phase |-> 0, cut |-> 0, db |-> 1, receipt |-> 0, history |-> <<>>,
            broadcasts |-> <<>>, ack |-> 0, peer |-> FALSE, retry |-> 0,
            raw |-> 0, refresh |-> 0, event |-> 0, conflict |-> 0, middle |-> FALSE]
Init == s=Initial
Apply(v) == [v EXCEPT !.db=2, !.receipt=@+1, !.history=Append(@,2)]
Publish(v) == [v EXCEPT !.broadcasts=Append(@,2)]
\* 1 dropped before dispatch, 2 staged, 3 committed, 4 acknowledged.
Cut == /\ s.phase=0
       /\ \E c \in 1..4 :
          LET v == IF c>=3 THEN Apply(s) ELSE s IN
          s'=[v EXCEPT !.phase=1, !.cut=c, !.ack=IF c=4 THEN 1 ELSE 0, !.event=1]
Complete == /\ s.phase=1
            /\ LET v == IF s.cut=2 THEN Apply(s) ELSE s
                   w == IF s.cut=1 THEN v ELSE Publish(v) IN
               s'=[w EXCEPT !.phase=2, !.event=2]
Peer == /\ s.phase=2 /\ ~s.peer
        /\ s'=[s EXCEPT !.db=3, !.history=Append(@,3), !.broadcasts=Append(@,3),
               !.peer=TRUE, !.event=3, !.middle=s.retry=2 /\ s.refresh=0]
Retry == /\ s.phase=2 /\ s.retry=0
         /\ LET hit == s.receipt>0
                v == IF hit THEN s ELSE Publish(Apply(s)) IN
            s'=[v EXCEPT !.retry=IF hit THEN 2 ELSE 1, !.event=4,
                !.refresh=IF hit THEN 0 ELSE v.db]
\* The reader snapshot is hidden. An intervening broadcast wins at merge.
Sample == /\ s.phase=2 /\ s.retry=2 /\ s.raw=0
          /\ s'=[s EXCEPT !.raw=s.db]
Read == /\ s.phase=2 /\ s.raw#0 /\ s.refresh=0
        /\ s'=[s EXCEPT !.refresh=IF s.peer THEN 3 ELSE s.raw, !.event=5]
Conflict == /\ s.phase=2 /\ s.peer /\ s.refresh#0
            /\ s'=[s EXCEPT !.phase=3, !.event=6, !.conflict=IF s.receipt>0 THEN 1 ELSE 0]
Action == Cut \/ Complete \/ Peer \/ Retry \/ Read \/ Conflict
Next == Action \/ Sample \/ UNCHANGED s
Done == s.phase=3
Snapshot == <<s.db,s.receipt,Len(s.history)>>
Observation == CASE s.event=1 -> <<1,s.cut,s.ack>> \o Snapshot
                 [] s.event=2 -> <<2>> \o Snapshot
                 [] s.event=3 -> <<3>>
                 [] s.event=4 -> <<4,s.retry>>
                 [] s.event=5 -> <<5,s.raw,s.refresh>>
                 [] OTHER -> <<6,s.conflict>>
Final == Snapshot \o <<s.refresh,Len(s.broadcasts)>> \o s.history \o s.broadcasts
Atomic == s.receipt=Len(s.history)-(IF s.peer THEN 1 ELSE 0)
Latest == s.db=(IF Len(s.history)=0 THEN 1 ELSE s.history[Len(s.history)])
Merged == s.event=5 => s.refresh=s.db
Once == s.receipt<=1 /\ (Done => s.receipt=1)
Audience == s.phase>=2 => s.broadcasts=s.history
Preserve == s.cut>1 /\ s.peer => s.db=3
Rejected == Done => s.conflict=1
Detached == s.cut<4 => s.ack=0
NoStaged == ~(s.cut=2 /\ Done /\ s.retry=2)
NoLate == ~(s.cut=3 /\ Done /\ s.middle /\ s.raw=3)
NoStale == ~(s.cut=3 /\ Done /\ s.middle /\ s.raw=2)
NoFresh == ~(s.cut=1 /\ Done /\ s.db=2)
====
