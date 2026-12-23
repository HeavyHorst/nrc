---- MODULE MC ----
EXTENDS base
Next == (\E j \in Jobs : Stage(j) \/ Fail(j) \/ Rollback(j) \/ Commit(j) \/ Snapshot(j)
         \/ Discard(j) \/ Restart(j)
         \/ Reread(j) \/ Result(j) \/ Receive(j) \/ Observe(j) \/ Retry(j) \/ Release(j) \/ Check(j))
        \/ (Done /\ UNCHANGED vars)
Invisible == s.rows # 1 /\ s.snapshot \in {0,4}
CleanWriter == 1 \in s.resolved => s.discarded = (Mode = 10) /\ s.staged # 1
Persisted == s.restarted => s.rows = 2 /\ s.resolved = Jobs /\ s.pending = {}
NoFailedAck == 1 \in s.resolved => 1 \notin s.frames /\ 1 \in s.failed
Recovery == 2 \in s.resolved => s.rows = 2 /\ s.frames = {2} /\ s.staged = 0
Drained == Done => s.pending = {} /\ s.resolved = Jobs /\ s.readAgain /\ s.snapshot = 0
====
