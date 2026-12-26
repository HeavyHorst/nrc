---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
Writes == 1..3
Jobs == 1..4
OK == 0
IOErr == 10
TooBig == 18
Constraint == 19
\* executor_linux_test.odin:260-295. Other failures happen after all savepoints.
Local(j) == CASE j # 2 -> OK [] Mode \in {0,3} -> Constraint
              [] Mode = 2 -> TooBig [] Mode = 5 -> IOErr [] OTHER -> OK
Init == s = [submitted |-> 0, finished |-> 0, received |-> 0, released |-> 0,
             writer |-> "idle", reader |-> "idle", batch |-> <<>>, rc |-> OK,
             staged |-> {}, rows |-> {}, decided |-> {}, found |-> FALSE,
             status |-> [j \in Jobs |-> OK], frames |-> {}, published |-> {},
             groups |-> {}, seen |-> FALSE, checked |-> FALSE]
First == Head(s.batch)
Last == s.batch[Len(s.batch)]
Members == {s.batch[i] : i \in DOMAIN s.batch}

\* workspace_db/executor_linux.odin:410-432,595-618,693-706. One ordering key.
Submit(j) == /\ j = s.submitted+1 /\ s' = [s EXCEPT !.submitted = j]
Take(j) ==
    /\ j <= s.submitted
    /\ IF j = 4 THEN /\ s.reader = "idle" /\ j = s.finished+1
                     /\ s' = [s EXCEPT !.reader = "running", !.found = (1 \in s.rows)]
       ELSE /\ s.writer \in {"idle","collect"}
            /\ j = (IF s.batch = <<>> THEN s.finished ELSE Last)+1
            /\ s' = [s EXCEPT !.writer = "running", !.batch = Append(@,j)]

\* executor_linux_test.odin:267-275. The handler writes before it returns an error.
Stage(j) ==
    /\ s.writer = "running" /\ j = Last
    /\ s' = [s EXCEPT !.writer = "prepared", !.staged = @ \cup {j}, !.frames = @ \cup {j}]

\* executor_linux.odin:754-789,899-905. RAISE(ROLLBACK) ends the outer transaction itself.
Execute(j) ==
    /\ s.writer = "prepared" /\ j = Last
    /\ LET rc == Local(j) auto == j = 2 /\ Mode = 3 IN
       s' = [s EXCEPT !.status[j] = rc,
                      !.frames = IF rc = OK THEN @ ELSE @ \ {j},
                      !.staged = IF auto THEN {} ELSE IF rc = OK THEN @ ELSE @ \ {j},
                      !.rc = IF auto \/ rc \notin {OK,Constraint,TooBig} THEN rc ELSE OK,
                      !.writer = IF auto THEN "resolve" ELSE IF rc \notin {OK,Constraint,TooBig}
                                 THEN "rollback" ELSE "collect"]

\* :906-914. A failed scan closes the group even if another job arrives later.
Seal(j) == /\ s.writer = "collect" /\ j = Last /\ (j = 3 \/ s.submitted = j)
           /\ s' = [s EXCEPT !.writer = "finalize"]
\* workspace_db/store.odin:145-161; executor_linux.odin:914-917.
Finalize(j) ==
    /\ s.writer = "finalize" /\ j = First
    /\ LET bad == Mode = 4 /\ 2 \in Members IN
       s' = [s EXCEPT !.rc = IF bad THEN Constraint ELSE OK,
                      !.writer = IF bad THEN "rollback" ELSE "commit"]
Commit(j) ==
    /\ s.writer = "commit" /\ j = First
    /\ IF Mode = 1 /\ 2 \in Members
       THEN s' = [s EXCEPT !.rc = Constraint, !.writer = "rollback"]
       ELSE s' = [s EXCEPT !.rows = @ \cup s.staged, !.staged = {}, !.writer = "resolve"]
Rollback(j) == /\ s.writer = "rollback" /\ j = First
               /\ s' = [s EXCEPT !.staged = {}, !.writer = "resolve"]
Resolve(j) == /\ s.writer = "resolve" /\ j = First
              /\ s' = [s EXCEPT !.writer = "finish", !.decided = @ \cup Members,
                             !.groups = @ \cup {Members}]

\* executor_linux.odin:572-575,713-716,919-932. Finish precedes the SPSC push.
Finish(j) ==
    IF j = 4 THEN /\ s.reader = "running"
                  /\ s' = [s EXCEPT !.reader = "post", !.finished = j]
    ELSE /\ s.writer = "finish" /\ j = First
         /\ s' = [s EXCEPT !.finished = j, !.writer = "post",
                        !.status[j] = IF s.rc # OK THEN s.rc ELSE @,
                        !.frames = IF s.rc # OK THEN @ \ {j} ELSE @]
Publish(j) ==
    IF j = 4 THEN /\ s.reader = "post"
                  /\ s' = [s EXCEPT !.reader = "done", !.published = @ \cup {j}]
    ELSE /\ s.writer = "post" /\ j = First
         /\ s' = [s EXCEPT !.published = @ \cup {j}, !.batch = Tail(@),
                        !.writer = IF Len(s.batch) = 1 THEN "idle" ELSE "finish", !.rc = IF Len(s.batch) = 1 THEN OK ELSE @]

\* :436-474. Single key, no streaming: the next sequence is the only eligible job.
Receive(j) == /\ s.submitted = 4 /\ j \in s.published /\ j = s.received+1 /\ s.released = s.received
              /\ s' = [s EXCEPT !.received = j]
Release(j) == /\ j = s.received /\ j = s.released+1 /\ s' = [s EXCEPT !.released = j]
\* Independent SQLite connection at the second handler gate and after join.
Observe(j) == /\ j = 2 /\ s.writer = "running" /\ Last = 2 /\ ~s.seen
              /\ s' = [s EXCEPT !.seen = TRUE]
Check(j) == /\ j = 4 /\ s.released = 4 /\ ~s.checked /\ s' = [s EXCEPT !.checked = TRUE]
Done == s.checked /\ s.writer = "idle" /\ s.reader = "done"
\* Only replay has the fixture gate. MC.Next calls Stage directly so it can
\* still explore schedules without an observer between Take(2) and Stage(2).
Step(op,j) == CASE op = "submit" -> Submit(j) [] op = "take" -> Take(j)
    [] op = "stage" -> (j # 2 \/ s.seen) /\ Stage(j)
    [] op = "execute" -> Execute(j) [] op = "seal" -> Seal(j)
    [] op = "finalize" -> Finalize(j) [] op = "commit" -> Commit(j)
    [] op = "rollback" -> Rollback(j) [] op = "resolve" -> Resolve(j)
    [] op = "finish" -> Finish(j) [] op = "publish" -> Publish(j)
    [] op = "receive" -> Receive(j) [] op = "release" -> Release(j)
    [] op = "snapshot" -> j = 1 /\ s.seen /\ UNCHANGED s
    [] op = "observe" -> Observe(j) [] op = "check" -> Check(j)
====
