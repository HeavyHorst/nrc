---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
MiB == 1048576
Keys == CASE Mode <= 1 -> <<1,1,1,2,3,4,4,5,6,6>>
         [] Mode = 2 -> <<1,1,1,1,1,0,0,0,0,0,1>>
         [] Mode = 3 -> <<1,1,1,2,0,0,1>>
         [] Mode = 4 -> <<1,2,3,3,3,3,4>>
         [] OTHER -> <<1,2,3,4,5,1,1>>
Jobs == DOMAIN Keys
W == CASE Mode <= 1 -> {1,2,3,4,5,6,9,10} [] Mode = 2 -> {1,6}
      [] Mode = 3 -> {1,5} [] Mode = 4 -> Jobs \ {2} [] OTHER -> {1,6,7}
Burst == <<8,8,10,6,3,6>>[Mode+1]
Cap == <<5,12,9,8,2,5>>[Mode+1]
Budget == IF Mode = 1 THEN 5*MiB+1 ELSE 16*MiB
WriterCap == IF Mode \in {0,4,5} THEN Cap-1 ELSE Cap
WriterBudget == IF Mode = 1 THEN 4*MiB ELSE Budget
Charge(j) == (IF Mode = 3 THEN 4*MiB ELSE MiB) +
             (IF (Mode = 1 /\ j \in {2,7}) \/ (Mode = 3 /\ j = 2) THEN 1 ELSE 0)
Min(a,b) == IF a < b THEN a ELSE b
Zero == [k \in 0..6 |-> 0]
Init == s = [n |-> 0, slots |-> 0, bytes |-> 0, writers |-> 0, wb |-> 0,
             count |-> Zero, cost |-> Zero, wc |-> Zero, reason |-> 0,
             accepted |-> {}, pending |-> {}, posted |-> {}, held |-> {}, released |-> {},
             second |-> FALSE, closed |-> FALSE, checked |-> FALSE]

\* workspace_db/executor_linux.odin:269-319. Enum: none, unavailable, connection, worker.
Repeat(j) == (WriterCap < Cap \/ WriterBudget < Budget) /\ j \in W /\ Keys[j] # 0 /\ s.wc[Keys[j]] > 0
Reason(j) ==
    LET k == Keys[j]
        shared == Budget - s.bytes
        port == IF j \in W THEN Min(shared,WriterBudget-s.wb) ELSE shared
        left == IF s.wb >= WriterBudget \div 2 THEN 0 ELSE (WriterBudget \div 2)-s.wb
        repeat == IF Repeat(j) THEN Min(port,left) ELSE port
        available == IF k = 0 THEN repeat ELSE Min(repeat,8*MiB-s.cost[k])
    IN IF s.closed THEN 1
       ELSE IF k # 0 /\ s.count[k] >= 4 THEN 2
       ELSE IF s.slots = Cap \/ (j \in W /\ s.writers >= WriterCap) THEN 3
       ELSE IF Repeat(j) /\ s.writers >= (IF WriterCap < 2 THEN 1 ELSE WriterCap \div 2) THEN 2
       ELSE IF Charge(j) <= available THEN 0
       ELSE IF (Repeat(j) /\ left <= port) \/ (k # 0 /\ 8*MiB-s.cost[k] <= repeat) THEN 2 ELSE 3

\* Fixture issues the burst before draining. Stream retries bracket both returns.
More(j) == Mode = 4 /\ j = 1 /\ ~s.second
CanTry(j) == IF j <= Burst THEN TRUE ELSE IF Mode # 4 THEN s.pending = {} /\ s.posted = {}
             ELSE CASE j = 4 -> s.second [] j = 5 -> 1 \in s.held
                  [] j = 6 -> 1 \in s.released [] OTHER -> s.closed
\* :320-337,404-432. Neither refusal path consumes a slot or publishes work.
Attempt(j) ==
    /\ j = s.n+1 /\ CanTry(j)
    /\ LET r == Reason(j) k == Keys[j] w == IF j \in W THEN 1 ELSE 0 IN
       IF r # 0 THEN s' = [s EXCEPT !.n = j, !.reason = r]
       ELSE s' = [s EXCEPT !.n = j, !.reason = 0, !.accepted = @ \cup {j}, !.pending = @ \cup {j},
          !.slots = @+1, !.bytes = @+Charge(j), !.writers = @+w, !.wb = @+w*Charge(j),
          !.count[k] = @+1, !.cost[k] = @+Charge(j), !.wc[k] = @+w]

\* :675-716. Publication changes ownership, never the port balance.
\* take_lane_job skips blocked keys. Hide readiness across keys and lanes;
\* within a lane, requests for the same key still publish in order.
Publish(j) == /\ j \in s.pending
              /\ \A i \in s.pending : (i < j /\ Keys[i] = Keys[j]) => (i \in W) # (j \in W)
              /\ s' = [s EXCEPT !.pending = @ \ {j}, !.posted = @ \cup {j}]
\* :436-455. Different lanes can reach the worker in either order.
Receive(j) == /\ s.n >= Burst /\ j \in s.posted
              /\ \A i \in s.pending \cup s.posted : i < j => Keys[i] # Keys[j]
              /\ s' = [s EXCEPT !.posted = @ \ {j}, !.held = @ \cup {j}]
\* :459-480. Only a terminal return frees the charge.
Release(j) ==
    /\ j \in s.held /\ s.pending = {} /\ s.posted = {}
    /\ ~(Mode = 4 /\ j = 1 /\ s.second /\ s.n < 5)
    /\ LET k == Keys[j] w == IF j \in W THEN 1 ELSE 0 IN
       IF More(j) THEN s' = [s EXCEPT !.held = @ \ {j}, !.pending = @ \cup {j}, !.second = TRUE]
       ELSE s' = [s EXCEPT !.held = @ \ {j}, !.released = @ \cup {j},
          !.slots = @-1, !.bytes = @-Charge(j), !.writers = @-w, !.wb = @-w*Charge(j),
          !.count[k] = @-1, !.cost[k] = @-Charge(j), !.wc[k] = @-w]
Close == /\ ~s.closed /\ s.n = (IF Mode = 4 THEN 6 ELSE Len(Keys))
         /\ s' = [s EXCEPT !.closed = TRUE]
Check == /\ s.closed /\ s.n = Len(Keys) /\ ~s.checked /\ s.accepted = s.released
         /\ s' = [s EXCEPT !.checked = TRUE]
Done == s.checked /\ s.slots = 0 /\ s.bytes = 0
Step(op,j) == CASE op = "attempt" -> Attempt(j) [] op = "publish" -> Publish(j)
               [] op = "write" -> j = 1 /\ j \in s.pending /\ UNCHANGED s
               [] op = "receive" -> Receive(j) [] op = "release" -> Release(j)
               [] op = "close" -> Close [] op = "check" -> Check
====
