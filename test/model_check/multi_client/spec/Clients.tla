---- MODULE Clients ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
\* Caches hold commit ranks, not title numbers. Only the first three race.
Init == s = [order |-> <<>>, todo |-> 1..3, db |-> 0, a |-> 0, b |-> 0,
             event |-> 0, seen |-> {}, lateRead |-> FALSE, lateAck |-> FALSE]
Write(i) == /\ i \in s.todo
            /\ s' = [s EXCEPT !.order = Append(@,i), !.todo = @ \ {i},
                     !.db = @+1, !.a = s.db+1, !.b = s.db+1]
Mark(e,a,b,d) == /\ e \notin s.seen
                 /\ s' = [s EXCEPT !.event = e, !.seen = @ \cup {e},
                          !.a = a, !.b = b, !.db = d,
                          !.lateRead = @ \/ (e = 11 /\ s.db = 4),
                          !.lateAck = @ \/ (e = 14 /\ s.db = 6)]
Action == \/ \E i \in s.todo : Write(i)
          \/ s.todo = {} /\ Mark(10,s.a,s.b,s.db)
          \/ 10 \in s.seen /\ Mark(11,IF s.a > 3 THEN s.a ELSE 3,s.b,s.db)
          \/ 10 \in s.seen /\ Mark(12,4,4,4)
          \/ {11,12} \subseteq s.seen /\ Mark(13,s.a,5,5)
          \/ 13 \in s.seen /\ Mark(14,IF s.a > 5 THEN s.a ELSE 5,s.b,s.db)
          \/ 13 \in s.seen /\ Mark(15,6,6,6)
          \/ {14,15} \subseteq s.seen /\ Mark(16,s.a,0,s.db)
          \/ 16 \in s.seen /\ Mark(17,8,s.b,8)
          \/ 17 \in s.seen /\ Mark(18,s.a,s.db,s.db)
Next == Action \/ UNCHANGED s
Title(rank) == IF rank \in 1..3 THEN s.order[rank] ELSE rank
Observation == <<s.event,Title(s.a),Title(s.b)>>
\* Only the three race merges have a matching SQLite row transition.
Reading == IF s.event=0 THEN <<0,s.order[Len(s.order)],s.a,s.b,s.db>>
           ELSE <<s.event,0,s.a,s.b>>
Done == s.seen = 10..18
FreshRead == s.event = 11 => s.a = s.db
FreshAck == s.event = 14 => s.a = s.db
Offline == s.event \in {16,17} => s.b = 0
Converged == Done => s.a = s.db /\ s.b = s.db /\ s.db = 8
NoBothLate == ~(Done /\ s.lateRead /\ s.lateAck)
====
