---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
Pair == Mode = 4
Readers == IF Pair THEN {1} ELSE {1,4}
Writers == IF Pair THEN {3} ELSE {2,3}
Jobs == Readers \cup Writers
VARIABLES history, committed, views
vars == <<history, committed, views>>
EmptyViews == [j \in Jobs |-> {}]
Init == /\ history = <<>> /\ committed = {} /\ views = EmptyViews
Seen(j) == j \in {history[i] : i \in DOMAIN history}
Done == Len(history) = Cardinality(Jobs)

\* Serialize at the snapshot (reader) or the commit (writer). A writer
\* sees its own row even though other connections cannot see it yet.
Step(op,j) ==
    /\ op = "execute" /\ j \in Jobs /\ ~Seen(j)
    /\ j \in {2,4} => Seen(1)
    /\ history' = Append(history,j)
    /\ committed' = IF j \in Writers THEN committed \cup {j} ELSE committed
    /\ views' = [views EXCEPT ![j] = committed']
====
