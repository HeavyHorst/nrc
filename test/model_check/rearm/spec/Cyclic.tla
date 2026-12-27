---- MODULE Cyclic ----
EXTENDS ProgressMC, TLC

\* Unbounded history counters are confined to random simulation.
VARIABLES steps, issued, served
DeepInit == Init /\ steps = 0 /\ issued = <<1,1>> /\ served = <<0,0>>
DeepNext ==
    /\ IF steps % 1000 = 0 THEN PrintT(<<"cyclic", steps, issued, served>>) ELSE TRUE
    /\ Next
    /\ steps' = steps + 1
    /\ issued' = [j \in Lanes |-> issued[j] + (IF j \in s'.todo \ s.todo THEN 1 ELSE 0)]
    /\ served' = [j \in Lanes |-> served[j] + (IF j \in s.active \ s'.active THEN 1 ELSE 0)]
Balance == \A j \in Lanes : issued[j] = served[j] + (IF j \in s.active THEN 1 ELSE 0)
====
