---- MODULE Trace ----
EXTENDS Match, Json, IOUtils
VARIABLE pc
logs == ndJsonDeserialize(IOEnv.JSON)
Event(t) == logs[t][pc[t]]
Remaining == {t \in DOMAIN logs : pc[t] <= Len(logs[t])}
ViablePIDs == {t \in Remaining : ~\E u \in Remaining : Event(u).stop < Event(t).start}
Start == Init /\ Len(logs) \in {3,4} /\ pc = [t \in DOMAIN logs |-> 1]
Advance == \E t \in ViablePIDs :
    LET e == Event(t) j == e.job IN
    /\ Step(e.op,j)
    /\ Matches(t,e,j)
    /\ pc' = [pc EXCEPT ![t] = @+1]
\* Category B asks for ONE complete linearization. A dead branch proves nothing.
\* TLC must produce a witness against this negative invariant, never just exit 0.
Complete == Remaining = {} /\ Done
NoMatch == ~Complete

\* Replay the chosen path with temporal checking, including its terminal state.
Witness == ndJsonDeserialize(IOEnv.WITNESS)
Index == pc[1]+pc[2]+pc[3]-2 + (IF Len(logs) = 4 THEN pc[4]-1 ELSE 0)
Replay == (Advance /\ pc' = Witness[Index])
          \/ (Complete /\ UNCHANGED <<vars,pc>>)
allVars == <<vars,pc>>
ReplaySpec == Start /\ [][Replay]_allVars /\ WF_allVars(Replay)
TraceMatched == <>Complete
====
