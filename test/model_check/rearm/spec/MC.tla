---- MODULE MC ----
EXTENDS base
\* Reuse the lane identity forever, or drain after six requests per lane.
Replace == IF s.last = 0 THEN FALSE ELSE Mode = 0 \/ s.ids[s.last] <= 10
Producer(j) == Publish(j) \/ Claim(j) \/ Write(j)
\* Mode 2 leaves the worker running after the final delivery, without a join.
Boundary == CASE Replace -> IF Mode = 0 THEN Refill(s.last,s.last) ELSE Step("refill",s.last)
              [] Mode = 1 /\ s.active = {} /\ ~s.joined -> Join
              [] OTHER -> Drain
Worker == Boundary
          \/ Clear \/ (\E j \in 0..2 : Scan(j)) \/ Claim(3) \/ Write(3) \/ Poll
          \/ (\E j \in Lanes : Pop(j)) \/ Deliver(First) \/ Sample \/ Check
Settled == Waiting /\ s.active = {} /\ Idle /\ s.fd = 0 /\ ~s.pending
Next == Producer(1) \/ Producer(2) \/ Worker \/ ((Done \/ (Mode = 2 /\ Settled)) /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Producer(1)) /\ WF_vars(Producer(2)) /\ WF_vars(Worker)
Ownership == /\ s.active = s.todo \cup s.q \cup {s.list[i] : i \in DOMAIN s.list}
             /\ Cardinality(s.active) = Cardinality(s.todo) + Cardinality(s.q) + Len(s.list)
NoLostWake == Waiting /\ (s.q # {} \/ s.list # <<>>) => s.fd > 0 \/ ~Idle
Quiet == Waiting /\ s.joined => Settled /\ s.ids = <<11,12>>
Delivery == \A j \in Lanes : (j \in s.active) ~> (j \notin s.active)
Progress == IF Mode = 0 THEN (\A j \in Lanes : []<>(s.last = j))
            ELSE IF Mode = 1 THEN <>Done ELSE <>[]Settled
====
