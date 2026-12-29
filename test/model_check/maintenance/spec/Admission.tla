---- MODULE Admission ----
EXTENDS Naturals
VARIABLES used, phase
CONSTANT RetryOnRelease, BytePressure, FrameReserve
vars == <<used,phase>>
\* Two small writes fill the byte budget with six slots still free. Scale
\* the fixed envelope and result allowance to two units each, payload to one.
Capacity == IF BytePressure THEN 2 ELSE 48
Fits == IF BytePressure THEN (Capacity-used)*3 >= (IF FrameReserve THEN 4 ELSE 2)
        ELSE used<Capacity
Init == used=Capacity /\ phase="tick"
Tick == /\ phase \in {"tick", "retry"}
        /\ phase'=IF Fits THEN "admitted" ELSE IF phase="retry" THEN "refill" ELSE "drain"
        /\ used'=IF Fits THEN used+1 ELSE used
\* Release and retry run on the same worker before another socket refill.
\* Without retry the full group can drain before the next timer attempt.
Drain == /\ phase="drain"
         /\ used'=IF RetryOnRelease THEN used-1 ELSE used-32
         /\ phase'=IF RetryOnRelease THEN "retry" ELSE "refill"
Refill == phase="refill" /\ used' \in used..Capacity /\ phase'="tick"
Next == Tick \/ Drain \/ Refill
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Progress == <>(phase="admitted")
\* Only checked on the fixed slot and byte configurations. Both historical
\* counterexamples must still take Refill to close their starvation cycle.
NoRefill == ~ENABLED Refill
====
