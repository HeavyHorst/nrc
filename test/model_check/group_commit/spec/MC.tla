---- MODULE MC ----
EXTENDS base
Next == (\E j \in Jobs : Submit(j) \/ Take(j) \/ Stage(j) \/ Execute(j) \/ Seal(j) \/ Finalize(j) \/ Commit(j)
         \/ Rollback(j) \/ Resolve(j) \/ Finish(j) \/ Publish(j) \/ Receive(j) \/ Release(j)
         \/ Observe(j) \/ Check(j)) \/ (Done /\ UNCHANGED vars)

\* Oracle: derive expected survivors from fixture and group boundaries, never rc.
Survive(g) == IF 2 \notin g \/ Mode = 6 THEN g ELSE IF Mode \in {0,2} THEN g \ {2} ELSE {}
Durable == \A g \in s.groups : s.rows \cap g = Survive(g)
Isolation == s.rows \cap s.staged = {} /\ (s.writer \notin {"resolve","finish","post"} => s.rows \subseteq s.decided)
AbortBoundary == Mode \in {3,5} => (\A g \in s.groups : ~({2,3} \subseteq g))
NoEarlyResult == (s.published \cap Writes) \subseteq s.decided /\ (1..s.finished \cap Writes) \subseteq s.decided
AtomicResults == \A j \in s.published \cap Writes :
    /\ (s.status[j] = OK) = (j \in s.rows)
    /\ (j \in s.frames) = (j \in s.rows)
ReaderBarrier == s.reader # "idle" => (s.decided = Writes /\ s.found = (1 \in s.rows))
Drained == Done => (s.published = Jobs /\ s.released = 4 /\ s.staged = {} /\ s.rows = s.frames)
====
