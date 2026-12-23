---- MODULE Completion ----
EXTENDS Integers, FiniteSets

CONSTANT Fault
VARIABLES old, fresh, connection, create, held, credits, last, frames, committed, old_calls, new_calls
vars == <<old, fresh, connection, create, held, credits, last, frames, committed, old_calls, new_calls>>
Observed == [pending |-> Cardinality(held), credits |-> credits, charged |-> credits > 0,
             old_calls |-> old_calls, new_calls |-> new_calls,
             replies |-> frames.replies, errors |-> frames.errors, broadcasts |-> frames.broadcasts]

Output(r, e, b) == [replies |-> r, errors |-> e, broadcasts |-> b]
Silent(name) == last' = name /\ frames' = Output(0, 0, 0) /\ UNCHANGED <<old_calls, new_calls>>
Admit(id) == held' = held \cup {id} /\ credits' = credits + 1
Release(id) == held' = held \ {id} /\ credits' = credits - 1

Init == /\ old = "idle" /\ fresh = "idle" /\ connection = "original"
        /\ create = FALSE /\ held = {} /\ credits = 0 /\ committed = {}
        /\ old_calls = 0 /\ new_calls = 0
        /\ last = "Init" /\ frames = Output(0, 0, 0)

Submit == /\ old = "idle" /\ old' = "submitted" /\ Admit(703)
          /\ create' \in BOOLEAN
          /\ Silent(IF create' THEN "Create" ELSE "DeleteMissing")
          /\ UNCHANGED <<fresh, connection, committed>>

Capture == /\ old = "submitted" /\ old' = "ready"
           /\ committed' = IF create THEN {703} ELSE {}
           /\ Silent(IF create THEN "Commit" ELSE "Reject")
           /\ UNCHANGED <<fresh, connection, create, held, credits>>

EOF == /\ old # "idle" /\ connection = "original" /\ connection' = "closing"
       /\ Silent("EOF") /\ UNCHANGED <<old, fresh, create, held, credits, committed>>

Reuse == /\ connection = "closing" /\ connection' = "replacement"
         /\ fresh' = "submitted" /\ Admit(901) /\ Silent("ReuseAndCreate")
         /\ UNCHANGED <<old, create, committed>>

DeliverOld ==
    LET live == connection = "original" \/ (Fault = "socket" /\ connection = "replacement")
        skip == ~live /\ (IF create THEN Fault = "drop" ELSE Fault = "drop_rejection")
        copies == IF skip THEN 0 ELSE IF Fault = "double" THEN 2 ELSE 1
    IN /\ old = "ready" /\ old' = "done" /\ Release(703)
       /\ last' = "DeliverOld"
       /\ old_calls' = old_calls + copies /\ UNCHANGED new_calls
       /\ frames' = Output(IF live /\ create THEN copies ELSE 0,
                           IF live /\ ~create THEN copies ELSE 0,
                           IF create THEN copies ELSE 0)
       /\ UNCHANGED <<fresh, connection, create, committed>>

\* The simulator captures only one ordered writer completion at a time.
CaptureNew == /\ old = "done" /\ fresh = "submitted" /\ fresh' = "ready"
              /\ committed' = committed \cup {901}
              /\ Silent("CommitNew") /\ UNCHANGED <<old, connection, create, held, credits>>

DeliverNew == /\ fresh = "ready" /\ fresh' = "done" /\ Release(901)
              /\ last' = "DeliverNew" /\ UNCHANGED old_calls
              /\ new_calls' = new_calls + (IF Fault = "double" THEN 2 ELSE 1)
              /\ frames' = Output(new_calls', 0, new_calls')
              /\ UNCHANGED <<old, connection, create, committed>>

Step == Submit \/ Capture \/ EOF \/ Reuse \/ DeliverOld \/ CaptureNew \/ DeliverNew
Done == fresh = "done"
Next == Step \/ (Done /\ UNCHANGED vars)

NoStaleReply == (last = "DeliverOld" /\ connection # "original") =>
                frames.replies + frames.errors = 0
NoDuplicateCompletion == frames.replies + frames.errors <= 1 /\ frames.broadcasts <= 1
ExactlyOnce == /\ old_calls = (IF old = "done" THEN 1 ELSE 0)
               /\ new_calls = (IF fresh = "done" THEN 1 ELSE 0)
NoReplyBeforeCommit == (frames.replies > 0 \/ frames.broadcasts > 0) =>
                       ((last = "DeliverOld" /\ 703 \in committed) \/
                        (last = "DeliverNew" /\ 901 \in committed))
PeerNotified == (last = "DeliverNew" \/ (last = "DeliverOld" /\ 703 \in committed)) => frames.broadcasts > 0
NoDoubleRelease == credits = Cardinality(held) /\ credits >= 0
Drained == Done => (credits = 0 /\ held = {})

LateCommit == last = "DeliverOld" /\ connection = "replacement" /\ create
ReplacementIsolated == LateCommit =>
    /\ frames = Output(0, 0, 1)
    /\ held = {901} /\ credits = 1 /\ fresh = "submitted"
Unreached == ~LateCommit
====
