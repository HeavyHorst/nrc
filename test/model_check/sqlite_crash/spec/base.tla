---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
vars == <<s>>
Init == s = [phase |-> "ready", generation |-> 1, pending |-> 0,
             rows |-> 0, history |-> 0, queued |-> 0, received |-> 0,
             wal |-> 0, returned |-> 0, receipt |-> 0]
Done == s.phase = "done"
Cuts == <<"staged", "partial", "synced", "committed", "published", "received">>
Keyed == Mode # 6
AtCut == s.generation = 1 /\ s.phase = Cuts[CASE Mode = 6 -> 4 [] Mode = 7 -> 6 [] OTHER -> Mode+1]
Write(op) ==
    /\ ~AtCut
    /\ CASE op = "stage" -> /\ s.phase = "ready" /\ s.receipt = 0
                            /\ s' = [s EXCEPT !.phase = "staged", !.pending = s.rows+1]
         [] op = "replay" -> /\ s.phase = "ready" /\ s.receipt # 0
                             /\ s' = [s EXCEPT !.phase = "hit", !.pending = s.receipt]
         [] op = "header" -> /\ s.phase = "staged"
                             /\ s' = [s EXCEPT !.phase = "partial", !.wal = 1]
         [] op = "sync" -> /\ s.phase = "partial"
                           /\ s' = [s EXCEPT !.phase = "synced", !.wal = 2,
                                             !.rows = s.pending, !.history = s.pending,
                                             !.receipt = IF Keyed THEN s.pending ELSE 0]
         [] op = "commit" -> /\ s.phase \in {"synced", "hit"}
                             /\ s' = [s EXCEPT !.phase = "committed", !.returned = s.pending]
         [] op = "publish" -> /\ s.phase = "committed"
                              /\ s' = [s EXCEPT !.phase = "published", !.queued = s.pending]
         [] op = "receive" -> /\ s.phase = "published"
                              /\ s' = [s EXCEPT !.phase = "received", !.received = s.queued, !.queued = 0]
         [] OTHER -> FALSE
Step(op,j) ==
    /\ j = s.generation
    /\ CASE op = "kill" -> /\ AtCut
                           /\ s' = [s EXCEPT !.phase = "dead", !.pending = 0, !.queued = 0]
         [] op = "wal" -> /\ s.phase = "dead"
                          /\ s' = [s EXCEPT !.phase = "copied"]
         [] op = "recover" -> /\ s.phase = "copied"
                              /\ s' = [s EXCEPT !.phase = "recovered", !.generation = 2]
         [] op = "reopen" -> /\ s.phase = "recovered"
                             /\ s' = [s EXCEPT !.phase = IF s.received = 0 \/ Mode = 7 THEN "ready" ELSE "received"]
         [] op = "check" -> /\ j = 2 /\ s.phase = "received"
                            /\ s' = [s EXCEPT !.phase = "done"]
         [] OTHER -> Write(op)
====
