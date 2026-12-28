---- MODULE Match ----
EXTENDS Naturals, Sequences
CONSTANT Mode
VARIABLE s
vars == <<s>>
Bit(p) == IF p THEN 1 ELSE 0
Data == Mode # 1
Init == s = [state |-> "idle", fd |-> "old", active |-> "old", pins |-> 0,
             rx |-> "none", cancel |-> "none", extra |-> FALSE, cleaned |-> FALSE,
             parsed |-> 0, recycled |-> 0, checked |-> FALSE]
Arm == /\ s.state = "idle"
       /\ s' = [s EXCEPT !.state = "open", !.pins = 1+Bit(Mode = 2),
                !.extra = Mode = 2, !.rx = "kernel"]
Ready == /\ Data /\ s.state = "open" /\ s.rx = "kernel"
         /\ s' = [s EXCEPT !.rx = "selected"]
\* The setup pin is acquired and released within the synchronous close call.
Detach == /\ s.state = "open" /\ (~Data \/ s.rx = "selected")
          /\ s' = [s EXCEPT !.state = "closing", !.pins = @+1, !.active = "none",
                   !.cleaned = Mode # 3, !.cancel = "queued"]
Collect == /\ s.cancel = "queued"
           /\ s' = [s EXCEPT !.cancel = "ready", !.rx = "ready"]
\* The receive and the extra owner can release their references in either order.
AfterDrop == IF s.pins = 2 THEN "submitted" ELSE "closing"
Unpin == /\ s.extra /\ s.state = "closing"
         /\ s' = [s EXCEPT !.extra = FALSE, !.pins = @-1, !.state = AfterDrop]
Receive == /\ s.rx = "ready"
           /\ s' = [s EXCEPT !.rx = "done", !.pins = @-1, !.state = AfterDrop,
                    !.parsed = @+Bit(Data /\ s.state = "open"), !.recycled = Bit(Data)]
\* The selected receive has priority. Two ordinary CQEs can arrive either way.
Ack == /\ s.cancel = "ready" /\ (~Data \/ s.rx = "done")
       /\ s' = [s EXCEPT !.cancel = "done"]
Physical == /\ s.state = "submitted" /\ s.fd = "old"
            /\ s' = [s EXCEPT !.fd = "free"]
Reuse == /\ s.fd = "free"
         /\ s' = [s EXCEPT !.fd = "new", !.active = "new"]
Reclaim == /\ s.state = "submitted" /\ s.fd # "old" /\ s.cancel = "done"
           /\ s' = [s EXCEPT !.state = "gone", !.pins = @-1, !.cleaned = FALSE,
                    !.active = IF @ = "old" THEN "none" ELSE @]
Check == /\ s.state = "gone" /\ s.fd = "new" /\ ~s.checked
         /\ s' = [s EXCEPT !.checked = TRUE]
Done == s.checked
Step(op,j) == CASE op = "arm" -> Arm [] op = "ready" -> Ready [] op = "detach" -> Detach
                [] op = "collect" -> Collect [] op = "unpin" -> Unpin [] op = "ack" -> Ack
                [] op = "data" -> Data /\ Receive [] op = "error" -> ~Data /\ Receive
                [] op = "physical" -> Physical [] op = "reuse" -> Reuse
                [] op = "reclaim" -> Reclaim [] op = "check" -> Check
\* nbio retains the receive object while the cancel acknowledgement is pending.
Leases(x) == LET cancel == x.cancel \in {"queued","ready"} IN
             Bit(cancel)+Bit(cancel \/ x.rx \notin {"none","done"})+Bit(x.state = "submitted")
Matches(t,e,j) ==
    /\ t = CASE e.op \in {"arm","detach","unpin","reuse","check"} -> 1
             [] e.op \in {"ready","collect","physical"} -> 2 [] OTHER -> 3
    /\ j = s'.pins /\ e.found = (s'.state # "gone") /\ e.accepted = (s'.fd # "free")
    /\ e.failed = (s'.state = "closing") /\ e.autocommit = (s'.state = "submitted")
    /\ e.more = (s'.active # "none") /\ e.write = (s'.active = "new")
    /\ e.writers = Bit(e.more) /\ e.own_slots = Bit(e.found)+Bit(s'.fd = "new")
    /\ e.own_writes = Bit(s'.state = "open") /\ e.writer_bytes = Bit(s'.cleaned)
    /\ e.bytes = s'.parsed /\ e.counter = s'.recycled /\ e.sequence = 2+s'.recycled
    /\ e.ids_after = 0
    /\ e.rows_before = Bit(Data /\ s'.rx \in {"selected","ready"})
    /\ e.rows_after = Bit(s'.cancel = "ready") + Bit(~Data /\ s'.rx = "ready")
                       + Bit(s'.state = "submitted" /\ s'.fd # "old")
    /\ e.credits = Leases(s') /\ e.own_bytes = Bit(s'.rx = "kernel")
    /\ e.frames = Bit(s'.cancel = "queued")+Bit(s'.state = "submitted" /\ s'.fd = "old")
====
