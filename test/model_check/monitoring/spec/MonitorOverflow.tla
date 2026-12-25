---- MODULE MonitorOverflow ----
EXTENDS Naturals, Sequences
VARIABLE s
\* Count only transitions missed by this lane, not unrelated global ID allocations.
Init == s = [pc |-> "fill", cycle |-> 0, version |-> 0, cleared |-> 0,
             lost |-> 0, token |-> 0, open |-> 0, seen |-> 0,
             interrupted |-> FALSE, replacements |-> 0, event |-> <<>>]
Move(pc,e) == [s EXCEPT !.pc=pc, !.event=e]
\* The first backlog includes an original firing; the second is all other routes.
Fill == /\ s.pc="fill" /\ s.lost=0
        /\ LET n == IF s.cycle=0 THEN 2 ELSE 33
           IN s'=[Move(IF s.cycle=0 THEN "old" ELSE "routes",<<0,10000,0,n,0,0>>) EXCEPT
                  !.cycle=@+1, !.version=@+n, !.lost=n, !.open=IF s.cycle=0 THEN 1 ELSE n,
                  !.interrupted=FALSE]
Old == /\ s.pc="old" /\ s'=Move("drain",<<1,2,0,s.lost,0,0>>)
Drain == /\ s.pc="drain" /\ s'=Move("claim",<<2,4,0,s.lost,0,0>>)
Routes == /\ s.pc="routes" /\ s.lost>0 /\ s'=Move("claim",<<6,5,0,0,1,0>>)
Claim == /\ s.pc="claim" /\ s.lost>0
         /\ s'=[Move(IF s.interrupted /\ s.cycle=1 THEN "delayed" ELSE "page",
                     <<1,2,1,s.lost,0,0>>) EXCEPT !.token=s.version, !.seen=0]
\* Once a new token owns the lane, an old page is rejected without a frame.
Delayed == /\ s.pc="delayed" /\ s'=Move("page",<<7,19,0,0,0,0>>)
Page == /\ s.pc="page" /\ s.token=s.version
        /\ LET remaining == s.open-s.seen
               count == IF remaining>32 THEN 32 ELSE remaining
               cursor == IF remaining>32 THEN 3+s.seen+count ELSE 0
           IN s'=[Move(IF cursor=0 THEN "ack" ELSE "page",<<7,6,1,s.lost,count,cursor>>) EXCEPT
                  !.seen=@+count]
\* One recovery can race a page or a retry of the last page before settlement.
Interrupt == /\ s.pc \in {"page","ack"} /\ ~s.interrupted /\ s.open>0
             /\ s'=[Move("ack",<<7,7,1,s.lost+1,0,0>>) EXCEPT !.version=@+1,
                    !.lost=@+1, !.open=@-1, !.interrupted=TRUE]
\* Each cycle includes the recovery. It can precede any page or follow the last.
Ack == /\ s.pc="ack" /\ s.interrupted
       /\ LET current == s.token=s.version
              left == IF current THEN 0 ELSE s.lost
              dest == IF ~current THEN "claim" ELSE IF s.cycle=1 THEN "fill" ELSE "done"
          IN s'=[Move(dest,<<2,4,1,left,0,0>>) EXCEPT !.lost=left, !.token=0,
                 !.cleared=IF current THEN s.token ELSE @,
                 !.replacements=IF current /\ s.interrupted THEN @+1 ELSE @]
Action == Fill \/ Old \/ Drain \/ Routes \/ Claim \/ Delayed \/ Page \/ Interrupt \/ Ack
Done == s.pc="done"
Next == Action \/ (Done /\ UNCHANGED s)
Safety == /\ s.lost+s.cleared=s.version
          /\ (s.pc="fill" => s.open=0)
          /\ (s.pc="ack" /\ s.token=s.version => s.seen=s.open)
          /\ (Done => s.lost=0 /\ s.cycle=2 /\ s.open=32 /\ s.replacements=2)
Hunt == ~(Done /\ s.replacements=2 /\ s.open=32)
====
