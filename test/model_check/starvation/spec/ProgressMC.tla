---- MODULE ProgressMC ----
EXTENDS MC

\* Mode 1: each arrival opportunity fills an empty DB queue with 1..63
\* requests. No replacement before it empties, so DatabaseProgress covers
\* every member. Every tick brings 1024 fresh sends; only one tail can
\* survive. Require that particular send to leave, not that carry empties.
ReachNext == Next(64,TRUE)
Fair == Init /\ [][ReachNext]_vars /\ WF_vars(Arrival) /\ WF_vars(Worker(64,TRUE))
Trigger == x.phase = "tick" /\ x.carry = 1 /\ x.ready > 0
Unreachable == ~Trigger
Progress == (x.phase = "tick" /\ x.carry = 1) ~> (x.phase = "post" /\ x.oldLeft = 0)
\* Same fairness and workload, but fresh sends can bypass the tail forever.
Starved == Init /\ [][Next(64,FALSE)]_vars /\ WF_vars(Arrival) /\ WF_vars(Worker(64,FALSE))
====
