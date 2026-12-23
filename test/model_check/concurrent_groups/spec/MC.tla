---- MODULE MC ----
EXTENDS base
Next == (\E j \in Jobs : Submit(j) \/ Take(j) \/ Stage(j) \/ Execute(j) \/ Seal(j) \/ Finalize(j)
         \/ Commit(j) \/ Rollback(j) \/ Resolve(j) \/ Finish(j) \/ Publish(j) \/ Receive(j)
         \/ Release(j) \/ Check(j)) \/ (Done /\ UNCHANGED vars)

\* Expected request identities follow the fixture, independently of the lane scan.
Survivors == CASE Mode = 1 -> {1,2,4} [] Mode = 3 -> {1,4} [] OTHER -> Writes
FirstGroup == s.groups # <<>> => Head(s.groups) = (IF Mode < 2 THEN <<2,3,4>> ELSE <<2,3>>)
ReadBeforeWrite == 1 \in Items(s.runs) =>
    5 \in (Items(s.queues[2]) \cup Items(s.delivered)) \/ (s.reader = 5 /\ s.finished[1] > 0)
StreamGate == Mode = 2 /\ (1 \in Items(s.runs) \/ 4 \in Items(s.runs) \/ 7 \in s.reads) =>
    3 \in s.released /\ s.chunk = 2 /\ s.spool = "closed"
FIFO == /\ (1 \in Items(s.delivered) => 5 \in Items(s.delivered))
        /\ (7 \in Items(s.delivered) => 3 \in Items(s.delivered))
        /\ LET writes == SelectSeq(s.delivered,LAMBDA j : j \in Writes) IN writes = SubSeq(s.runs,1,Len(writes))
Results == \A j \in Items(s.delivered) \cap Writes :
    /\ (j \in Survivors) = (j \in s.rows) /\ (j \in s.frames) = (j \in Survivors)
    /\ (j \in s.errors) = (j \notin Survivors)
Credits == s.credits = s.n - Cardinality(s.released)
Drained == Done => /\ s.rows = Survivors /\ s.frames = Survivors /\ Len(s.delivered) = 7
                   /\ s.found = {j \in {6,7} : j-4 \in Survivors}
====
