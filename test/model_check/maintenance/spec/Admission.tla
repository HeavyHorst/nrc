---- MODULE Admission ----
EXTENDS Naturals
VARIABLES used, phase
CONSTANT RetryOnRelease
vars == <<used,phase>>
Init == used=48 /\ phase="tick"
Tick == /\ phase \in {"tick", "retry"}
        /\ phase'=IF used=48 THEN "drain" ELSE "admitted"
        /\ used'=IF used=48 THEN used ELSE used+1
\* Release and retry run on the same worker before another socket refill.
\* Without retry the full group can drain before the next timer attempt.
Drain == /\ phase="drain"
         /\ used'=IF RetryOnRelease THEN used-1 ELSE used-32
         /\ phase'=IF RetryOnRelease THEN "retry" ELSE "refill"
Refill == phase="refill" /\ used' \in 16..48 /\ phase'="tick"
Next == Tick \/ Drain \/ Refill
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Progress == <>(phase="admitted")
====
