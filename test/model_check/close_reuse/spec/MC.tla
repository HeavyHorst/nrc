---- MODULE MC ----
EXTENDS Match
Next == Arm \/ Ready \/ Detach \/ Collect \/ Unpin \/ Receive \/ Ack \/ Physical \/ Reuse
        \/ Reclaim \/ Check \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Barrier == /\ s.pins = Bit(s.extra)+Bit(s.rx \notin {"none","done"})+Bit(s.state \in {"closing","submitted"})
           /\ s.state = "submitted" => s.pins = 1 /\ s.rx = "done" /\ ~s.extra
           /\ s.fd # "old" => s.state \in {"submitted","gone"}
Isolation == /\ s.active = (IF s.fd = "new" THEN "new" ELSE IF s.state \in {"idle","open"} THEN "old" ELSE "none")
             /\ s.parsed = 0
             /\ Done => Leases(s) = 0 /\ s.pins = 0 /\ s.recycled = Bit(Data)
Progress == <>Done
====
