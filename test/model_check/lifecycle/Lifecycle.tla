---- MODULE Lifecycle ----
EXTENDS Integers
CONSTANT Fault
VARIABLES last, phase, failSend, obs
vars == <<last, phase, failSend, obs>>
Observed == obs
Init == /\ phase = "open" /\ last = "Init" /\ failSend = FALSE
        /\ obs = [pins |-> 2, sends |-> 1, receives |-> 1, closes |-> 0,
                  callbacks |-> 0, errors |-> 0, retained |-> TRUE, mapped |-> TRUE]

Partial == /\ last = "Init" /\ failSend' \in BOOLEAN
           /\ last' = IF failSend' THEN "PartialError" ELSE "Partial"
           /\ UNCHANGED <<phase, obs>>

Begin == /\ phase = "open" /\ phase' = "closing" /\ last' = "Start_Close"
         /\ obs' = [obs EXCEPT !.pins = @ + 1, !.mapped = FALSE]
         /\ UNCHANGED failSend

\* One pin retires now; the final remaining pin is reserved for close.
Submit == IF obs.pins = 2 \/ Fault = "early" THEN 1 ELSE 0
Retire == /\ phase = "closing"
          /\ \/ /\ obs.sends = 1 /\ last' = "Run_Send"
                /\ obs' = [obs EXCEPT !.sends = 0, !.pins = @ - 1, !.callbacks = @ + 1,
                            !.errors = IF failSend THEN 1 ELSE 0, !.closes = Submit]
             \/ /\ obs.receives = 1 /\ last' = "Run_Receive"
                /\ obs' = [obs EXCEPT !.receives = 0, !.pins = @ - 1, !.closes = Submit]
          /\ UNCHANGED <<phase, failSend>>

Close == /\ obs.closes = 1 /\ last' = "Run_Close" /\ phase' = "closed"
         /\ obs' = [obs EXCEPT !.closes = 0, !.pins = @ - 1, !.retained = FALSE]
         /\ UNCHANGED failSend
Reuse == /\ phase = "closed" /\ last' = "Install_Replacement" /\ phase' = "reused"
         /\ obs' = [obs EXCEPT !.mapped = TRUE] /\ UNCHANGED failSend
Step == Partial \/ Begin \/ Retire \/ Close \/ Reuse
Done == phase = "reused"
Next == Step \/ (Done /\ UNCHANGED vars)

CloseBarrier == obs.closes = 1 => obs.sends + obs.receives = 0
Pins == obs.pins = obs.sends + obs.receives + (IF phase = "closing" THEN 1 ELSE 0)
Lifetime == /\ obs.retained = (obs.pins > 0)
            /\ obs.mapped = (phase \in {"open", "reused"})
Observer == obs.callbacks + obs.sends = 1 /\ obs.errors <= obs.callbacks

FailedRetirement == failSend /\ last = "Run_Send" /\ obs.receives = 1
FailedSendHeld == FailedRetirement =>
    /\ obs.errors = 1 /\ obs.callbacks = 1
    /\ obs.retained /\ ~obs.mapped /\ obs.pins = 2 /\ obs.closes = 0
Unreached == ~FailedRetirement
====
