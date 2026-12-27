---- MODULE ProgressMC ----
EXTENDS MC

\* Mode 0. At most one live request per lane. Delivery requires each
\* active interval to end; only Deliver can end it, before the next Refill.
\* Progress additionally requires infinitely many deliveries on both lanes.
Fair == Spec
Trigger == 1 \in s.todo /\ s.last = 2
Unreachable == ~Trigger
\* Remove weak fairness only for Publish(1). The worker and producer 2
\* can keep cycling while the first lane's publication never starts.
Starved == Init /\ [][Next]_vars /\ WF_vars(Producer(2)) /\ WF_vars(Worker)
           /\ WF_vars(Claim(1) \/ Write(1))
ReachNext == Next
====
