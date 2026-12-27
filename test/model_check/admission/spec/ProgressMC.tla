---- MODULE ProgressMC ----
EXTENDS MC

\* Finite fixture: the caller keeps issuing enabled attempts and draining
\* completions; runnable lanes eventually publish. No fairness per request:
\* other jobs can only overtake finitely often, including one stream requeue.
Driver == Close \/ Check \/ (\E j \in Jobs : Attempt(j))
Lane == \E j \in Jobs : Publish(j)
Drain == \E j \in Jobs : Receive(j) \/ Release(j)
Run == Init /\ [][Next]_vars /\ WF_vars(Driver) /\ WF_vars(Lane)
Fair == Run /\ WF_vars(Drain)

Returns == \A j \in Jobs : (j \in Live) ~> (j \in s.released)
Complete == <>Done

\* Mode 4: the retry was refused while holding the final stream chunk.
\* The reader is already gone. Only Release(1) can enable attempt 6.
Blocked == Mode = 4 /\ s.n = 5 /\ s.second /\ s.reason = 3 /\ s.held = {1}
           /\ 2 \in s.released /\ 1 \in Live
Unreachable == ~Blocked
Progress == Blocked ~> (1 \in s.released /\ 6 \in s.accepted)
\* Same Next; withhold only the worker's final return at this pressure point.
Starved == Run /\ WF_vars(~Blocked /\ Drain)
====
