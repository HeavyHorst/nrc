---- MODULE System ----
EXTENDS Naturals, Sequences
VARIABLE s
Shards == {40,21}
Lane == [pc |-> "route", rows |-> 0, ack |-> 0, sent |-> <<>>, pending |-> <<>>, received |-> <<>>,
         round |-> 0, key |-> 1, stale |-> FALSE, owner |-> 0, replacement |-> <<>>]
Init == s = [run |-> 0, workers |-> 2, lane |-> [i \in Shards |-> Lane], event |-> <<>>]
Cut(i) == IF s.run=2 \/ (s.run=3 /\ i=40) \/ (s.run=4 /\ i=21) THEN 1 ELSE 0
Choose == /\ s.run=0
          /\ \E n \in 1..4: s'=[s EXCEPT !.run=n, !.event= <<0,n>>]
Move(i,x,e) == s'=[s EXCEPT !.lane[i]=x, !.event=e]
\* A task, its history and receipt form a single durable prefix. The probe
\* checks their full identities before projecting the prefix to its length.
Step(i) ==
  LET x == s.lane[i]
      At(p) == [x EXCEPT !.pc=p]
      Go(p,e) == Move(i,At(p),e)
      k == x.key
      cid == 10*x.round+k
      hit == k<=x.rows
  IN /\ s.run>0
     /\ CASE x.pc="route" ->
              Move(i,[At(IF s.workers=2 THEN "send" ELSE "snapshot") EXCEPT !.owner=i % s.workers],
                   <<1,i,s.workers,i % s.workers>>)
        [] x.pc="send" -> /\ \A j \in Shards: s.lane[j].round>=x.round
                          /\ Go(IF cid=2 THEN "gate" ELSE "commit",<<2,i,cid>>)
        [] x.pc="gate" -> Move(i,[At("peer") EXCEPT !.rows=@+Cut(i)],<<8,i,Cut(i)>>)
        [] x.pc="peer" -> /\ \A j \in Shards: s.lane[j].pc \in {"peer","queued","quiet","held","disconnect","wait"}
                          /\ Go("queued",<<2,i,3>>)
        [] x.pc="queued" -> Go("quiet",<<9,i>>)
        [] x.pc="quiet" -> Go("held",<<5,i>>)
        [] x.pc="held" -> Go(IF s.run=2 THEN "disconnect" ELSE "wait",<<6,i,x.rows>>)
        [] x.pc="disconnect" -> Move(i,[At("wait") EXCEPT !.stale=TRUE],<<10,i>>)
        [] x.pc="commit" ->
             Move(i,[At("reply") EXCEPT !.rows=IF hit THEN @ ELSE @+1,
                       !.pending=IF hit /\ x.round>0 THEN @ ELSE Append(@,k)],<<>>)
        [] x.pc="reply" ->
             LET next == IF k=2 THEN (IF x.round=0 THEN "commit" ELSE "send") ELSE "observe"
             IN Move(i,[At(next) EXCEPT !.key=IF k=2 THEN 3 ELSE k, !.stale=FALSE,
                            !.replacement=IF s.run=2 /\ k=3 THEN x.pending ELSE <<>>,
                            !.ack=IF x.stale THEN @ ELSE k],IF x.stale THEN <<13,i>> ELSE <<3,i,cid,k>>)
        [] x.pc="observe" -> IF x.replacement# <<>> THEN
                 Move(i,[x EXCEPT !.replacement=Tail(@), !.received=Append(@,Head(x.replacement))],
                      <<14,i,0,Head(x.replacement)>>)
             ELSE IF x.pending= <<>> THEN Go("snapshot",<<5,i>>)
             ELSE Move(i,[x EXCEPT !.pending=Tail(@), !.sent=Append(@,Head(x.pending))],
                       <<4,i,0,Head(x.pending)>>)
        [] x.pc="snapshot" -> Go("list",<<6,i,x.rows>>)
        [] x.pc="list" ->
             Move(i,[At(IF x.round=2 THEN "done" ELSE "send") EXCEPT
                     !.round=IF k=1 THEN 0 ELSE @+1, !.key=2],<<7,i,x.rows>>)
        [] OTHER -> FALSE

Boundary == /\ \A i \in Shards: s.lane[i].pc="wait"
            /\ IF s.run>=3 THEN
                 s'=[s EXCEPT !.workers=3, !.event= <<11>>,
                     !.lane=[i \in Shards |-> [s.lane[i] EXCEPT !.pc="route", !.rows=s.lane[i].rows]]]
               ELSE s'=[s EXCEPT !.event= <<12>>, !.lane=[i \in Shards |-> [s.lane[i] EXCEPT !.pc="commit"]]]
Done == \A i \in Shards: s.lane[i].pc="done"
Action == Choose \/ Boundary \/ (\E i \in Shards: Step(i))
Next == Action \/ (Done /\ UNCHANGED s)
Durable == \A i \in Shards: s.lane[i].ack<=s.lane[i].rows /\ s.lane[i].rows<=3
Recovery == \A i \in Shards: LET x == s.lane[i] IN
    (s.workers=3 /\ x.round=0) => x.rows=1+Cut(i)
Routing == \A i \in Shards: s.lane[i].pc#"route" => s.lane[i].owner=i % s.workers
Replacement == \A i \in Shards: LET x == s.lane[i] IN
    x.round>0 => x.received=(IF s.run=2 THEN <<2,3>> ELSE <<>>)
Delivery == \A i \in Shards: LET x == s.lane[i]
                                 expected == IF s.workers=3 /\ Cut(i)=1 THEN <<1,3>> ELSE <<1,2,3>>
                             IN /\ Len(x.sent)<=Len(expected) /\ x.sent=SubSeq(expected,1,Len(x.sent))
                                /\ (x.pc="done" => (x.sent=expected /\ x.rows=3 /\ x.ack=3))
====
