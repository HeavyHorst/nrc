---- MODULE Pressure ----
EXTENDS Naturals, Sequences
VARIABLE s

\* A single tick sees 48 writers. The first release must admit the page
\* behind all 47 remaining writers, before the rest of the group drains.
Init == s = [used |-> 0, admitted |-> 0, refused |-> 0,
               sent |-> 0, collected |-> 0, acks |-> 0, pages |-> 0,
               drained |-> FALSE, event |-> <<>>]
Idle == s.sent=s.collected
Full == s.used=48
Done == s.drained

Retry == s.collected=1 /\ s.admitted=48
Admit == /\ (Idle \/ Retry) /\ ~Full /\ s.admitted<112
         /\ LET n == s.admitted+1 IN
            s'=[s EXCEPT !.used=@+1, !.admitted=n,
                         !.event= <<IF Retry THEN 3 ELSE 1,n,s.used+1>>]
Refuse == /\ Idle /\ Full /\ s.refused=0
          /\ s'=[s EXCEPT !.refused=@+1, !.event= <<2,s.admitted,s.used>>]
Dispatch == /\ Idle /\ s.used>0 /\ (Full \/ s.admitted=112)
            /\ s.refused=1
            /\ LET count == IF s.used>32 THEN 32 ELSE s.used
                   pos == IF s.sent<49 /\ 49<=s.sent+count THEN 49-s.sent ELSE 0
               IN s'=[s EXCEPT !.sent=@+count, !.event= <<4,s.sent+1,count,pos>>]
\* Clients refill only after each group; the worker retries inside the drain.
Collect == /\ s.collected<s.sent /\ ~Retry
           /\ LET n == s.collected+1
                  page == n=49
              IN IF page THEN s'=[s EXCEPT !.collected=n, !.used=@-1, !.pages=@+1,
                                           !.event= <<6,n,s.admitted-n>>]
                         ELSE s'=[s EXCEPT !.collected=n, !.used=@-1, !.acks=@+1,
                                           !.event= <<5,n,s.acks>>]
Drain == /\ s.collected=112 /\ ~Done
         /\ s'=[s EXCEPT !.drained=TRUE, !.event= <<7,s.acks,s.used>>]
Step == Admit \/ Refuse \/ Dispatch \/ Collect \/ Drain
Next == Step \/ (Done /\ UNCHANGED s)

Capacity == s.used=s.admitted-s.collected /\ s.used \in 0..48 /\ s.collected<=s.sent /\ s.sent<=s.admitted
Refusal == s.refused>0 => s.admitted>=48
RetryBound == /\ (s.collected>=2 => s.admitted>=49)
              /\ (s.collected>=49 => s.pages=1)
              /\ (s.collected=49 => s.used=31)
DrainExact == Done => s.used=0 /\ s.refused=1 /\ s.acks=111 /\ s.pages=1
====
