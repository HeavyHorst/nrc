---- MODULE Repeat ----
EXTENDS Naturals, Sequences
VARIABLE s
\* Views: document preview, number of first and second replies.
Empty == <<0,0,0>>
Seed == <<1,0,0>>
Initial == [n |-> 1, phase |-> 0, todo |-> {1,2,3}, a |-> Seed, b |-> Seed,
            db |-> Seed, reply |-> <<0,0>>, retry |-> FALSE, lost |-> FALSE,
            event |-> 0, dispatched |-> 0, deletion |-> 0, interrupted |-> FALSE]
Init == s=Initial
Bit(p) == IF p THEN 1 ELSE 0
\* One joint step pairs the matching positions on the two ordered streams.
\* 1 and 2 originate on A, 3 on B. A can stop dispatching at any prefix.
Write(v,e) == IF e=2 THEN [v EXCEPT ![s.n+1]=@+1]
              ELSE [v EXCEPT ![1]=2*s.n + Bit(e=3)]
Send == /\ s.phase=0
        /\ \E e \in s.todo, deliver \in BOOLEAN :
            /\ e=2 => 1 \notin s.todo
            /\ deliver => ~s.lost
            /\ s'=[s EXCEPT !.todo=@ \ {e}, !.event=e, !.dispatched=Bit(deliver),
                   !.db=Write(@,e), !.b=Write(@,e), !.lost=~deliver,
                   !.a=IF deliver THEN Write(@,e) ELSE @,
                   !.reply=IF deliver /\ e#3 THEN [@ EXCEPT ![e]=1] ELSE @]
\* The transaction is durable before the four deletion notifications.
Erase(v,e) == CASE e=9 -> [v EXCEPT ![2]=0] [] e=10 -> [v EXCEPT ![3]=0]
                [] e=11 -> [v EXCEPT ![1]=0] [] e=12 -> v
Delete == /\ s.n=2 /\ s.todo={} /\ s.phase \in {0,1} /\ s.deletion#12
          /\ LET e == IF s.deletion=0 THEN 9 ELSE s.deletion+1
             IN \E deliver \in BOOLEAN :
                /\ deliver => s.phase=0 /\ ~s.lost
                /\ s'=[s EXCEPT !.deletion=e, !.event=e, !.db=Empty,
                       !.b=Erase(@,e), !.a=IF deliver THEN Erase(@,e) ELSE @,
                       !.dispatched=Bit(deliver), !.lost=~deliver]
Complete == s.todo={} /\ s.deletion \in {0,12}
Close == /\ s.phase=0 /\ Complete
         /\ s'=[s EXCEPT !.phase=1, !.event=4,
                !.reply=[i \in 1..2 |-> IF s.reply[i]=0 THEN 2 ELSE s.reply[i]]]
\* Session initialization after ServerReady and recovery identity resolution.
Ready == /\ s.phase=1 /\ Complete
         /\ s'=[s EXCEPT !.phase=2, !.event=5, !.retry=@ \/ s.a[1]#0, !.a=Empty]
\* Comment list is unconditional. Only queued IDs participate in the child read.
Refresh == /\ s.phase=2
           /\ \E drop \in BOOLEAN :
              /\ drop => s.n=1
              /\ s'=[s EXCEPT !.event=IF drop THEN 6 ELSE 7, !.lost=drop,
                     !.interrupted=@ \/ drop, !.retry=drop /\ s.retry,
                     !.a=IF drop THEN @ ELSE <<IF s.retry THEN s.db[1] ELSE 0,s.db[2],s.db[3]>>,
                     !.phase=IF s.n=1 THEN 0 ELSE 3, !.n=2,
                     !.todo=IF s.n=1 THEN {1,2,3} ELSE {}, !.reply = <<0,0>>]
Action == Send \/ Close \/ Ready \/ Refresh \/ Delete
Next == Action \/ UNCHANGED s
Done == s.phase=3
Observation == CASE s.event \in {1,2,3,9,10,11,12} -> <<s.event,s.dispatched>> \o s.a \o s.b
                 [] s.event=4 -> <<4>> \o s.a \o s.reply
                 [] s.event=6 -> <<6,s.db[1]>> \o s.a
                 [] OTHER -> <<s.event>> \o s.a
Reading == CASE s.event \in {1,2} -> Observation \o <<s.reply[s.event]>>
             [] s.event \in {5,6,7} -> Observation \o <<Bit(s.retry)>>
             [] OTHER -> Observation
Final == s.a \o s.b \o s.db
Settled == s.phase=1 => 0 \notin {s.reply[1],s.reply[2]}
Recovered == s.event=7 => s.a=s.db
Peer == Complete => s.b=s.db
Unique == s.db[2]<=1 /\ s.db[3]<=1
Fresh == s.phase=2 => s.a=Empty
NoRetry == ~(Done /\ s.interrupted /\ s.db[1]#0)
NoPartial == ~(s.event=4 /\ s.deletion=12 /\ s.a[2]=0 /\ s.a[3]=1)
NoLostPair == ~(s.event=4 /\ s.n=2 /\ s.interrupted /\ s.reply = <<2,2>>)
====
