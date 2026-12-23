---- MODULE MC ----
EXTENDS base
Next == (\E j \in Jobs : Attempt(j) \/ Publish(j) \/ Receive(j) \/ Release(j))
        \/ Close \/ Check \/ (Done /\ UNCHANGED vars)

\* Reconstruct demand from identities, independently of the implementation counters.
Live == s.accepted \ s.released
Cost(S) == Cardinality(S)*(IF Mode = 3 THEN 4*MiB ELSE MiB) +
           Cardinality(S \cap (CASE Mode = 1 -> {2,7} [] Mode = 3 -> {2} [] OTHER -> {}))
Own(k) == {i \in Live : Keys[i] = k}
Balance == /\ s.slots = Cardinality(Live) /\ s.bytes = Cost(Live)
           /\ s.writers = Cardinality(Live \cap W) /\ s.wb = Cost(Live \cap W)
           /\ \A k \in 0..6 : /\ s.count[k] = Cardinality(Own(k)) /\ s.cost[k] = Cost(Own(k))
                               /\ s.wc[k] = Cardinality(Own(k) \cap W)
Ownership == /\ Live = s.pending \cup s.posted \cup s.held
             /\ Cardinality(Live) = Cardinality(s.pending)+Cardinality(s.posted)+Cardinality(s.held)
Stream == Mode = 4 =>
    /\ 1 \in s.released => (s.second /\ s.n >= 5)
    /\ s.n \in {4,5} => s.reason = 3
    /\ s.n = 6 => s.reason = 0
    /\ s.n = 7 => s.reason = 1
Limits == /\ Cardinality(Live) <= Cap /\ Cost(Live) <= Budget
          /\ Cardinality(Live \cap W) <= WriterCap /\ Cost(Live \cap W) <= WriterBudget
          /\ \A k \in 1..6 : Cardinality(Own(k)) <= 4 /\ Cost(Own(k)) <= 8388608
\* Test whether adding the candidate would breach a contract, including headroom.
Fits(j) == LET k == Keys[j] after == Live \cup {j} writers == after \cap W IN
    /\ ~s.closed /\ Cardinality(after) <= Cap /\ Cost(after) <= Budget
    /\ Cardinality(writers) <= WriterCap /\ Cost(writers) <= WriterBudget
    /\ k # 0 => (Cardinality(Own(k)) < 4 /\ Cost(Own(k) \cup {j}) <= 8388608)
    /\ (Mode \in {0,1,4,5} /\ j \in W /\ k # 0 /\ Own(k) \cap W # {}) =>
       (Cardinality(writers) <= (IF Mode = 4 THEN 1 ELSE WriterCap \div 2) /\ 2*Cost(writers) <= WriterBudget)
Admission == [][(s'.n # s.n) => ((s'.n \in s'.accepted) = Fits(s'.n))]_vars
\* Independent expected refusals for the initial burst (0 accepted).
BurstReasons == s.n \in 1..Burst => s.reason =
    (CASE Mode = 0 -> <<0,0,2,0,0,3,0,3>> [] Mode = 1 -> <<0,2,0,0,0,3,0,3>>
      [] Mode = 2 -> <<0,0,0,0,2,0,0,0,0,0>> [] Mode = 3 -> <<0,2,0,0,0,3>>
      [] Mode = 4 -> <<0,0,3>> [] OTHER -> <<0,0,0,0,0,3>>)[s.n]
====
