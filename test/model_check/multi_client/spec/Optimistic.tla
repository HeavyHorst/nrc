---- MODULE Optimistic ----
EXTENDS Naturals, Sequences
VARIABLE s
\* A transaction's guard is the rank of its captured updated_at, not wall time.
Initial == [phase |-> 0, mode |-> 0, winner |-> 0, rev |-> 1, receipts |-> {},
            body |-> 0, html |-> 0, sent |-> 0, ok |-> 0, dirty |-> 1, event |-> 0]
Init == s=Initial
Bit(p) == IF p THEN 1 ELSE 0
\* Receipt lookup precedes guard checking. Only successful new writes get a receipt.
Patch(v,key,guard,body,html) ==
    IF key \in v.receipts THEN [v EXCEPT !.ok=1]
    ELSE IF guard=v.rev THEN [v EXCEPT !.ok=1, !.body=body, !.html=html,
                                      !.rev=@+1, !.receipts=@ \cup {key}]
    ELSE [v EXCEPT !.ok=0]
\* Peer changes body (1), format (2), title only (3), or body after preflight (4).
Peer == /\ s.phase=0
        /\ \E m \in 1..4 :
           LET v == Patch(s,2,1,Bit(m \in {1,4}),Bit(m=2)) IN
           s'=[v EXCEPT !.phase=1, !.mode=m, !.event=1]
Save == /\ s.phase=1
        /\ LET late == s.mode=4
               safe == late \/ (s.body=0 /\ s.html=0)
               guard == IF late THEN 1 ELSE s.rev
               v == IF safe THEN Patch(s,1,guard,2,Bit(s.mode=3)) ELSE [s EXCEPT !.ok=0] IN
           s'=[v EXCEPT !.phase=5, !.sent=IF safe THEN guard ELSE 0, !.dirty=1-v.ok, !.event=2]
\* Two clients already hold revision 1. Choose either order at the writer.
First == /\ s.phase=0
         /\ \E w \in 1..2 :
            LET v == Patch(s,w,1,w,0) IN
            s'=[v EXCEPT !.winner=w, !.phase=2, !.event=3]
Second == /\ s.phase=2
          /\ s'=[Patch(s,3-s.winner,1,3-s.winner,0) EXCEPT !.phase=3, !.event=4]
Retry == /\ s.phase=3
         /\ s'=[Patch(s,3-s.winner,1,3-s.winner,0) EXCEPT !.phase=4, !.event=5]
Merge == /\ s.phase=4
         /\ s'=[Patch(s,3,s.rev,s.body+2,0) EXCEPT !.phase=6, !.event=6]
Replay == /\ s.phase=6
          /\ s'=[Patch(s,s.winner,1,s.winner,0) EXCEPT !.phase=5, !.event=7]
Action == Peer \/ Save \/ First \/ Second \/ Retry \/ Merge \/ Replay
Next == Action \/ UNCHANGED s
Done == s.phase=5
Observation == CASE s.event=1 -> <<1,s.mode,s.body,s.html>>
                 [] s.event=2 -> <<2,s.sent,s.ok,s.dirty>>
                 [] s.event=3 -> <<3,s.winner,s.ok>>
                 [] OTHER -> <<s.event,s.ok,s.rev,s.body>>
Final == <<s.rev,s.body,s.html,Bit(1 \in s.receipts),Bit(2 \in s.receipts),Bit(3 \in s.receipts)>>
Draft == Done /\ s.mode \in {1,2,4} => s.dirty=1 /\ s.ok=0 /\ s.rev=2
Metadata == Done /\ s.mode=3 => s.ok=1 /\ s.body=2 /\ s.html=1
Single == s.phase \in {3,4} => s.rev=2 /\ s.body=s.winner /\ s.ok=0 /\ s.receipts={s.winner}
Idempotent == Done /\ s.winner#0 => s.ok=1 /\ s.rev=3 /\ s.body=s.winner+2 /\ s.receipts={s.winner,3}
NoLate == ~(Done /\ s.mode=4 /\ s.sent=1)
NoMerge == ~(Done /\ s.mode=3 /\ s.sent=2)
NoReplay == ~(Done /\ s.winner=2)
====
