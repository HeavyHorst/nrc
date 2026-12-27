---- MODULE Deep ----
EXTENDS MC, TLC
VARIABLES steps, served, restored

DeepInit == /\ Init /\ steps = 0
            /\ served = [i \in Queues |-> 0] /\ restored = served

\* Sample the pressure workload without polling completely idle lanes.
Busy(l) == (\E i \in Queues : Lane(i) = l /\ s.q[i] > 0) /\ Scan(l)
DeepNext ==
    \* Report the selected state, not each candidate successor TLC checks.
    /\ IF steps % 1000 = 0 THEN PrintT(<<"deep", steps, served, restored>>) ELSE TRUE
    /\ Begin \/ Busy(1) \/ Busy(2) \/ (\E i \in Queues : Reject(i) \/ Recover(i))
    /\ s' # s
    /\ steps' = steps + 1
    /\ served' = [i \in Queues |-> served[i] + (IF s.q'[i] < s.q[i] THEN 1 ELSE 0)]
    /\ restored' = [i \in Queues |-> restored[i] + (IF i \in s.retry \ s'.retry THEN 1 ELSE 0)]

Balance == ~s.started \/ (\A i \in Queues : s.q[i] + served[i] = Window(i) + restored[i])

\* Negative control: after prolonged contention, drop a refused replacement.
LostRetry(i) == /\ i \in s.retry
                /\ s' = [s EXCEPT !.retry = @ \ {i}, !.q[i] = IF steps >= 1000 THEN @ ELSE @+1]
====
