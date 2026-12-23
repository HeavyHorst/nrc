---- MODULE Duplex ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
VARIABLE s
Limit == <<1,3,1024>>[Mode+1]
Depth == IF Limit = 1 THEN 2 ELSE Limit
Buffers == {0,1}
None == 2
Boot == s = [phase |-> "fill", free |-> Buffers, rx |-> <<>>, held |-> None,
             tx |-> 0, last |-> FALSE, left |-> 0, event |-> "idle"]
Supply(n) == /\ s.phase = "fill" /\ n = Depth-s.tx
             /\ s' = [s EXCEPT !.tx = @+n, !.phase = "select", !.event = "supply"]
Select(b) == /\ s.phase = "select" /\ b \in s.free
             /\ s' = [s EXCEPT !.free = @ \ {b}, !.rx = Append(@,b), !.event = "select"]
Pending == Len(s.rx)+s.tx
Begin(cleanup) ==
    /\ IF cleanup THEN s.phase = "fill" ELSE s.phase = "select" /\ s.free = {}
    /\ Pending > 0
    /\ s' = [s EXCEPT !.phase = "run", !.left = IF Pending < Limit THEN Pending ELSE Limit,
             !.event = "begin"]
PreferRx == Len(s.rx) > 0 /\ (~s.last \/ s.tx = 0)
Receive(b) == /\ s.phase = "run" /\ s.left > 0 /\ PreferRx /\ b = Head(s.rx)
              /\ s' = [s EXCEPT !.rx = Tail(@), !.held = b, !.phase = "inside",
                       !.last = TRUE, !.left = @-1, !.event = "rx"]
Returned(b) == /\ s.phase = "inside" /\ b = s.held
               /\ s' = [s EXCEPT !.phase = "returned", !.event = "returned"]
Recycle(b) == /\ s.phase = "returned" /\ b = s.held
              /\ s' = [s EXCEPT !.free = @ \cup {b}, !.held = None, !.phase = "run", !.event = "recycle"]
\* Only collapse consecutive sends after the receive queue empties.
RunLength == IF Len(s.rx) > 0 THEN 1 ELSE IF s.tx < s.left THEN s.tx ELSE s.left
Send(n) == /\ s.phase = "run" /\ s.left > 0 /\ ~PreferRx /\ s.tx > 0 /\ n = RunLength
           /\ s' = [s EXCEPT !.tx = @-n, !.left = @-n, !.last = FALSE, !.event = "tx"]
End == /\ s.phase = "run" /\ s.left = 0
       /\ s' = [s EXCEPT !.phase = "fill", !.event = "end"]
====
