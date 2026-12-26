---- MODULE Flow ----
EXTENDS Naturals, Sequences
VARIABLE s
Init == s = [mode |-> 0, held |-> FALSE, queued |-> 0, read |-> FALSE,
             cut |-> FALSE, final |-> FALSE, started |-> FALSE, writes |-> 0, stale |-> 0,
             drained |-> FALSE, delivered |-> FALSE, restarted |-> FALSE, event |-> <<>>]
Done == s.restarted /\ s.stale=1
ChooseMode == /\ s.mode=0 /\ \E m \in 1..3: s'=[s EXCEPT !.mode=m, !.event= <<0,m>>]
Chunk == /\ s.mode>0 /\ ~s.held /\ ~s.cut
         /\ s'=[s EXCEPT !.held=TRUE, !.event= <<1>>]
Queue == /\ s.held /\ ~s.cut /\ s.queued<3
         /\ s'=[s EXCEPT !.queued=@+1, !.event= <<s.queued+2>>]
Read == /\ s.held /\ ~s.read /\ ~s.cut
        /\ s'=[s EXCEPT !.read=TRUE, !.event= <<5>>]
Cut == /\ s.queued=3 /\ s.read /\ ~s.cut
       /\ s'=[s EXCEPT !.cut=TRUE, !.event= <<6,s.mode>>]
Return == /\ s.cut /\ s.mode#3 /\ s.held
          /\ s'=[s EXCEPT !.held=FALSE, !.final=TRUE, !.event= <<7>>]
StartGroup == /\ s.final /\ s.queued=3 /\ ~s.started
              /\ s'=[s EXCEPT !.started=TRUE, !.event= <<13>>]
Commit == /\ s.started /\ s.queued=3
          /\ s'=[s EXCEPT !.queued=0, !.writes=2, !.stale=1, !.event= <<8>>]
Drain == /\ s.writes=2 /\ ~s.drained
         /\ s'=[s EXCEPT !.drained=TRUE, !.event= <<12>>]
Deliver == /\ s.mode=1 /\ s.drained /\ ~s.delivered
           /\ s'=[s EXCEPT !.delivered=TRUE, !.event= <<9>>]
Restart == /\ s.cut /\ ~s.restarted /\ (s.mode=3 \/ (s.drained /\ (s.mode=2 \/ s.delivered)))
           /\ s'=[s EXCEPT !.held=FALSE, !.queued=0, !.restarted=TRUE, !.event= <<10,s.writes,s.stale>>]
Recover == /\ s.restarted /\ s.stale=0
           /\ s'=[s EXCEPT !.stale=1, !.event= <<11>>]
Step == ChooseMode \/ Chunk \/ Queue \/ Read \/ Cut \/ Return \/ StartGroup \/ Commit \/ Drain \/ Deliver \/ Restart \/ Recover
Next == Step \/ (Done /\ UNCHANGED s)
Ordered == /\ (s.started => s.final /\ ~s.held)
           /\ (s.writes>0 => s.started /\ s.stale=1) /\ (s.final => s.mode#3)
Durable == s.restarted => ~s.held /\ s.queued=0 /\ s.writes=(IF s.mode=3 THEN 0 ELSE 2)
====
