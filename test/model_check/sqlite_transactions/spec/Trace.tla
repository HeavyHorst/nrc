---- MODULE Trace ----
EXTENDS Match, Json, IOUtils
VARIABLES pc, trial
logs == ndJsonDeserialize(IOEnv.JSON)
Trials == CASE Pair -> 128 [] Mode = 3 -> 256 [] OTHER -> 1
PerLane == Cardinality(Readers)
Event(t) == logs[t][pc[t]]
Remaining == {t \in 1..2 : pc[t] <= PerLane*(trial+1)}
Earliest(t) == Event(t).point_start
Latest(t) == Event(t).point_stop
ViablePIDs == {t \in Remaining : ~\E u \in Remaining : Latest(u) < Earliest(t)}
StartAt(i) == /\ Init /\ pc = <<PerLane*i+1,PerLane*i+1>> /\ trial = i
              /\ Len(logs) = 2 /\ \A t \in 1..2 : Len(logs[t]) = PerLane*Trials
Start == StartAt(0)
Consume == \E t \in ViablePIDs :
    LET e == Event(t) j == e.job IN
    /\ e.trial = trial /\ UNCHANGED trial
    /\ Step(e.op,j)
    /\ Matches(t,e,j)
    /\ pc' = [pc EXCEPT ![t] = @+1]
\* A reset is possible only after a complete witness for the previous database.
Reset == /\ Remaining = {} /\ Done /\ trial+1 < Trials
         /\ trial' = trial+1 /\ UNCHANGED pc
         /\ history' = <<>> /\ committed' = {} /\ views' = EmptyViews
Advance == Consume \/ Reset
Complete == Remaining = {} /\ Done /\ trial+1 = Trials
NoMatch == ~Complete
Witness == ndJsonDeserialize(IOEnv.WITNESS)
allVars == <<vars,pc,trial>>
\* Search collects all witnesses in one pass. Replay each pair from an
\* independent initial state, without a reset or access to the next pair.
ReplayStart == IF Pair THEN \E i \in 0..(Trials-1) : StartAt(i) ELSE Start
ReplayDone == IF Pair THEN Remaining = {} /\ Done ELSE Complete
ReplayStep == IF Pair THEN Consume ELSE Advance
Replay == (ReplayStep /\ pc' = Witness[(Cardinality(Jobs)+1)*trial+Len(history)+1]) \/ (ReplayDone /\ UNCHANGED allVars)
ReplaySpec == ReplayStart /\ [][Replay]_allVars /\ WF_allVars(Replay)
TraceMatched == <>ReplayDone
====
