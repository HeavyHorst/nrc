---- MODULE MC ----
EXTENDS base
LaneStep == \E j \in Jobs : Take(j) \/ Execute(j) \/ Store(j) \/ Finish(j) \/ Publish(j)
Next == LaneStep \/ (\E j \in Jobs : Submit(j) \/ Pop(j) \/ Receive(j) \/ Release(j))
        \/ (\E lane \in Lanes : Empty(lane)) \/ Miss
        \/ (Done /\ UNCHANGED vars)

\* Repeated empty scans must not hide a stuck executor from deadlock checking.
CanRetry == (drain = 3 /\ (\A lane \in Lanes : queues[lane] = <<>>)
             /\ (\A i \in DOMAIN pending : ~Eligible(i))) => ENABLED LaneStep

\* Contracts use fixture identities and observed milestones, not the lane counters.
Started(j) == phase[j] \notin {"new","queued"}
Seen(j) == \E i \in DOMAIN delivered : delivered[i] = j
ExecutionFIFO == Started(2) => IF Spool(1) THEN phase[1] \in {"stored","done"}
                               ELSE phase[1] \notin {"new","queued","running","executed"}
ResponseFIFO == Seen(2) => Seen(1)
WriterOrder == LET results == SelectSeq(delivered,LAMBDA j : Lane(j) = 1)
               IN results = SubSeq(writes,1,Len(results))
WriterHold == Mode \in {2,3} /\ Started(3) => phase[1] = "done"
CreditBalance == credits = Cardinality({j \in Jobs : phase[j] # "new" /\ (~Seen(j) \/ held = j)})
Terminal == Seen(1) => /\ chunk = (IF Mode \in 1..3 THEN 2 ELSE 1)
                       /\ failed = (Mode = 3)
====
