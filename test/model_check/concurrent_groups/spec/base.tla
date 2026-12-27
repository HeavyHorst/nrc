---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
Jobs == 1..7
Writes == 1..4
Order == <<5,1,2,3,4,7,6>>
Key(j) == <<1,2,3,2,1,4,3>>[j]
SeqNo(j) == IF j \in {1,4,7} THEN 2 ELSE 1
Lane(j) == IF j \in Writes THEN 1 ELSE 2
Init == s = [n |-> 0, finished |-> <<0,0,0,0>>, received |-> <<0,0,0,0>>,
    writer |-> "idle", reader |-> 0, batch |-> <<>>, staged |-> {}, rows |-> {}, samples |-> <<>>,
    rc |-> 0, errors |-> {}, spool |-> "none", chunk |-> 1, frames |-> {},
    runs |-> <<>>, reads |-> {}, found |-> {}, groups |-> <<>>, queues |-> <<<<>>,<<>>>>,
    held |-> {}, released |-> {}, delivered |-> <<>>, credits |-> 0, checked |-> FALSE]
First == Head(s.batch)
Last == s.batch[Len(s.batch)]
Items(q) == {q[i] : i \in DOMAIN q}
More(j) == j = 3 /\ s.spool \in {"prepared","live","returned"} /\ s.chunk = 1

\* Fixture: R5 enters before the worker submits W1. W2 waits for all submissions.
Submit(j) == /\ s.n < 7 /\ Order[s.n+1] = j /\ (s.n = 0 \/ 5 \in s.reads)
             /\ s' = [s EXCEPT !.n = @+1, !.credits = @+1]
\* workspace_db/executor_linux.odin:595-619. Only the writer sees speculative work.
Ready(j) == LET prior == SelectSeq(s.batch,LAMBDA k : Key(k) = Key(j))
                prev == IF Lane(j) = 1 /\ prior # <<>> THEN SeqNo(prior[Len(prior)]) ELSE s.finished[Key(j)]
            IN SeqNo(j) = prev+1
Candidates(lane) == SelectSeq(SubSeq(Order,1,s.n), LAMBDA j :
    Lane(j) = lane /\ j \notin (Items(s.runs) \cup s.reads) /\ Ready(j))
Take(j) ==
    /\ Candidates(Lane(j)) # <<>> /\ j = Head(Candidates(Lane(j)))
    /\ IF Lane(j) = 2 THEN /\ s.reader = 0
                           /\ s' = [s EXCEPT !.reader = j, !.reads = @ \cup {j}]
       ELSE /\ s.writer \in {"idle","collect"} /\ s.spool \notin {"live","returned"}
            /\ s' = [s EXCEPT !.writer = "run", !.runs = Append(@,j), !.batch = Append(@,j)]

\* :754-789,899-910. The fixture prepares the row and first frame before failure.
Stage(j) == /\ s.writer = "run" /\ j = Last /\ s.n = 7
            /\ s' = [s EXCEPT !.writer = "prepared", !.staged = @ \cup {j}, !.frames = @ \cup {j}]
Execute(j) ==
    /\ s.writer = "prepared" /\ j = Last
    /\ LET reject == j = 3 /\ Mode = 1 spill == j = 3 /\ Mode \in {2,3} IN
       s' = [s EXCEPT !.staged = IF reject THEN @ \ {j} ELSE @,
              !.frames = IF reject THEN @ \ {j} ELSE @, !.errors = IF reject THEN @ \cup {j} ELSE @,
              !.spool = IF spill THEN "prepared" ELSE @, !.writer = IF spill THEN "finalize" ELSE "collect"]
Seal(j) == /\ s.writer = "collect" /\ j = Last /\ Candidates(1) = <<>>
           /\ s' = [s EXCEPT !.writer = "finalize"]
\* store.odin:145-161 and executor_linux.odin:914-927. A deferred FK fails at COMMIT.
Finalize(j) == /\ s.writer = "finalize" /\ j = First /\ s' = [s EXCEPT !.writer = "commit"]
Commit(j) == /\ s.writer = "commit" /\ j = First
             /\ IF Mode = 3 /\ 3 \in s.staged THEN s' = [s EXCEPT !.rc = 19, !.writer = "rollback"]
                ELSE s' = [s EXCEPT !.rows = @ \cup s.staged, !.staged = {}, !.writer = "resolve"]
Rollback(j) == /\ s.writer = "rollback" /\ j = First
               /\ s' = [s EXCEPT !.staged = {}, !.writer = "resolve"]
Resolve(j) == /\ s.writer = "resolve" /\ j = First
              /\ s' = [s EXCEPT !.writer = "result", !.groups = Append(@,s.batch)]

