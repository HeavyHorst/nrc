---- MODULE MonitorRace ----
EXTENDS Naturals, Sequences
VARIABLE s

Init == s = [pc |-> "start", scenario |-> 0, event |-> <<>>,
             db |-> [rev |-> 1, last |-> 0, seq |-> 0, value |-> 0, failures |-> 0,
                     open |-> 0, commits |-> 0]]
Move(pc,e) == [s EXCEPT !.pc=pc, !.event=e]
Choose == /\ s.pc="start"
          /\ \E n \in 1..4: s'=[Move("first",<<0,n>>) EXCEPT !.scenario=n]

\* Try both linearizations except for the two ordered edit controls.
\* Sequence zero denotes the operator's edit, not an evaluator request.
Run(seq,rev,value) == [seq |-> seq, rev |-> rev, value |-> value]
Edit == Run(0,2,0)
Apply(d,r) ==
    IF r.seq=0 THEN [db |-> [d EXCEPT !.rev=r.rev], result |-> 1]
    ELSE IF r.rev#d.rev THEN [db |-> d, result |-> 0]
    ELSE IF r.seq<=d.seq THEN
        LET exact == r.seq=d.seq /\ r.rev=d.last /\ r.value=d.value
        IN [db |-> d, result |-> IF exact THEN 2 ELSE 0]
    ELSE LET count == IF d.last=r.rev THEN d.failures+1 ELSE 1
             threshold == IF r.rev=1 THEN 3 ELSE 2
         IN [db |-> [d EXCEPT !.seq=r.seq, !.last=r.rev, !.value=r.value,
                      !.failures=count, !.open=IF count>=threshold THEN 1 ELSE @,
                      !.commits=@+1], result |-> 1]
Pair(pc,next,left,right) ==
    /\ s.pc=pc
    /\ \E i \in (IF right=Edit /\ s.scenario>2 THEN {s.scenario-2} ELSE 1..2):
        LET requests == <<left,right>>
            first == Apply(s.db,requests[i])
            second == Apply(first.db,requests[3-i])
            a == IF i=1 THEN first.result ELSE second.result
            b == IF i=1 THEN second.result ELSE first.result
            row == IF right=Edit THEN <<3,a>> ELSE <<1,a,b>>
        IN s'=[Move(next,row) EXCEPT !.db=second.db]
Status(pc,next) == /\ s.pc=pc
                   /\ s'=Move(next,<<2,s.db.seq,s.db.value,s.db.failures,s.db.open>>)
Restart(pc,next) == /\ s.pc=pc /\ s'=Move(next,<<4>>)
Action == \/ Choose
          \/ Pair("first","before",Run(1,1,1),Run(1,1,s.scenario))
          \/ Status("before","kill")
          \/ Restart("kill","retry")
          \/ Pair("retry","after",Run(1,1,1),Run(1,1,s.scenario))
          \/ Status("after","edit")
          \/ Pair("edit","restart",Run(2,1,3),Edit)
          \/ Restart("restart","persisted")
          \/ Status("persisted","fence")
          \/ Pair("fence","checked",Run(2,1,3),Run(2,2,4))
          \/ Status("checked","final")
          \/ Pair("final","inspect",Run(3,2,5),Run(3,2,5))
          \/ Status("inspect","done")
Done == s.pc="done"
Next == Action \/ (Done /\ UNCHANGED s)

\* No gaps in this workload: each sequence commits exactly once. Only a new-
\* revision run 2 can contribute to a firing streak with run 3.
Safety == /\ s.db.commits=s.db.seq
          /\ (s.pc="before" => s.event \in (IF s.scenario=1 THEN {<<1,1,2>>,<<1,2,1>>}
                                             ELSE {<<1,1,0>>,<<1,0,1>>}))
          /\ (s.pc="checked" => s.event[2]=0 /\ s.db.seq=2 /\
              (IF s.db.value=3 THEN s.db.failures=2 /\ s.event[3]=0
               ELSE s.db.value=4 /\ s.db.failures=1 /\ s.event[3]=1))
          /\ (s.db.open=1 <=> s.db.seq=3 /\ s.db.failures=2)
          /\ (Done => s.db.seq=3 /\ s.db.last=2 /\ s.db.failures \in 1..2)
Hunt == ~(Done /\ s.scenario=2 /\ s.db.open=1)
RunFirst == ~(Done /\ s.scenario=2 /\ s.db.failures=1 /\ s.db.open=0)
====
