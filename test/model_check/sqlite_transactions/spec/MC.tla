---- MODULE MC ----
EXTENDS base
Next == (\E j \in Jobs : Step("execute",j)) \/ (Done /\ UNCHANGED vars)
Prefix == \A i \in DOMAIN history :
    views[history[i]] = {history[k] : k \in 1..i} \cap Writers
Monotone == Seen(4) => views[1] \subseteq views[4]
Dependency == Seen(2) => Seen(1) /\ 2 \notin views[1]
Durable == Done => committed = Writers
NoSnapshotFirst == history # <<1,3>>
NoCommitFirst == history # <<3,1>>
PairVisibility == Done => views[1] = (IF history[1] = 3 THEN {3} ELSE {})
====