\* :572-575,677-694,713-716,919-930. A failed group destroys even a prepared spool.
Finish(j) ==
    IF Lane(j) = 2 THEN
        /\ s.reader = j /\ j \notin Items(s.queues[2]) /\ s.finished[Key(j)] < SeqNo(j)
        /\ j # 5 \/ s.groups # <<>>
        /\ s' = [s EXCEPT !.finished[Key(j)] = SeqNo(j),
             !.found = IF (j-4) \in s.rows THEN @ \cup {j} ELSE @]
    ELSE IF j = 3 /\ s.spool = "returned" THEN
        \* Logical end of streaming. The other lane can see finished before free_completion closes the file.
        /\ ~More(j) /\ s' = [s EXCEPT !.finished[Key(j)] = SeqNo(j), !.spool = "closed"]
    ELSE /\ s.writer = "result" /\ j = First /\ (j # 3 \/ s.spool # "prepared" \/ s.rc # 0)
         /\ s' = [s EXCEPT !.finished[Key(j)] = SeqNo(j), !.writer = "post",
                 !.errors = IF s.rc # 0 THEN @ \cup {j} ELSE @,
                 !.frames = IF s.rc # 0 THEN @ \ {j} ELSE @,
                 !.spool = IF j = 3 /\ s.rc # 0 THEN "none" ELSE @]
Publish(j) ==
    IF Lane(j) = 2 THEN /\ s.reader = j /\ s.finished[Key(j)] >= SeqNo(j)
                        /\ s' = [s EXCEPT !.reader = 0, !.queues[2] = Append(@,j)]
    ELSE IF j = 3 /\ s.spool = "returned" THEN
        /\ More(j) /\ s' = [s EXCEPT !.chunk = 2, !.spool = "live", !.queues[1] = Append(@,j)]
    ELSE /\ s.writer \in {"result","post"} /\ j = First
         /\ LET stream == j = 3 /\ s.spool = "prepared" /\ s.rc = 0 IN
            /\ stream \/ s.writer = "post"
            /\ s' = [s EXCEPT !.queues[1] = Append(@,j), !.batch = Tail(@),
               !.spool = IF stream THEN "live" ELSE @, !.rc = IF Len(s.batch) = 1 THEN 0 ELSE @,
               !.writer = IF Len(s.batch) = 1 THEN "idle" ELSE "result"]

\* :436-480. Only a held first chunk may coexist with another received result.
Eligible(j) == SeqNo(j) = s.received[Key(j)]+1
Receive(j) ==
    /\ s.held = {} \/ (s.held = {3} /\ More(3))
    /\ LET q == s.queues[Lane(j)] IN
       /\ j \in Items(q) /\ Eligible(j)
       /\ j = Head(IF Lane(j) = 1 THEN q ELSE SelectSeq(q,Eligible))
    /\ s' = [s EXCEPT !.queues[Lane(j)] = SelectSeq(@,LAMBDA k : k # j), !.held = @ \cup {j},
        !.received[Key(j)] = IF More(j) THEN @ ELSE @+1,
        !.delivered = IF More(j) THEN @ ELSE Append(@,j)]
Release(j) == /\ j \in s.held
              /\ s' = [s EXCEPT !.held = @ \ {j}, !.credits = IF More(j) THEN @ ELSE @-1,
                   !.released = IF More(j) THEN @ ELSE @ \cup {j},
                   !.spool = IF j = 3 /\ @ = "live" THEN "returned" ELSE @]
Check(j) == /\ j = 7 /\ s.released = Jobs /\ ~s.checked /\ s.spool \in {"none","closed"}
            /\ s' = [s EXCEPT !.checked = TRUE]
Done == s.checked /\ s.credits = 0 /\ s.reader = 0 /\ s.writer = "idle"
\* Replay-only SQLite samples. The first SELECT pins the snapshot, so compare
\* the second count with that view, not the rows committed since then.
Snapshot(j) == /\ j = 5 /\ s.reader = j /\ s.n = 1 /\ s.samples = <<>>
               /\ s' = [s EXCEPT !.samples = <<Cardinality(s.rows)>>]
Reread(j) == /\ j = 5 /\ s.reader = j /\ Len(s.samples) = 1
             /\ 3 \in (s.held \cup s.released) /\ s' = [s EXCEPT !.samples = Append(@,Head(@))]
Step(op,j) == CASE op = "submit" -> (j # 1 \/ Len(s.samples) = 1) /\ Submit(j) [] op = "take" -> Take(j)
    [] op = "snapshot" -> Snapshot(j) [] op = "reread" -> Reread(j)
    [] op = "stage" -> Stage(j) [] op = "execute" -> Execute(j) [] op = "seal" -> Seal(j)
    [] op = "finalize" -> Finalize(j) [] op = "commit" -> Commit(j) [] op = "rollback" -> Rollback(j)
    [] op = "resolve" -> Resolve(j) [] op = "finish" -> (j # 5 \/ Len(s.samples) = 2) /\ Finish(j)
    [] op = "publish" -> Publish(j)
    [] op = "receive" -> Receive(j) [] op = "release" -> Release(j) [] op = "check" -> Check(j)
====
