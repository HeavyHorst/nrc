---- MODULE Blend ----
EXTENDS Naturals, Sequences
VARIABLE s
\* KiB representatives of the measured small/large charge classes. The
\* projection checks both endpoints against exact production byte limits.
Limit == 10240
Large == 1144
Cost(i) == IF i \in 2..9 THEN Large ELSE 2
Init == s = [n |-> 0, bytes |-> 0, refused |-> FALSE, timer |-> FALSE,
             read |-> FALSE, stillFull |-> FALSE, retried |-> FALSE, sent |-> 0, collected |-> 0,
             tasks |-> 0, page |-> 0, extra |-> FALSE, done |-> FALSE, event |-> <<>>]
Done == s.done
Admit == /\ s.n<48 /\ (s.n#9 \/ s.refused)
         /\ LET n == s.n+1 IN
            /\ s.bytes+Cost(n)<=Limit
            /\ s'=[s EXCEPT !.n=n, !.bytes=@+Cost(n), !.event= <<1,n,Cost(n)>>]
Reject == /\ ~s.refused /\ s.bytes+Large>Limit /\ s.n<48
          /\ s'=[s EXCEPT !.refused=TRUE, !.event= <<2>>]
Tick == /\ s.n=48 /\ ~s.timer
        /\ s'=[s EXCEPT !.timer=TRUE, !.event= <<3>>]
Read == /\ ~s.read /\ s.timer /\ s.bytes+1026<=16384
        /\ s'=[s EXCEPT !.read=TRUE, !.event= <<4>>]
StillFull == /\ s.read /\ s.timer /\ s.n=48 /\ ~s.stillFull
             /\ s'=[s EXCEPT !.stillFull=TRUE, !.event= <<11>>]
Dispatch == /\ s.timer /\ s.read /\ s.stillFull /\ s.sent=s.collected /\ s.sent<s.n
            /\ LET count == IF s.n-s.sent>32 THEN 32 ELSE s.n-s.sent
                   page == IF s.sent+count=49 THEN count ELSE 0
               IN s'=[s EXCEPT !.sent=@+count, !.event= <<6,s.sent+1,count,page>>]
Retry == /\ s.collected=1 /\ ~s.retried /\ s.bytes+2<=Limit
         /\ s'=[s EXCEPT !.retried=TRUE, !.n=@+1, !.bytes=@+2, !.event= <<5>>]
Collect == /\ s.collected<s.sent /\ (s.collected#1 \/ s.retried)
           /\ LET i == s.collected+1 IN
              s'=[s EXCEPT !.collected=i, !.bytes=@-Cost(i),
                     !.tasks=@+(IF i=49 THEN 0 ELSE IF i \in 2..9 THEN 30 ELSE 1),
                     !.page=@+(IF i=49 THEN 1 ELSE 0), !.event=IF i=49 THEN <<8>> ELSE <<7,i>>]
Extra == /\ s.collected=49 /\ ~s.extra /\ s.bytes+Large<=Limit
         /\ s'=[s EXCEPT !.tasks=@+30, !.extra=TRUE, !.event= <<9>>]
Audit == /\ s.extra /\ ~Done /\ s'=[s EXCEPT !.done=TRUE, !.event= <<10>>]
Step == Admit \/ Reject \/ Tick \/ Read \/ StillFull \/ Dispatch \/ Retry \/ Collect \/ Extra \/ Audit
Next == Step \/ (Done /\ UNCHANGED s)
Credits == s.bytes \in 0..Limit /\ s.n-s.collected<=48 /\ (s.collected>1 => s.retried)
Exact == Done => s.bytes=0 /\ s.tasks=310 /\ s.page=1 /\ s.read /\ s.refused
====
