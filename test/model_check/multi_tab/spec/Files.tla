---- MODULE Files ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
Event(t, op) == 1000 * t + op
Init == s = [pc |-> <<"upload","wait">>, slot |-> 0, event |-> 0, files |-> 0,
             edges |-> 0, creates |-> 0, links |-> 0, keys |-> {}, stale |-> 0]
Upload == /\ s.pc[1] = "upload"
          /\ s' = [s EXCEPT !.pc[1] = "create", !.slot = 1, !.event = Event(1, 1)]
Resume == /\ s.pc[2] = "wait" /\ s.files > 0
          /\ s' = [s EXCEPT !.pc[2] = IF s.slot = 1 THEN "create" ELSE "done",
                   !.stale = 1-s.slot, !.event = Event(2, 3)]
Create(t) == /\ s.pc[t] = "create"
             /\ s' = [s EXCEPT !.pc[t] = "reply", !.event = Event(t, 30), !.creates = @+1]
Reply(t) == /\ s.pc[t] = "reply"
            /\ s' = [s EXCEPT !.pc[t] = "check", !.event = Event(t, IF s.files = 0 THEN 140 ELSE 186), !.files = 1]
Check(t) == /\ s.pc[t] = "check"
            /\ s' = [s EXCEPT !.pc[t] = IF s.edges = 0 THEN "send" ELSE "clear", !.event = 0]
Send(t) == /\ s.pc[t] = "send"
           /\ s' = [s EXCEPT !.pc[t] = "link", !.event = Event(t, 40), !.links = @+1]
Link(t) == /\ s.pc[t] = "link"
           /\ LET key == 1 IN
              s' = [s EXCEPT !.pc[t] = IF key \in s.keys THEN "replay" ELSE "insert", !.event = 0,
                    !.edges = IF key \in s.keys THEN @ ELSE @+1, !.keys = @ \cup {key}]
Deliver(t) == /\ s.pc[t] \in {"insert","replay"}
              /\ s' = [s EXCEPT !.pc[t] = "clear", !.event = Event(t, IF s.pc[t] = "insert" THEN 150 ELSE 186)]
Clear(t) == /\ s.pc[t] = "clear"
            /\ s' = [s EXCEPT !.pc[t] = "done", !.event = 0, !.slot = 0]
Action == Upload \/ Resume \/ (\E t \in 1..2 : Create(t) \/ Reply(t) \/ Check(t) \/ Send(t) \/ Link(t) \/ Deliver(t) \/ Clear(t))
Next == Action \/ UNCHANGED s
Done == s.pc = <<"done","done">>
Observation == <<s.stale,1,s.creates,s.files,s.links,Cardinality(s.keys),s.files,s.edges,1,s.slot>>
Complete == Done => (s.files = 1 /\ s.edges = 1 /\ s.slot = 0)
Durable == (s.pc[1] # "upload" /\ s.edges = 0) => s.slot = 1
NoStale == s.stale = 1 => s.creates = 1
NoRace == s.pc # <<"link","link">>
====
