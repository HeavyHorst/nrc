---- MODULE Load ----
EXTENDS Naturals, Sequences
VARIABLE s

\* One writer port, independently ready connections. The two retry ranks
\* straddle a group boundary. Explore both edges and the observed interior.
Init == s \in {[a |-> 0, refused |-> 0, ack |-> 0, sent |-> 0, credits |-> 0,
               peers |-> <<b,c>>, rows |-> <<0,0,0>>, check |-> 0, event |-> <<>>] :
               b \in {49,57,64}, c \in {65,73,80}}
Workspace(n) == IF n=s.peers[1] THEN 1 ELSE IF n=s.peers[2] THEN 2 ELSE 0
Idle == s.ack=s.sent
Full == s.credits=48
Done == s.check=7

Admit == /\ Idle /\ ~Full /\ s.a<112
         /\ LET n == s.a+1 IN
            s'=[s EXCEPT !.a=n, !.credits=@+1,
                         !.event= <<1,n,Workspace(n),s.credits+1>>]
Refuse == /\ Idle /\ Full /\ s.refused<2
          /\ LET w == s.refused+1 IN
             s'=[s EXCEPT !.refused=w, !.event= <<2,s.peers[w],w,s.credits>>]
Dispatch == /\ Idle /\ s.refused=2 /\ s.credits>0 /\ (Full \/ s.a=112)
            /\ LET count == IF s.credits>32 THEN 32 ELSE s.credits IN
               s'=[s EXCEPT !.sent=@+count, !.event= <<3,s.sent+1,count>>]
\* ACKs are collected by the harness in dispatch order across sockets.
\* Credit returns are abstracted at collection; no refill until the last ACK.
Collect == /\ s.ack<s.sent
           /\ LET slot == s.ack+1
                  n == slot
                  w == Workspace(n)
              IN s'=[s EXCEPT !.ack=slot, !.credits=@-1, !.rows[w+1]=@+1,
                              !.event= <<4,n,w,s.rows[w+1]>>]
Audit == /\ s.ack=112 /\ ~Done
         /\ s'=[s EXCEPT !.check=@+1,
                         !.event= CASE s.check=0 -> <<5,s.credits>>
                                    [] s.check \in {1,2} -> <<8,s.check,s.peers[s.check]>>
                                    [] s.check=6 -> <<7,50>>
                                    [] OTHER -> <<6,s.check-3,s.rows[s.check-2]>>]
Step == Admit \/ Refuse \/ Dispatch \/ Collect \/ Audit
Next == Step \/ (Done /\ UNCHANGED s)

Capacity == s.credits=s.a-s.ack /\ s.credits \in 0..48 /\ s.ack<=s.sent /\ s.sent<=s.a
Overload == s.refused>0 => s.a>=48
\* No peer may wait past its bounded dispatch. Both must finish while
\* at least sixteen accepted jobs still await dispatch, before final drain.
PeerBound == /\ (s.ack>=64 => s.rows[2]=1)
             /\ (s.ack>=96 => s.rows[3]=1)
             /\ (s.ack \in {64,96} => s.a>=s.ack+16)
DrainExact == Done => s.credits=0 /\ s.rows= <<110,1,1>> /\ s.refused=2
====
