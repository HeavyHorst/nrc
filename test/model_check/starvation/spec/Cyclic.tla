---- MODULE Cyclic ----
EXTENDS ProgressMC, TLC

\* Count database items and sends, excluding the initial receive.
VARIABLES steps, issued, served
DeepInit == Init /\ steps = 0 /\ issued = <<0,0>> /\ served = <<0,0>>
DeepNext ==
    /\ IF steps % 1000 = 0 THEN PrintT(<<"cyclic", steps, issued, served>>) ELSE TRUE
    /\ ReachNext
    /\ steps' = steps + 1
    /\ issued' = <<issued[1] + (IF gate THEN x'.ready ELSE 0),
                   issued[2] + (IF ~gate /\ x.phase = "tick" THEN 1024 ELSE 0)>>
    /\ served' = <<served[1] + (IF ~gate /\ x.phase # "tick" THEN x.ready ELSE 0),
                   served[2] + (IF ~gate /\ x.phase = "tick" THEN x'.batch-x.rx ELSE 0)>>
Balance == issued = <<served[1]+x.ready, served[2]+x.carry>> /\ x.oldLeft = 0
====
