---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
Exec == Mode >= 5
Merge == Mode \in {3,4}
\* Producers 1 and 2 are writer/reader results or final request/close.
\* Producer 3 is the worker re-signalling its own descriptor.
Init == s = [p |-> <<"new","new","idle">>, pending |-> FALSE, fd |-> 0,
             q |-> {}, list |-> {}, pc |-> "drain", seenClosed |-> FALSE,
             rescan |-> FALSE, awake |-> FALSE, taken |-> FALSE,
             sample |-> FALSE, exits |-> {}, checked |-> FALSE]
Sent == s.p[1] = "done" /\ s.p[2] = "done"
Publish(j) == /\ j \in 1..2 /\ s.p[j] = "new"
              /\ (Exec /\ j = 2) => s.p[1] = "done"
              /\ (Mode = 4 /\ j = 2) => s.list = {1}
              /\ s' = [s EXCEPT !.q = @ \cup {j}, !.p[j] = "claim"]
Claim(j) == /\ s.p[j] = "claim"
            /\ s' = [s EXCEPT !.pending = TRUE,
                 !.p[j] = IF ~s.pending THEN "write" ELSE IF j = 3 THEN "idle" ELSE "done"]
Write(j) == /\ s.p[j] = "write"
            /\ s' = [s EXCEPT !.fd = @+1, !.p[j] = IF j = 3 THEN "idle" ELSE "done"]
Partial == /\ Merge /\ s.list = {} /\ s.pc = "drain"
           /\ s.p[1] = "done" /\ (Mode = 4 \/ Sent)
           /\ s' = [s EXCEPT !.q = {}, !.list = IF Mode = 3 THEN {2} ELSE {1}]
Drain == /\ s.pc = "drain" /\ (~Merge \/ s.list # {})
         /\ s' = [s EXCEPT !.fd = 0, !.pc = "clear"]
Clear == /\ s.pc = "clear"
         /\ s' = [s EXCEPT !.pending = FALSE, !.pc = IF Exec THEN "closed" ELSE IF Merge THEN "list" ELSE "writer"]
Closed == /\ s.pc = "closed" /\ s' = [s EXCEPT !.seenClosed = (2 \in s.q), !.pc = "decision"]
Decision == /\ s.pc = "decision"
            /\ s' = [s EXCEPT !.rescan = (1 \in s.q),
                !.pc = IF 1 \in s.q THEN "ready" ELSE IF s.seenClosed THEN "exit" ELSE "poll"]
Scan(j) == /\ j \in 0..2 /\ s.pc = <<"list","writer","reader">>[j+1] /\ s.p[3] = "idle"
           /\ LET ready == IF j = 0 THEN 2 \in s.list ELSE j \in s.q IN
              s' = [s EXCEPT !.pc = <<"writer","reader","poll">>[j+1],
                     !.p[3] = IF ready THEN "claim" ELSE "idle"]
Waiting == s.pc = "poll" /\ s.p[3] = "idle"
Sample == /\ Waiting /\ ~s.sample /\ Mode \in {2,4} /\ s' = [s EXCEPT !.sample = TRUE]
Poll == /\ Waiting /\ s.fd > 0 /\ s' = [s EXCEPT !.pc = "ready", !.awake = TRUE]
Take == /\ Exec /\ s.pc = "ready" /\ 1 \in s.q /\ ~s.taken
        /\ s' = [s EXCEPT !.taken = TRUE]
Exit(j) == /\ Exec /\ 2 \in s.q /\ j \notin s.exits /\ (j = 2 \/ s.taken \/ s.pc = "exit")
           /\ s' = [s EXCEPT !.exits = @ \cup {j}]
Finish == /\ Sent /\ ~s.checked /\ s.pc = "ready"
          /\ (IF Exec THEN s.taken /\ s.exits = {1,2} ELSE Mode \notin {2,4} \/ s.sample)
          /\ s' = [s EXCEPT !.checked = TRUE]
Done == s.checked
Step(op,j) == CASE op = "publish" -> Publish(j) [] op = "claim" -> Claim(j) [] op = "write" -> Write(j)
               [] op = "partial" -> Partial [] op = "drain" -> Drain [] op = "clear" -> Clear
               [] op = "closed" -> Closed [] op = "decision" -> Decision [] op = "scan" -> Scan(j)
               \* Post-write fdinfo reads have their own timeboxes, not a second wait.
               [] op = "sample" -> IF j = 0 THEN Sample ELSE UNCHANGED s
               [] op = "poll" -> Poll [] op = "take" -> Take
               [] op = "exit" -> Exit(j) [] op = "check" -> Finish
====
