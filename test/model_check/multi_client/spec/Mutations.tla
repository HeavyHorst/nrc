---- MODULE Mutations ----
EXTENDS Naturals, Sequences
VARIABLE s
\* Tens digit = title suffix, units = status + 1. Zero means absent.
Update == 131
Delete == 132
Move == 133
Local(v,op) == IF v = 0 THEN 0 ELSE IF op = Update THEN 20 + (v % 10) ELSE 10*(v \div 10)+2
Remote(v,op) == CASE op = Update -> 33 [] op = Delete -> 0 [] op = Move -> 10*(v \div 10)+3
Initials == { [l |-> l, r |-> r, db |-> 11, a |-> 11, b |-> 11, local |-> FALSE,
               remote |-> FALSE, ack |-> 0, ackRank |-> 0, cacheRank |-> 0,
               mode |-> 0, before |-> 0, after |-> 0, peer |-> <<>>,
               refresh |-> FALSE, reply |-> 0, settled |-> FALSE]
              : l \in {Update,Move}, r \in {Update,Move,Delete} }
Init == s \in Initials
Commit == /\ ~s.local
          /\ s' = [s EXCEPT !.local = TRUE, !.db = Local(@,s.l), !.b = Local(@,s.l),
                    !.peer = IF s.db = 0 THEN @ ELSE Append(@,IF s.l = Move THEN 1 ELSE Local(s.db,s.l)),
                    !.ack = Local(s.db,s.l), !.ackRank = IF s.remote THEN 2 ELSE 1]
Broadcast == /\ ~s.remote
             /\ LET mode == IF ~s.local THEN 2 ELSE IF s.settled THEN 0 ELSE 1
                    db == Remote(s.db,s.r)
                IN \E cache \in {Remote(s.a,s.r),db} :
                     s' = [s EXCEPT !.remote = TRUE, !.db = db, !.mode = mode,
                           !.peer = Append(@,IF s.r = Move THEN 2 ELSE db),
                           !.cacheRank = IF s.local THEN 2 ELSE 1,
                           !.b = Remote(@,s.r), !.a = cache, !.before = cache, !.after = cache]
Result(v) == IF s.l = Update THEN v ELSE v % 10
Deliver == /\ s.local /\ ~s.settled /\ ~s.refresh
           /\ LET gone == s.remote /\ s.r = Delete
                  ambiguous == s.remote /\ ~gone /\ (s.l = Move \/ s.r = Move)
                  stale == s.cacheRank > s.ackRank /\ s.l = Update /\ s.r = Update
                  cache == IF gone \/ ambiguous \/ stale THEN s.a ELSE s.ack
              IN s' = [s EXCEPT !.a = cache, !.refresh = ambiguous, !.settled = ~ambiguous,
                        !.after = IF s.mode = 1 THEN cache ELSE @,
                        !.reply = IF ambiguous THEN 0 ELSE Result(cache)]
Read == /\ s.refresh
        /\ s' = [s EXCEPT !.a = s.db, !.reply = Result(s.db), !.settled = TRUE, !.refresh = FALSE]
Action == Commit \/ Broadcast \/ Deliver \/ Read
Next == Action \/ UNCHANGED s
Done == s.remote /\ s.settled
Observation == <<s.l,s.r,s.mode,s.before,s.after,s.a,s.b,s.reply,s.db>> \o s.peer
\* Held local update, then remote move, ambiguous ACK and its correlated read.
Reading == CASE ~s.remote -> <<s.l,s.ack,s.b,s.db,s.a>> \o s.peer
             [] ~s.local -> <<s.r>>
             [] s.refresh \/ s.settled -> <<s.a,IF s.refresh THEN 1 ELSE 0,s.reply>>
             [] OTHER -> <<s.r,s.a,s.b>>
Deleted == s.db = 0 => s.a = 0 /\ s.b = 0
NoRegression == s.mode = 1 => s.after = s.before
Converged == Done => s.a = s.db /\ s.b = s.db
Callback == Done => s.reply = Result(IF s.mode = 0 THEN s.ack ELSE s.db)
NoRefresh == ~s.refresh
NoLateDelete == ~(Done /\ s.mode = 1 /\ s.r = Delete /\ s.ack # 0)
====
