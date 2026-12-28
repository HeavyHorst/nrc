---- MODULE Graph ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
\* A has three undelivered ACKs. B has already seen the three broadcasts.
View(r,c,e) == <<r,c,c,e,e,e,1>>
Live == View(2,1,1)
Empty == View(0,0,0)
Initials == {[op |-> op, a |-> View(1,0,0), b |-> Live, db |-> Live,
              pending |-> {1,2,3}, remote |-> FALSE, event |-> 0, reply |-> 0,
              dead |-> {}, cut |-> 0] : op \in {1,2}}
Init == s \in Initials
\* Background reads may populate an entry before its mutation is dispatched.
Read == /\ s.dead = {} /\ s.a # s.db
        /\ \E r \in {s.a[1],s.db[1]}, c \in {s.a[2],1}, e \in {s.a[4],1} :
             s' = [s EXCEPT !.a = View(r,c,e), !.event = 5, !.reply = 0]
\* Remote folds the peer mutation and the entire broadcast/reply sequence
\* into one edge. Only the two cache boundaries and the post-dispatch DB
\* snapshot are matched, not intermediate cache states or commit timing.
Remote == /\ ~s.remote
          /\ LET del == s.op = 2
                 peer == IF del THEN View(0,0,0) ELSE [s.b EXCEPT ![1] = 3]
             IN s' = [s EXCEPT !.remote = TRUE, !.event = 4, !.reply = 0,
                      !.cut = 3 - Cardinality(s.pending), !.dead = IF del THEN {1,2,3} ELSE {},
                      !.db = IF del THEN Empty ELSE View(3,1,1), !.b = peer,
                      !.a = IF del THEN Empty ELSE [s.a EXCEPT ![1] = 3]]
Ack == \E i \in s.pending :
         LET old == i = 1 /\ s.a[1] > 2
             skip == i \in s.dead \/ old
             cache == CASE skip -> s.a
                        [] ~skip /\ i = 1 -> [s.a EXCEPT ![1] = 2]
                        [] ~skip /\ i = 2 -> [s.a EXCEPT ![2] = 1, ![3] = 1]
                        [] ~skip /\ i = 3 -> [s.a EXCEPT ![4] = 1, ![5] = 1, ![6] = 1]
         IN s' = [s EXCEPT !.a = cache, !.pending = @ \ {i}, !.event = i,
                  !.reply = IF i \in s.dead THEN 0 ELSE IF i = 1 THEN cache[1] ELSE 1]
Action == Read \/ Remote \/ Ack
Next == Action \/ UNCHANGED s
Done == s.remote /\ s.pending = {}
Observation == <<s.op,s.event,s.reply>> \o s.a
RemoteSample == s.b \o [k \in 1..3 |-> IF k \in s.dead THEN 1 ELSE 0] \o <<s.db[1],s.db[2],s.db[4]>>
Final == <<s.cut>> \o s.a \o s.b \o s.db
Deleted == s.remote /\ s.op = 2 => s.a = Empty
Fresh == s.remote /\ s.op = 1 => s.a[1] = 3
Peer == s.b = s.db
Callback == s.event \in 1..3 => s.reply = (IF s.db = Empty THEN 0 ELSE IF s.event = 1 THEN s.db[1] ELSE 1)
Converged == Done => s.a = s.db
NoLateDelete == ~(Done /\ s.op = 2 /\ s.cut = 0)
NoLateEdit == ~(Done /\ s.op = 1 /\ s.cut = 0 /\ s.event = 1)
====
