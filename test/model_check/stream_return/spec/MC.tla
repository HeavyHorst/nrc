---- MODULE MC ----
EXTENDS base
\* Vary teardown relative to publication and consumption. Mode zero explores
\* all worker boundaries; the other runs pin the distinguishing fixture cut.
Drop(j) == /\ Disconnect(j)
           /\ CASE Mode = 1 -> (j # 1 \/ s.calls = 0)
                [] Mode = 2 -> (j # 1 \/ s.calls = 1)
                [] Mode = 3 -> s.pending = {}
                [] Mode = 4 -> s.calls = 1
                [] OTHER -> TRUE
Close == /\ Stop
         /\ CASE Mode = 3 -> s.calls = 0 [] Mode = 4 -> s.live = {} [] OTHER -> TRUE
CanDrain == CASE Mode = 1 -> 1 \notin s.live
             [] Mode = 2 -> s.calls = 0 \/ 1 \notin s.live
             [] Mode = 3 -> s.stopping
             [] Mode = 4 -> s.calls = 0 \/ s.stopping
             [] OTHER -> TRUE
Worker == Close \/ Detach \/ (\E j \in 1..2 : Drop(j)) \/
          (\E j \in Jobs : Submit(j) \/ (CanDrain /\ Receive(j)) \/ Callback(j) \/ Release(j))
Writer == (\E j \in Jobs : Take(j) \/ Publish(j)) \/ Dispose \/ Exit(1) \/
          (Consume /\ (Mode # 5 \/ s.chunk # 3 \/ s.detached))
Next == Worker \/ Writer \/ Exit(2) \/ Join \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Worker) /\ WF_vars(Writer) /\ WF_vars(Exit(2)) /\ WF_vars(Join)

Accounting == /\ s.credits = Cardinality(s.pending)
              /\ (1 \in s.pending) = (s.phase[1] # "new" /\ s.releases < 3)
              /\ 2 \in Jobs => ((2 \in s.pending) = (s.phase[2] \notin {"new","done"}))
Ownership == /\ s.calls = s.releases + Bit(s.phase[1] = "held")
             /\ s.releases = s.pops + Bit(s.phase[1] = "returned") /\ s.pops <= 3
             /\ s.phase[1] = "done" => s.pops = 3
Ordering == 2 \in Jobs /\ s.phase[2] \notin {"new","queued"} => s.pops = 3 /\ s.phase[1] = "done"
Shutdown == /\ s.detached => (s.stopping /\ s.credits = 0 /\ s.releases = 3)
            /\ 1 \in s.exits => (s.stopping /\ s.pops = 3 /\ s.phase[1] = "done")
            /\ s.joined => Done
Delivery == [][s'.calls # s.calls =>
    /\ s'.replies = s.replies + Bit(1 \in s.live /\ ~s.stopping)
    /\ s'.events = s.events + Bit(2 \in s.live)]_vars
Returns == \A n \in 1..3 : (s.calls = n) ~> (s.pops >= n)
Drain == <>Done
====
