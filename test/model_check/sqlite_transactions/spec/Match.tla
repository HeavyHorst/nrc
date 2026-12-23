---- MODULE Match ----
EXTENDS base
Mask(ids) == (IF 2 \in ids THEN 1 ELSE 0) + (IF 3 \in ids THEN 2 ELSE 0)
Matches(t,e,j) ==
    /\ t = (IF j \in Writers THEN 1 ELSE 2)
    /\ e.key = <<"1","1","2","4294967297">>[j]
    /\ e.sequence = (IF j = 2 THEN 2 ELSE 1)
    /\ e.status = 0
    /\ e.rows_before = Cardinality(views'[j]) /\ e.rows_after = Cardinality(views'[j])
    /\ e.ids_before = Mask(views'[j]) /\ e.ids_after = Mask(views'[j])
====
