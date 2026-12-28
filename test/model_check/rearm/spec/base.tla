---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
Lanes == 1..2
Init == s = [todo |-> Lanes, q |-> {}, list |-> <<>>, ids |-> <<1,2>>,
             active |-> Lanes, last |-> 0, p |-> <<"idle","idle","idle">>,
             fd |-> 0, pending |-> FALSE, joined |-> FALSE, pc |-> "drain"]
\* A result can be released and replaced while the old notification is in flight.
Publish(j) == /\ j \in s.todo /\ s.p[j] = "idle"
              /\ s' = [s EXCEPT !.todo = @ \ {j}, !.q = @ \cup {j}, !.p[j] = "claim"]
Claim(j) == /\ s.p[j] = "claim"
            /\ s' = [s EXCEPT !.pending = TRUE, !.p[j] = IF s.pending THEN "idle" ELSE "write"]
Write(j) == /\ s.p[j] = "write" /\ s' = [s EXCEPT !.fd = @+1, !.p[j] = "idle"]
Refill(j,id) == /\ s.pc = "drain" /\ j \in Lanes /\ j = s.last
                /\ s' = [s EXCEPT !.ids[j] = id, !.active = @ \cup {j},
                         !.todo = @ \cup {j}, !.last = 0]
Idle == \A j \in Lanes : s.p[j] = "idle"
Join == /\ s.pc = "drain" /\ s.active = {} /\ Idle /\ ~s.joined
        /\ s' = [s EXCEPT !.joined = TRUE]
Drain == /\ s.pc = "drain"
         /\ s' = [s EXCEPT !.fd = 0, !.pc = "clear", !.last = 0]
Clear == /\ s.pc = "clear"
         /\ s' = [s EXCEPT !.pending = FALSE, !.pc = IF s.list = <<>> THEN "writer" ELSE "list"]
Ready(j) == IF j = 0 THEN s.list # <<>> ELSE j \in s.q
Scan(j) == /\ s.pc = <<"list","writer","reader">>[j+1] /\ s.p[3] = "idle"
           /\ s' = [s EXCEPT !.pc = <<"writer","reader","poll">>[j+1],
                    !.p[3] = IF Ready(j) THEN "claim" ELSE "idle"]
Waiting == s.pc = "poll" /\ s.p[3] = "idle"
Poll == /\ Waiting /\ ~s.joined /\ s.fd > 0 /\ s' = [s EXCEPT !.pc = "pop1"]
Pop(j) == /\ s.pc = <<"pop1","pop2">>[j]
          /\ IF j \in s.q THEN s' = [s EXCEPT !.q = @ \ {j}, !.list = Append(@,j)]
             ELSE s' = [s EXCEPT !.pc = IF j = 1 THEN "pop2" ELSE "deliver"]
First == IF s.list = <<>> THEN 0 ELSE Head(s.list)
Deliver(j) == /\ s.pc = "deliver" /\ j = First
              /\ s' = [s EXCEPT !.active = @ \ {j}, !.last = j, !.pc = "drain",
                       !.list = IF j = 0 THEN @ ELSE Tail(@)]
Sample == /\ Waiting /\ s.joined /\ s' = [s EXCEPT !.pc = "sampled"]
Check == /\ s.pc = "sampled" /\ s' = [s EXCEPT !.pc = "done"]
Done == s.pc = "done"
Step(op,j) == CASE op = "publish" -> Publish(j) [] op = "claim" -> Claim(j) [] op = "write" -> Write(j)
               [] op = "join" -> Join
               [] op = "drain" -> (s.active # {} \/ s.joined) /\ Drain
               [] op = "clear" -> Clear [] op = "scan" -> Scan(j)
               [] op = "poll" -> Poll [] op = "pop" -> Pop(j) [] op = "deliver" -> Deliver(j)
               [] op = "refill" -> Refill(j,s.ids[j]+2)
               \* Post-write fdinfo reads have their own timeboxes, not a second wait.
               [] op = "sample" -> IF j = 0 THEN Sample ELSE UNCHANGED s
               [] op = "check" -> Check
====
