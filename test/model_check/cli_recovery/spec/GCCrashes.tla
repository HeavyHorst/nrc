---- MODULE GCCrashes ----
EXTENDS Naturals, Sequences
VARIABLE s
\* active is a two-blob bitmask. q counts batch entries including manifest
\* and marker. peer=1 makes the first blob live after quarantine.
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, active |-> 3, q |-> 0,
            temp |-> 0, blocked |-> 0, again |-> 0, log |-> <<>>]
Init == s=Initial
Manifest(k,p) == /\ k \notin 5..7 \/ p=1
                 /\ s'=[s EXCEPT !.pc=1, !.cut=k, !.peer=p, !.q=1]
Move(bit) == s'=[s EXCEPT !.active=@-bit, !.q=@+1]
Prepare == \/ /\ s.pc=0 /\ \E k \in 1..10, p \in 0..1: Manifest(k,p)
           \/ /\ s.pc=1 /\ s.q<s.cut
              /\ \/ /\ s.q=1 /\ Move(1)
                 \/ /\ s.q=2 /\ Move(2)
                 \/ /\ s.q=3 /\ s'=[s EXCEPT !.q=4, !.pc=2]
           \/ /\ s.pc=2 /\ s.cut>4
              /\ \/ /\ s.peer=0 /\ s'=[s EXCEPT !.pc=4]
                 \/ /\ s.peer=1 /\ s'=[s EXCEPT !.pc=3, !.temp=1]
           \/ /\ s.pc=3 /\ s.temp=1 /\ s.cut>5 /\ s'=[s EXCEPT !.temp=2]
           \/ /\ s.pc=3 /\ s.temp=2 /\ s.cut>6
              /\ s'=[s EXCEPT !.pc=4, !.active=1, !.temp=0]
           \/ /\ s.pc=4 /\ s.cut>=9 /\ s.q=4 /\ s'=[s EXCEPT !.q=1]
           \/ /\ s.pc=4 /\ s.cut=10 /\ s.q=1 /\ s'=[s EXCEPT !.q=0]
Stop == /\ \/ /\ s.pc=1 /\ s.q=s.cut
           \/ /\ s.pc=2 /\ s.cut=4
           \/ /\ s.pc=3 /\ s.cut=s.temp+4
           \/ /\ s.pc=4 /\ (s.cut \in 7..8 \/ s.cut+s.q=10)
        /\ s'=[s EXCEPT !.pc=5, !.log= <<s.active,s.q,s.temp>>]
Unsafe == s.q \in 1..3
Retry(expired) ==
    LET b == IF Unsafe THEN 1 ELSE 0
        a == IF b=1 THEN s.active ELSE IF s.peer=1 THEN 1 ELSE s.active
        q == IF b=1 THEN s.q ELSE IF expired THEN 0 ELSE s.q
    IN s'=[s EXCEPT !.pc=@+1, !.active=a, !.q=q, !.blocked=b,
                    !.temp=0, !.log=@ \o <<b,a,q>>]
Repeat == s.pc=7 /\ s'=[s EXCEPT !.pc=8, !.again=s.blocked]
Action == \/ Prepare \/ Stop
          \/ /\ s.pc \in 5..6 /\ Retry(s.pc=6)
          \/ Repeat
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer>> \o s.log \o <<s.again>>
Moved == s.pc=1 => s.active= <<3,2,0>>[s.q]
Atomic == s.temp>0 => s.active=0 /\ s.q=4
Published == s.pc=4 => s.active=s.peer
Closed == s.pc>=6 /\ s.cut \in {1,2,3,9} =>
          s.blocked=1 /\ s.active=s.log[1] /\ s.q=s.log[2]
Retention == s.pc=6 => s.q=s.log[2]
Live == s.pc>=6 /\ s.blocked=0 => s.active=s.peer
Purged == s.pc>=7 /\ s.blocked=0 => s.q=0
Stable == s.pc=8 => s.again=s.blocked
NoLate == ~(s.pc=8 /\ s.cut=10 /\ s.peer=1 /\ s.active=1 /\ s.q=0)
====
