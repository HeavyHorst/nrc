---- MODULE MC ----
EXTENDS Recovery
Owner == (\E j \in 1..5 : Submit(j) \/ Callback(j) \/ (\E b \in Buffers : Data(j,b)))
        \/ Cancel \/ Resubmit \/ Retry \/ Retire
        \/ Ordinary("empty",3) \/ Ordinary("aborted",3) \/ Ordinary("ack",6) \/ Ordinary("late",6)
        \/ (Done /\ UNCHANGED vars)
Next == IF s.invoking = 0 THEN Owner ELSE Success(s.invoking) \/ Error
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Duplicate == Next \/ (s.invoking = 3 /\ s.calls[3] = 1 /\ Callback(3))
DuplicateSpec == Init /\ [][Duplicate]_vars
CallbackCount == \A j \in 1..5 : s.calls[j] = (IF j \in s.done \/ s.invoking = j THEN 1 ELSE 0)
Ownership == /\ Busy \cup s.free = Buffers /\ Len(s.rx)+Cardinality(s.free) = 2
             /\ 6 \in s.live => 3 \in s.live
             /\ s.live = s.kernel \cup Ids \cup {s.ordinary[i] : i \in DOMAIN s.ordinary}
                          \cup (IF s.queued \/ (6 \in s.live /\ 3 \in s.done) THEN {3} ELSE {})
             /\ s.queued => ~s.cancel /\ 3 \in s.live
             /\ s.done \cap s.live \subseteq (IF 6 \in s.live THEN {3} ELSE {})
             /\ s.returned = Cardinality(s.done)-(IF s.terminal = "error" THEN 1 ELSE 0)
Result == Done => /\ s.free = Buffers /\ ~s.queued
                  /\ s.calls[3] = 1
                  /\ s.terminal = (IF Mode \in {1,3} THEN "error" ELSE "data")
                  /\ s.retries = <<1,0,1,0,2>>[Mode+1]
                  /\ s.returned = <<4,3,4,1,5>>[Mode+1]
Once == [][(s.terminal # "none" => s'.terminal = s.terminal) /\
          (s.cancel => s'.retries = s.retries)]_vars
RecoveryProgress == <>Done
====
