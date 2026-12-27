---- MODULE ProgressMC ----
EXTENDS MC

\* Finite fixture: the worker keeps submitting and draining, runnable lanes
\* get CPU and SQLite calls return. No fairness for optional Observe or for
\* individual jobs: three writes and one read cannot overtake indefinitely.
Worker == \E j \in Jobs : Submit(j) \/ Receive(j) \/ Release(j) \/ Check(j)
Reader == Take(4) \/ Finish(4) \/ Publish(4)
Writer == \E j \in Writes : Take(j) \/ Stage(j) \/ Execute(j) \/ Seal(j) \/ Finalize(j)
                            \/ Commit(j) \/ Rollback(j) \/ Resolve(j) \/ Finish(j) \/ Publish(j)
Run == Init /\ [][Next]_vars /\ WF_vars(Worker) /\ WF_vars(Reader)
Fair == Run /\ WF_vars(Writer)

Decisions == \A j \in Writes : (j <= s.submitted) ~> (j \in s.decided)
Returns == \A j \in Jobs : (j <= s.submitted) ~> (j <= s.released)
Complete == <>Done

\* Mode 1: deferred constraint failed for the full group, reader queued.
\* Only Rollback(1) can advance. Failure must not strand the reader.
Blocked == Mode = 1 /\ s.submitted = 4 /\ s.writer = "rollback"
           /\ Members = Writes /\ s.rc = Constraint /\ s.decided = {}
Unreachable == ~Blocked
Progress == Blocked ~> (s.decided = Writes /\ s.released = 4)
\* Keep Next and all other fairness; allow the writer to stall here alone.
Starved == Run /\ WF_vars(~Blocked /\ Writer)
====
