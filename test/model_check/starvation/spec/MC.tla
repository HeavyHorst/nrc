---- MODULE MC ----
EXTENDS Scheduler
VARIABLE gate
vars == <<x,gate>>
Init == Boot /\ gate = FALSE
\* Alternate an arrival opportunity with a worker step. Saturated sockets
\* never stop. Mode 0 permits gaps; mode 1 supplies both drains.
Arrival == /\ gate /\ gate' = FALSE
           /\ IF x.ready > 0 THEN UNCHANGED x
              ELSE \E n \in (IF Mode = 0 THEN 0..63 ELSE 1..63) : Publish(n)
Worker(limit,fifo) == /\ ~gate /\ gate' = (x.phase # "tick")
                      /\ Service(limit) \/ Dispatch(1024,fifo)
Next(limit,fifo) == Arrival \/ Worker(limit,fifo)
Run(limit,fifo) == Init /\ [][Next(limit,fifo)]_vars /\ WF_vars(Next(limit,fifo))
Spec == Run(64,TRUE)
FreshFirst == Run(64,FALSE)
NoDrain == Run(0,TRUE)
Limits == x.ready <= 63 /\ x.carry <= 1 /\ x.batch \in {0,1024}
DatabaseProgress == (x.ready > 0) ~> (x.ready = 0)
SocketProgress == []<>(x.phase = "post" /\ x.batch = 1024 /\ x.oldLeft = 0)
NextTick == [](x.phase = "post" => x.oldLeft = 0)
====
