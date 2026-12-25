---- MODULE MonitorLease ----
EXTENDS Naturals, Sequences
VARIABLE s
Init == s = [step |-> 0, head |-> 1, owner |-> 0, gen |-> 0, until |-> 0,
             receipt |-> <<>>, pending |-> {1,2}, event |-> <<>>]
\* Compress the idle interval, keeping the ticks immediately around expiry.
Expiry == 10
Requests == << <<1,1,0>>, <<2,1,0>>, <<1,1,0>>, <<1,2,1>>, <<2,1,0>>,
               <<1,2,1>>, <<1,2,2>>, <<2,2,1>>, <<2,2,2>>, <<2,2,2>>, <<1,1,0>> >>
Done == s.step=Len(Requests)
Action == /\ ~Done
          /\ LET i == s.step+1
                 race == i \in {4,5}
                 at == IF i=1 THEN 0 ELSE IF i<4 THEN Expiry-1 ELSE IF race THEN Expiry ELSE Expiry+i-5
             IN \E k \in (IF race THEN s.pending ELSE {1}):
                LET req == Requests[IF race THEN 3+k ELSE i]
                    claim == req[2]=1
                    live == at<s.until
                    mine == s.owner=req[1]
                    grant == claim /\ ~live
                    accept == ~claim /\ s.head=1 /\ live /\ mine /\ req[3]=s.gen
                    state == IF claim THEN (IF grant \/ mine THEN 2 ELSE 1)
                             ELSE IF accept \/ s.receipt=req THEN 4 ELSE 9
                    head == IF accept THEN 2 ELSE s.head
                    gen == IF grant THEN s.gen+1 ELSE IF accept THEN 0 ELSE s.gen
                    owner == IF grant THEN req[1] ELSE IF accept THEN 0 ELSE s.owner
                IN s'=[s EXCEPT !.step=i, !.head=head, !.gen=gen, !.owner=owner,
                        !.until=IF grant THEN at+Expiry ELSE IF accept THEN 0 ELSE @,
                        !.receipt=IF accept THEN req ELSE @,
                        !.pending=IF race THEN @ \ {k} ELSE @,
                        !.event=req \o <<state,head,gen,owner>>]
Next == Action \/ (Done /\ UNCHANGED s)
Safety == /\ (s.step<9 => s.head=1)
          /\ (s.step \in 5..8 => s.gen=2 /\ s.owner=2 /\ s.until=2*Expiry)
          /\ (s.step>=9 => s.head=2 /\ s.receipt = <<2,2,2>>)
          /\ (Done => s.gen=1 /\ s.owner=1)
Hunt == ~(s.step=4 /\ s.owner=2 /\ s.pending={1})
====
