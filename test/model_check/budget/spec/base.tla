---- MODULE base ----
EXTENDS Naturals, Sequences
CONSTANT Mode
VARIABLE s
vars == <<s>>
Target == <<63,64,65,129>>[Mode+1]
Writer(j) == (j-1) % 63 < 48
Init == s = [pc |-> "new", issued |-> 0, released |-> 0, used |-> 0, wave |-> 0,
             q |-> <<0,0>>, list |-> 0, credits |-> 0, awake |-> FALSE]
Fill == /\ s.pc = "new"
        /\ s' = [s EXCEPT !.pc = "initial", !.issued = 63, !.credits = 63]
\* The initial gate permits two independent lanes. Each later callback
\* waits for its single replacement to publish before returning.
Width(j) == IF j = 1 THEN 32 ELSE IF j = 33 THEN 16 ELSE 1
Publish(j) == LET lane == IF Writer(j) THEN 1 ELSE 2 IN
    /\ IF s.pc = "initial" THEN
          IF lane = 1 THEN s.q[1] < 48 /\ j = 1+s.q[1] ELSE s.q[2] < 15 /\ j = 49+s.q[2]
       ELSE s.pc = "publishing" /\ j = s.issued
    /\ s' = [s EXCEPT !.q[lane] = @+Width(j), !.awake = TRUE,
             !.pc = IF s.pc = "publishing" THEN "replaced"
                    ELSE IF s.q[1]+s.q[2]+Width(j) = 63 THEN "run" ELSE "initial"]
Ready == s.list + s.q[1] + s.q[2]
Take(j) == /\ s.pc = "run" /\ s.awake /\ s.used < 64 /\ Ready > 0 /\ j = s.released+1
           /\ s' = [s EXCEPT !.list = Ready-1, !.q = <<0,0>>, !.pc = "callback"]
Refill(j) == /\ s.pc = "callback" /\ s.credits < 63 /\ j = s.issued+1 /\ j <= Target
             /\ s' = [s EXCEPT !.issued = j, !.credits = @+1, !.pc = "publishing"]
Release(j) == /\ s.pc \in {"callback","replaced"} /\ j = s.released+1
              /\ s.issued = Target \/ s.credits > 1
              /\ s' = [s EXCEPT !.released = j, !.credits = @-1, !.used = @+1, !.pc = "run"]
\* The worker drains the old signal, then checks the list and both rings.
Wave(j) == /\ s.pc = "run" /\ s.used > 0 /\ (s.used = 64 \/ Ready = 0) /\ j = s.wave+1
           /\ s' = [s EXCEPT !.used = 0, !.wave = j, !.awake = (s.list > 0 \/ s.q[1] > 0 \/ s.q[2] > 0),
                    !.pc = IF Ready = 0 THEN "quiet" ELSE "run"]
Check == /\ s.pc = "quiet" /\ s' = [s EXCEPT !.pc = "done"]
Done == s.pc = "done"
Step(op,j) == CASE op = "fill" -> Fill [] op = "publish" -> Publish(j) [] op = "take" -> Take(j)
               [] op = "refill" -> Refill(j) [] op = "release" -> Release(j)
               [] op = "wave" -> Wave(j) [] op = "check" -> Check
====
