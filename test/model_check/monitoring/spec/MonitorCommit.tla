---- MODULE MonitorCommit ----
EXTENDS Naturals, Sequences
VARIABLE s

\* One first failure opens an incident with one webhook route. Counts in
\* order: run receipt, instance, episode, incident, webhook, capture page.
Empty == <<0,0,0,0,0,0>>
Applied == <<1,1,1,1,1,1>>
Init == s = [pc |-> "start", phase |-> 0, rows |-> Empty, replay |-> 0, event |-> <<>>]
Move(pc,e) == [s EXCEPT !.pc=pc, !.event=e]

\* The process dies without an ACK, either before COMMIT or after success.
Crash == /\ s.pc="start"
         /\ \E n \in 1..2:
              s'=[Move("inspect",<<0,n>>) EXCEPT !.phase=n, !.rows=IF n=1 THEN Empty ELSE Applied]
Inspect == /\ s.pc="inspect"
           /\ s'=Move("retry",<<1>> \o s.rows)
Retry == /\ s.pc="retry"
         /\ LET replay == s.rows[1]
            IN s'=[Move("verify",<<2,1,replay>>) EXCEPT !.replay=replay,
                    !.rows=IF replay=1 THEN s.rows ELSE Applied]
Verify == /\ s.pc="verify"
          /\ s'=Move("done",<<3>> \o s.rows)
Action == Crash \/ Inspect \/ Retry \/ Verify
Done == s.pc="done"
Next == Action \/ (Done /\ UNCHANGED s)
Safety == /\ s.rows \in {Empty,Applied}
          /\ (s.pc \in {"inspect","retry"} => (s.rows=Applied) = (s.phase=2))
          /\ (s.pc \in {"verify","done"} => s.rows=Applied /\ s.replay+1=s.phase)
Hunt == ~(Done /\ s.phase=2 /\ s.replay=1 /\ s.rows=Applied)
====
