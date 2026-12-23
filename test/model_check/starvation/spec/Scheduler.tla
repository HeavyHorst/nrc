---- MODULE Scheduler ----
EXTENDS Naturals, Sequences
CONSTANT Mode
VARIABLE x
Boot == x = [phase |-> "pre", ready |-> 0, carry |-> 0, rx |-> 1, oldLeft |-> 0, batch |-> 0]
Publish(n) == /\ x.ready+n <= 63 /\ x' = [x EXCEPT !.ready = @+n]
Service(limit) == /\ x.phase \in {"pre","post"}
         /\ LET used == IF x.ready < limit THEN x.ready ELSE limit IN
            x' = [x EXCEPT !.ready = @-used, !.phase = IF @ = "pre" THEN "tick" ELSE "pre"]
Drain == Service(64)
\* One provided-buffer receive at startup. The ordinary queue is FIFO,
\* so its previous tail is ahead of all newly retired sends.
Dispatch(fresh,fifo) ==
    /\ x.phase = "tick"
    /\ LET available == x.carry+fresh+x.rx
           batch == IF available < 1024 THEN available ELSE 1024
           sends == batch-x.rx
           old == IF fifo THEN (IF sends < x.carry THEN sends ELSE x.carry)
                  ELSE IF sends > fresh THEN sends-fresh ELSE 0
       IN x' = [x EXCEPT !.phase = "post", !.batch = batch, !.rx = 0,
                !.carry = available-batch, !.oldLeft = x.carry-old]
Tick(fresh) == Dispatch(fresh,TRUE)
====
