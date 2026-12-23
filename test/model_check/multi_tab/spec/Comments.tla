---- MODULE Comments ----
EXTENDS Naturals, Sequences
VARIABLE s
Tabs == 1..2
Empty == <<0,0>>
Home == <<1,1>>
Namespace(login,room) == <<login,room>>
Init == s = [slot |-> 0, started |-> {}, confirmed |-> {}, held |-> Empty,
             actor |-> 0, op |-> 0, scope |-> Home,
             cached |-> Empty, sent |-> Empty, rows |-> Empty, event |-> 0, restart |-> 0]

\* Observe at the response gate, before the application handles the frame.
Write(t,k) ==
    /\ s.held[t] = 0 /\ s.sent[t] = 0
    /\ IF k \in s.started THEN s.cached[t] = k /\ s.slot = k ELSE s.slot = 0
    /\ s' = [s EXCEPT !.slot = k, !.started = @ \cup {k}, !.cached[t] = k, !.sent[t] = k, !.event = 0]
Store(t) ==
    /\ s.sent[t] # 0
    /\ LET k == s.sent[t]
           hit == s.rows[k] > 0 IN
       s' = [s EXCEPT !.sent[t] = 0, !.held[t] = k, !.rows[k] = IF hit THEN @ ELSE @+1,
                      !.actor = t, !.op = k, !.scope = Home, !.event = IF hit THEN 186 ELSE 140]
Read(t) == /\ s.held[t] = 0 /\ s.sent[t] = 0 /\ s.slot # 0
           /\ s' = [s EXCEPT !.cached[t] = s.slot, !.actor = t, !.op = s.slot,
                    !.scope = Home, !.event = IF s.restart = 0 THEN 2 ELSE 8]
Ack(t) == LET k == s.held[t] IN
          /\ k # 0
          /\ s' = [s EXCEPT !.held[t] = 0, !.confirmed = @ \cup {k},
                   !.slot = IF @ = k THEN 0 ELSE @, !.actor = t, !.op = k, !.scope = Home,
                   !.event = IF s.restart = 0 THEN 2*t+1 ELSE 11-t]
Stale(t) == /\ s.cached[t] # 0 /\ s.cached[t] # s.slot
            /\ s' = [s EXCEPT !.event = 4, !.actor = t, !.op = s.cached[t], !.scope = Home]
Restart == /\ s.restart < 2
           /\ s' = [s EXCEPT !.held = Empty, !.cached = Empty, !.sent = Empty,
                    !.actor = 1, !.op = 0, !.scope = IF s.restart = 0 THEN <<0,1>> ELSE <<1,0>>,
                    !.restart = @+1, !.event = 6+s.restart]
Action == Restart \/ (\E t \in Tabs : Read(t) \/ Ack(t) \/ Stale(t) \/ Store(t) \/ (\E k \in 1..2 : Write(t,k)))
Next == Action \/ UNCHANGED s
Visible == IF Namespace(s.scope[1],s.scope[2]) = Namespace(1,1) THEN s.slot ELSE 0
Observation == <<s.event,Visible,s.scope[2]*s.rows[1],s.scope[2]*s.rows[2],s.scope[1],s.scope[2],s.actor,s.op>>
Done == s.restart = 2 /\ s.slot = 0 /\ s.sent = Empty /\ s.held = Empty /\ s.confirmed = {1,2} /\ s.rows = <<1,1>>
Once == \A k \in 1..2 : s.rows[k] <= 1
Retired == s.slot \notin s.confirmed
Pending == \A k \in s.started \ s.confirmed : s.slot = k
Isolated == s.scope[1] = 0 => Visible = 0
Workspace == s.scope[2] = 0 => Visible = 0
NoLate == ~(s.event = 5 /\ s.slot = 2 /\ 1 \in s.confirmed)
====
