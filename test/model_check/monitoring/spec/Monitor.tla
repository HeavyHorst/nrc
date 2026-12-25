---- MODULE Monitor ----
EXTENDS Naturals, Sequences
VARIABLE s
Init == s = [pc |-> "start", scenario |-> 0, seq |-> 0, obs |-> 0, failures |-> 0,
             missing |-> 0, episode |-> 0, first |-> 0, ack |-> 0, retired |-> 0,
             queue |-> <<>>, leased |-> FALSE, settled |-> 0, dispatch |-> "idle", event |-> <<>>]
Move(pc,e) == [s EXCEPT !.pc=pc, !.event=e]
Dispatch(d,e) == [s EXCEPT !.dispatch=d, !.event=e]
Choose == /\ s.pc="start" /\ \E n \in 1..4: s'=[Move("sample",<<0,n>>) EXCEPT !.scenario=n]
Inputs == <<1,3,4,1,1,1,1>>
Open == s.first=1 \/ s.episode=2
Status == <<2,s.seq,s.obs,s.failures,s.missing,IF Open THEN 1 ELSE 0,s.retired>>
Incident == <<3,1,s.first,s.ack>>
\* One missing sample and one failed evaluation both break a failure streak.
Sample == /\ s.pc="sample"
          /\ LET n == s.seq+1
                 obs == Inputs[n]
                 count == IF obs=1 THEN s.failures+1 ELSE 0
                 fire == count=2 /\ ~Open
             IN s'=[Move(IF n=7 THEN "reactivated" ELSE "status", <<1,n,obs,1,1>>) EXCEPT
                    !.seq=n, !.obs=obs, !.failures=count, !.missing=IF obs=3 THEN @+1 ELSE 0,
                    !.retired=0, !.episode=IF fire THEN @+1 ELSE @,
                    !.first=IF fire /\ s.episode=0 THEN 1 ELSE @,
                    !.queue=IF fire THEN Append(@,1) ELSE @]
Inspect == /\ s.pc="status" /\ s'=Move(IF s.seq=5 THEN "initial" ELSE "sample",Status)
Initial == /\ s.pc="initial" /\ s'=Move("claim",Incident)
Claim == /\ s.pc \in {"claim","reclaim"} /\ Len(s.queue)>0
         /\ s'=[Move(IF s.pc="claim" THEN "kill" ELSE "race",<<6,1,2,1,Head(s.queue)>>) EXCEPT
                 !.leased=TRUE, !.dispatch=IF s.pc="claim" THEN "idle" ELSE "wrong"]
Kill == /\ s.pc="kill" /\ s'=Move("conflict",<<7>>)
Conflict == /\ s.pc="conflict" /\ s'=Move("value",<<1,s.seq,0,1,0>>)
ValueConflict == /\ s.pc="value" /\ s'=Move("repeat",<<1,s.seq,5,1,0>>)
Repeat == /\ s.pc="repeat" /\ s'=Move("after",<<1,s.seq,s.obs,1,2>>)
After == /\ s.pc="after" /\ s'=Move("reclaim",Status)
\* Acknowledgment uses the original incident revision. Closure invalidates its receipt.
Ack == /\ s.pc="race" /\ s.ack=0
       /\ s'=[Move("other",<<4,1,1>>) EXCEPT !.ack=1]
Other == /\ s.pc="other" /\ s'=Move("ackRetry",<<4,0,0>>)
AckRetry == /\ s.pc="ackRetry" /\ s'=Move("race",<<4,2,1>>)
Close == /\ s.pc="race" /\ Open
         /\ IF s.scenario<=2 THEN
                s'=[Move("staleAck",<<1,6,0,1,1>>) EXCEPT !.seq=6, !.obs=0, !.failures=0,
                    !.first=2, !.queue=Append(@,2+2*s.ack)]
            ELSE s'=[Move("staleRun",<<5,0>>) EXCEPT !.first=3, !.retired=1, !.failures=0]
