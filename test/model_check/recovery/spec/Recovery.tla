---- MODULE Recovery ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
Buffers == {0,1}
Init == s = [live |-> {}, kernel |-> {}, done |-> {}, rx |-> <<>>, ordinary |-> <<>>,
             free |-> Buffers, last |-> FALSE, cancel |-> FALSE, queued |-> FALSE,
             retries |-> 0, returned |-> 0, terminal |-> "none",
             calls |-> [j \in 1..5 |-> 0], invoking |-> 0]
Ids == {s.rx[i].id : i \in DOMAIN s.rx}
Busy == {s.rx[i].bid : i \in DOMAIN s.rx}
\* 1 and 2 hold the ring, 3 is the target, 4 takes the first freed slot,
\* 5 verifies recovery on the same socket, 6 is the asynchronous cancel.
Submit(j) ==
    /\ j \notin (s.live \cup s.done) /\ s.kernel = {}
    /\ CASE j = 1 -> Mode # 3 /\ s.live = {}
         [] j = 2 -> Mode # 3 /\ Ids = {1}
         [] j = 3 -> Mode = 3 \/ Ids = {1,2}
         [] j = 4 -> Mode = 4 /\ 1 \in s.done /\ s.retries = 0
         [] j = 5 -> 3 \in s.done /\ s.live = {}
    /\ s' = [s EXCEPT !.live = @ \cup {j}, !.kernel = {j}]
Cancel ==
    /\ ~s.cancel /\ 3 \in s.live /\ 3 \notin s.done
    /\ CASE Mode = 1 -> s.ordinary = <<3>>
         [] Mode = 2 -> 3 \in Ids
         [] Mode = 3 -> 3 \in s.kernel
         [] OTHER -> FALSE
    /\ s' = [s EXCEPT !.live = @ \cup {6}, !.kernel = @ \cup {6}, !.cancel = TRUE]
Resubmit == /\ s.queued
            /\ s' = [s EXCEPT !.kernel = @ \cup {3}, !.queued = FALSE]
Data(j,b) == /\ j \in s.kernel /\ j # 6 /\ ~(Mode = 3 /\ j = 3) /\ b \in s.free
             /\ s' = [s EXCEPT !.kernel = @ \ {j}, !.free = @ \ {b},
                      !.rx = Append(@,[id |-> j, bid |-> b])]
Ordinary(op,j) ==
    /\ j \in s.kernel
    /\ CASE op = "empty" -> j = 3 /\ s.free = {}
         [] op = "aborted" -> j = 3 /\ Mode = 3 /\ s.cancel
         [] op = "ack" -> j = 6 /\ Mode = 3
         [] op = "late" -> j = 6 /\ Mode # 3
    /\ s' = [s EXCEPT !.kernel = @ \ {j}, !.ordinary = Append(@,j)]
PreferRx == Len(s.rx) > 0 /\ (~s.last \/ Len(s.ordinary) = 0)
\* Keep the pressure gates, but let dispatch race the cancel CQE.
CanRun == /\ 3 \in (s.live \cup s.done) /\ ~s.queued
          /\ Mode \notin {1,3} \/ s.cancel
          /\ Mode # 2 \/ 3 \notin Ids \/ s.cancel
          /\ 3 \notin s.kernel \/ Mode = 3
          /\ Mode # 4 \/ s.retries > 0 \/ 1 \notin s.done \/ 4 \in Ids
Release(j) == IF j = 3 /\ 6 \in s.live THEN s.live ELSE s.live \ {j}
Other(j) == CanRun /\ ~PreferRx /\ Len(s.ordinary) > 0 /\ Head(s.ordinary) = j
\* The owner cannot harvest or dispatch another CQE inside a callback.
\* Keep the popped head in the model until release: its buffer is still leased.
Callback(j) == /\ CanRun
               /\ IF PreferRx THEN j = Head(s.rx).id ELSE j = 3 /\ Other(3) /\ s.cancel
               /\ s' = [s EXCEPT !.invoking = j, !.calls[j] = @+1]
Success(j) == /\ s.invoking = j /\ PreferRx /\ j = Head(s.rx).id
              /\ s' = [s EXCEPT !.invoking = 0, !.rx = Tail(@), !.last = TRUE, !.live = Release(j),
                       !.done = @ \cup {j}, !.free = @ \cup {Head(s.rx).bid}, !.returned = @+1,
                       !.terminal = IF j = 3 THEN "data" ELSE @]
Retry == /\ Other(3) /\ ~s.cancel
         /\ s' = [s EXCEPT !.ordinary = Tail(@), !.last = FALSE, !.queued = TRUE, !.retries = @+1]
Error == /\ s.invoking = 3 /\ Other(3) /\ s.cancel
         /\ s' = [s EXCEPT !.invoking = 0, !.ordinary = Tail(@), !.last = FALSE, !.live = Release(3),
                  !.done = @ \cup {3}, !.terminal = "error"]
Retire == /\ Other(6)
          /\ s' = [s EXCEPT !.ordinary = Tail(@), !.last = FALSE,
                   !.live = IF 3 \in s.done THEN @ \ {3,6} ELSE @ \ {6}]
Done == 5 \in s.done /\ s.live = {}
====
