---- MODULE MC ----
EXTENDS base
\* Model sustained contention without making a particular port fair by assumption.
Scan(l) == \E i \in Queues : Lane(i) = l /\ Visit(i)
Next == StartWork \/ ReturnChunk \/ Scan(1) \/ Scan(2) \/ (\E i \in Queues : Refill(i))
Spec == Init /\ [][Next]_vars /\ WF_vars(StartWork) /\ WF_vars(Scan(1)) /\ WF_vars(Scan(2))
Bound == \A i \in Queues : s.skipped[i] <= 1
Hold == s.spool # 0 => (Stream /\ s.q[Hot] = 1)
Quantum == [][\A i \in Queues : s.q[i] <= s'.q[i]+(IF i <= 2 THEN 32 ELSE 1)]_vars
\* A continuously replenished queue need never become empty. Its head must leave.
Progress == \A i \in Queues :
    IF Rolling THEN ([]<>(s.q[i] = 0)) \/ ([]<> <<s.q'[i] < s.q[i]>>_vars)
    ELSE (s.q[i] > 0 /\ ~Blocked(i)) ~> (s.q[i] = 0 \/ Blocked(i))
Returns == /\ (s.spool = 2) ~> (s.spool = 3)
           /\ (s.spool = 4) ~> (s.spool = 0 /\ s.q[Hot] = 0)
====
