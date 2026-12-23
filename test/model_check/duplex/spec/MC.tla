---- MODULE MC ----
EXTENDS Duplex
vars == <<s>>
Next == Supply(Depth-s.tx) \/ (\E b \in Buffers : Select(b)) \/ Begin(FALSE)
        \/ (\E b \in Buffers : Receive(b)) \/ Returned(s.held) \/ Recycle(s.held)
        \/ Send(RunLength) \/ End
Spec == Boot /\ [][Next]_vars /\ WF_vars(Next)
Queued == {s.rx[i] : i \in DOMAIN s.rx}
Held == IF s.held = None THEN {} ELSE {s.held}
Ownership == /\ s.free \cup Queued \cup Held = Buffers
             /\ Cardinality(s.free)+Len(s.rx)+Cardinality(Held) = 2
             /\ (s.held # None) = (s.phase \in {"inside","returned"})
Budget == s.left <= Limit /\ s.left <= Pending /\ s.tx <= Depth
AfterReturn == [][s'.event = "recycle" => s.event = "returned"]_vars
Reuse == \A b \in Buffers : (b \notin s.free) ~> (b \in s.free)
BothClasses == []<>(s.event = "tx") /\ []<>(s.event = "rx")
====
