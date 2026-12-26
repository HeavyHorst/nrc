---- MODULE MC ----
EXTENDS base
\* Model sustained contention without making a particular port fair by assumption.
Scan(l) == \E i \in Queues : Lane(i) = l /\ Visit(i)
\* The pressure workload starts full. A dispatched slot remains charged
\* until its owner releases it and retries the refused replacement.
Begin == IF Mode = 7 THEN ~s.started /\ s' = [s EXCEPT !.started = TRUE, !.q = <<3,3,3,3>>]
         ELSE StartWork
Reject(i) == /\ Mode = 7 /\ s.started /\ s.q[i] < 3
             /\ i \notin s.retry /\ s' = [s EXCEPT !.retry = @ \cup {i}]
Recover(i) == /\ Mode = 7 /\ i \in s.retry
              /\ s' = [s EXCEPT !.retry = @ \ {i}, !.q[i] = @+1]
Next == Begin \/ ReturnChunk \/ Scan(1) \/ Scan(2) \/ (\E p \in {1,2} : Close(p))
        \/ (\E i \in Queues : IF Mode = 7 THEN Reject(i) \/ Recover(i) ELSE Refill(i))
Spec == Init /\ [][Next]_vars /\ WF_vars(Begin) /\ WF_vars(Scan(1)) /\ WF_vars(Scan(2))
        /\ (IF Mode = 7 THEN (\A i \in Queues : WF_vars(Reject(i)) /\ WF_vars(Recover(i))) ELSE TRUE)
Capacity == ~Rolling \/ (\A i \in Queues : s.q[i] <= Window(i))
Recovery == IF Mode = 7 THEN (\A i \in Queues : (i \in s.retry) ~> (i \notin s.retry /\ s.q[i] > 0)) ELSE TRUE
Restored == [][\A i \in s.retry \ s'.retry : s'.q[i] = s.q[i]+1]_vars
Drain == IF Mode = 8 THEN (\A i \in Queues : (Port(i) \in s.closed) ~> (s.q[i] = 0)) ELSE TRUE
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
