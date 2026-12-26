---- MODULE Pressure ----
EXTENDS Naturals, Sequences
VARIABLE s

\* One writer port. The harness offers two ticks at capacity, releasing
\* a group and refilling between them. The third tick gets a free slot
\* after 16..31 queued writers. No guarantee if every tick sees a full port.
Init == s \in {[rank |-> r, used |-> 0, admitted |-> 0, refused |-> 0,
               sent |-> 0, collected |-> 0, acks |-> 0, pages |-> 0,
               drained |-> FALSE, event |-> <<>>] : r \in 81..96}
Idle == s.sent=s.collected
Full == s.used=48
Done == s.drained

Admit == /\ Idle /\ ~Full /\ s.admitted<112
         /\ LET n == s.admitted+1 IN
            s'=[s EXCEPT !.used=@+1, !.admitted=n,
                         !.event= <<IF n=s.rank THEN 3 ELSE 1,n,s.used+1>>]
Refuse == /\ Idle /\ Full /\ s.refused<2 /\ s.sent=32*s.refused
          /\ s'=[s EXCEPT !.refused=@+1, !.event= <<2,s.admitted,s.used>>]
Dispatch == /\ Idle /\ s.used>0 /\ (Full \/ s.admitted=112)
            /\ (s.refused=2 \/ s.sent<32*s.refused)
            /\ LET count == IF s.used>32 THEN 32 ELSE s.used
                   pos == IF s.sent<s.rank /\ s.rank<=s.sent+count THEN s.rank-s.sent ELSE 0
               IN s'=[s EXCEPT !.sent=@+count, !.event= <<4,s.sent+1,count,pos>>]
\* Collect in group order; no further admissions until the whole group
\* has returned its credits. The last group stays gated until the page lands.
Collect == /\ s.collected<s.sent
           /\ LET n == s.collected+1
                  page == n=s.rank
              IN IF page THEN s'=[s EXCEPT !.collected=n, !.used=@-1, !.pages=@+1,
                                           !.event= <<6,n,s.admitted-n>>]
                         ELSE s'=[s EXCEPT !.collected=n, !.used=@-1, !.acks=@+1,
                                           !.event= <<5,n,s.acks>>]
Drain == /\ s.collected=112 /\ ~Done
         /\ s'=[s EXCEPT !.drained=TRUE, !.event= <<7,s.acks,s.used>>]
Step == Admit \/ Refuse \/ Dispatch \/ Collect \/ Drain
Next == Step \/ (Done /\ UNCHANGED s)

Capacity == s.used=s.admitted-s.collected /\ s.used \in 0..48 /\ s.collected<=s.sent /\ s.sent<=s.admitted
Refusal == s.refused>0 => s.admitted>=16+32*s.refused
RetryBound == /\ (s.collected>=96 => s.pages=1)
              /\ (s.collected=96 => s.used=16)
DrainExact == Done => s.used=0 /\ s.refused=2 /\ s.acks=111 /\ s.pages=1
====
