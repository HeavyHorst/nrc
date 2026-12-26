---- MODULE Admission ----
EXTENDS Naturals
VARIABLES used, phase
vars == <<used,phase>>
Init == used=48 /\ phase="tick"
Tick == /\ phase="tick"
        /\ phase'=IF used=48 THEN "drain" ELSE "admitted"
        /\ used'=IF used=48 THEN used ELSE used+1
Drain == phase="drain" /\ used'=used-32 /\ phase'="refill"
Refill == phase="refill" /\ used' \in 16..48 /\ phase'="tick"
Next == Tick \/ Drain \/ Refill
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Progress == <>(phase="admitted")
Opportunity == <>(phase="tick" /\ used<48) => Progress
====
