---- MODULE base ----
EXTENDS Naturals, FiniteSets, Sequences
CONSTANT Mode
VARIABLE s
vars == <<s>>
Jobs == 1..3
AtCommit == Mode \notin {1,2,8}
Automatic == Mode \in {2,9}
FailureCode == CASE Mode = 8 -> 778 [] Mode = 9 -> 10 [] OTHER -> 19
Init == s = [phase |-> "start", staged |-> 0, rows |-> 0, frames |-> {},
             failed |-> {}, resolved |-> {}, snapshot |-> 4, readAgain |-> FALSE,
             received |-> 0, released |-> 0, observed |-> 0,
             pending |-> {1,3}, discarded |-> FALSE, restarted |-> FALSE, checked |-> FALSE]
Done == s.checked
Stage(j) ==
    /\ j \in {1,2} /\ s.phase = (IF j = 1 THEN "start" ELSE "retry")
    /\ s' = [s EXCEPT !.phase = "active", !.staged = j, !.frames = @ \cup {j}]
Fail(j) ==
    /\ j = 1 /\ s.staged = 1 /\ s.phase = "active"
    /\ Mode \in {0,1,2,8,9,10} => s.snapshot # 4
    /\ s' = [s EXCEPT !.failed = {1}, !.phase = IF Automatic THEN "ended" ELSE "error",
                     !.staged = IF Automatic THEN 0 ELSE @]
Rollback(j) ==
    /\ j = 1 /\ s.phase = "error" /\ (Mode = 3 => s.snapshot # 4)
    /\ IF Mode = 10 THEN s' = [s EXCEPT !.phase = "poisoned"]
       ELSE s' = [s EXCEPT !.phase = "ended", !.staged = 0]
Discard(j) ==
    /\ j = 1 /\ s.phase = "poisoned"
    /\ s' = [s EXCEPT !.phase = "ended", !.staged = 0, !.discarded = TRUE]
Commit(j) ==
    /\ j = 2 /\ s.staged = j /\ s.phase = "active"
    /\ s' = [s EXCEPT !.phase = "ended", !.rows = s.staged, !.staged = 0]
Snapshot(j) ==
    /\ j = 3 /\ s.snapshot = 4 /\ s.phase # "start"
    /\ Mode = 3 => s.phase = "error"
    /\ s' = [s EXCEPT !.snapshot = s.rows]
Reread(j) ==
    /\ j = 3 /\ s.observed = 2 /\ ~s.readAgain
    /\ s' = [s EXCEPT !.readAgain = TRUE]
Result(j) ==
    /\ j \in Jobs \ s.resolved
    /\ IF j = 3 THEN s.readAgain ELSE s.phase = "ended" /\ j = Cardinality(s.resolved)+1
    /\ s' = [s EXCEPT !.resolved = @ \cup {j}, !.frames = @ \ s.failed,
                     !.phase = IF j = 3 THEN @ ELSE "returned"]
Receive(j) ==
    /\ j \in s.resolved /\ j = s.received+1 /\ s.received = s.released
    /\ s' = [s EXCEPT !.received = j]
Observe(j) ==
    /\ j \in {1,2} /\ j = s.observed+1 /\ s.snapshot # 4
    /\ IF j = 1 THEN s.received = 1 ELSE s.released = 2
    /\ s' = [s EXCEPT !.observed = j]
Retry(j) ==
    /\ j = 2 /\ s.observed = 1 /\ 2 \notin s.pending /\ s.released = 0
    /\ s' = [s EXCEPT !.pending = @ \cup {2}, !.phase = "retry"]
Release(j) ==
    /\ j = s.received /\ j \in s.pending /\ (j = 1 => 2 \in s.pending)
    /\ s' = [s EXCEPT !.pending = @ \ {j}, !.released = j]
Restart(j) ==
    /\ j = 2 /\ Mode >= 8 /\ s.released = 3 /\ ~s.restarted
    /\ s' = [s EXCEPT !.restarted = TRUE]
Check(j) == /\ j = 3 /\ s.released = 3 /\ ~Done /\ (Mode >= 8 => s.restarted)
            /\ s' = [s EXCEPT !.checked = TRUE]
Step(op,j) == CASE op = "stage" -> Stage(j)
    [] op = "commit" -> (IF j = 1 THEN AtCommit /\ Fail(j) ELSE Commit(j))
    [] op = "reject" -> Mode \in {1,2} /\ Fail(j)
    [] op = "flush" -> Mode = 8 /\ Fail(j)
    [] op = "discard" -> Discard(j)
    [] op = "restart" -> Restart(j)
    [] op = "rollback" -> Rollback(j)
    [] op = "snapshot" -> Snapshot(j)
    [] op = "reread" -> Reread(j)
    [] op = "result" -> Result(j)
    [] op = "receive" -> Receive(j)
    [] op = "observe" -> Observe(j)
    [] op = "retry" -> Retry(j)
    [] op = "release" -> Release(j)
    [] op = "check" -> Check(j)
    [] OTHER -> FALSE
====