StaleRun == /\ s.pc="staleRun" /\ s'=Move("staleAck",<<1,6,0,0,0>>)
StaleAck == /\ s.pc="staleAck" /\ s'=Move("closed",<<4,0,1>>)
Closed == /\ s.pc="closed" /\ s'=Move("closedStatus",Incident)
ClosedStatus == /\ s.pc="closedStatus" /\ s'=Move("restart",Status)
\* The dispatcher can settle the firing event before or after the operator or evaluator acts.
Wrong == /\ s.dispatch="wrong" /\ s.leased /\ s'=Dispatch("settle",<<6,2,9,0,0>>)
Settle == /\ s.dispatch="settle" /\ s.leased /\ Len(s.queue)>0
          /\ s'=[Dispatch(IF s.settled=0 THEN "receipt" ELSE "drained",<<6,2,4,1,0>>) EXCEPT
                 !.settled=@+1, !.queue=Tail(@), !.leased=FALSE]
Restart == /\ s.pc="restart" /\ s.dispatch="receipt" /\ s'=Move("retry",<<7>>)
Retry == /\ s.pc="retry" /\ s'=Move("settlement",<<6,3,9,0,0>>)
Replay == /\ s.pc="settlement" /\ s.settled=1 /\ s'=Move("survived",<<6,2,4,1,0>>)
Survived == /\ s.pc="survived" /\ s'=Move("snapshot",Incident)
Snapshot == /\ s.pc="snapshot" /\ s'=Move("drain",Status)
Drain == /\ s.pc="drain" /\ ~s.leased
         /\ IF Len(s.queue)>0 THEN s'=[Dispatch("settle",<<6,1,2,1,Head(s.queue)>>) EXCEPT !.leased=TRUE]
            ELSE s'=Move(IF s.retired=1 THEN "sample" ELSE "done",<<6,1,0,0,0>>)
Reactivated == /\ s.pc="reactivated" /\ s'=Move("opened",Status)
Opened == /\ s.pc="opened" /\ s.episode=2 /\ s'=Move("again",<<3,s.episode,1,0>>)
Again == /\ s.pc="again" /\ s'=Move("active",<<5,1>>)
Active == /\ s.pc="active" /\ s'=Move("second",Status)
Second == /\ s.pc="second" /\ s.episode=2 /\ s'=Move("previous",<<3,s.episode,1,0>>)
Previous == /\ s.pc="previous" /\ s'=Move("done",Incident)
Action == Choose \/ Sample \/ Inspect \/ Initial \/ Claim \/ Kill \/ Conflict \/ ValueConflict \/ Repeat \/ After
          \/ Ack \/ Other \/ AckRetry \/ Close \/ StaleRun \/ StaleAck \/ Closed \/ ClosedStatus
          \/ Wrong \/ Settle \/ Restart \/ Retry \/ Replay \/ Survived \/ Snapshot \/ Drain
          \/ Reactivated \/ Opened \/ Again \/ Active \/ Second \/ Previous
Done == s.pc="done"
Next == Action \/ (Done /\ UNCHANGED s)
Accounting == Len(s.queue)+s.settled=s.episode+(IF s.first=2 THEN 1 ELSE 0)
Expected == IF s.episode=0 THEN <<>> ELSE IF s.first=2 THEN <<1,2+2*s.ack>>
            ELSE IF s.episode=2 THEN <<1,1>> ELSE <<1>>
FIFO == s.queue=SubSeq(Expected,s.settled+1,Len(Expected))
Threshold == s.seq<5 => s.episode=0 /\ s.failures<2
Removed == s.retired=1 => s.first=3 /\ ~Open
Lease == s.leased => Len(s.queue)>0
NoEarly == ~(s.pc="race" /\ s.settled=1)
NoLate == ~(s.pc="restart" /\ s.leased /\ s.first=2 /\ s.ack=1)
====
