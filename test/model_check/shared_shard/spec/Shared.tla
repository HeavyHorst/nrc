---- MODULE Shared ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
W == 1..3
Empty == <<0,0,0>>
Init == s=[pc |-> "start", run |-> 0, round |-> 1, queue |-> <<>>, pos |-> 1,
           db |-> Empty, staged |-> Empty, fresh |-> {}, sent |-> Empty,
           receipt |-> Empty, ack |-> <<<<>>,<<>>,<<>>>>, frame |-> 1, event |-> <<>>]
Move(p,e) == [s EXCEPT !.pc=p, !.event=e]
Choose == /\ s.pc="start" /\ \E n \in 1..5: s'=[Move("collect",<<0,n>>) EXCEPT !.run=n]
Reject(w) == s.round=1 /\ s.run \in {2,5} /\ w=2
Crash == s.round=1 /\ s.run>=3
After == s.round=1 /\ s.run>=4
Rank(rows) == Cardinality({i \in W: rows[i]#0})+1
Cid(w) == 100*s.round+w
Advance(p,e) == [Move(IF s.pos=3 THEN p ELSE s.pc,e) EXCEPT !.pos=IF @=3 THEN 1 ELSE @+1]

\* The worker admits all three requests before the executor takes followers.
Collect == /\ s.pc="collect"
           /\ \E w \in W:
                /\ (\A j \in DOMAIN s.queue: s.queue[j]#w)
                /\ s'=[Move(IF Len(s.queue)=2 THEN "stage" ELSE "collect",<<1,Cid(w)>>)
                        EXCEPT !.queue=Append(@,w)]
\* Each successful new savepoint stages two tasks, a note and an edge.
\* A rejected edge undoes all allocations. Replays only prepare a result.
Stage == /\ s.pc="stage"
         /\ LET w == s.queue[s.pos]
                write == ~Reject(w) /\ s.db[w]=0
            IN s'=[Advance("cut",<<2,w,IF write THEN 5 ELSE 1>>) EXCEPT
                   !.staged[w]=IF write THEN Rank(s.staged) ELSE @,
                   !.fresh=IF write THEN @ \cup {w} ELSE @]
Commit(x) == [x EXCEPT !.db=s.staged,
                       !.receipt=[w \in W |-> IF s.receipt[w]=0 THEN s.staged[w] ELSE s.receipt[w]]]
Cut == /\ s.pc="cut"
       /\ LET held == Move("held",<<3,IF After THEN 1 ELSE 0>>)
          IN s'=IF After THEN Commit(held) ELSE held
Snapshot == /\ s.pc \in {"held","reopen","visible"}
            /\ s'=Move(CASE s.pc="held" -> "quiet" [] s.pc="reopen" -> "list" [] OTHER -> "observe",
                       <<4>> \o s.db)
Quiet == /\ s.pc="quiet" /\ s'=Advance("boundary",<<9,s.pos>>)
Boundary == /\ s.pc="boundary"
            /\ IF Crash THEN s'=[Move("reopen",<<5>>) EXCEPT !.staged=s.db, !.fresh={}]
               ELSE s'=Commit(Move("reply",<<6>>))
Success(n) == <<0,65535,1,2*n-1,1,2*n,3,n,5,n>>
Reply == /\ s.pc="reply"
         /\ LET w == s.pos
                result == IF Reject(w) THEN <<1,3>> ELSE Success(s.db[w])
            IN s'=[Advance("visible",<<7,w,Cid(w)>> \o result) EXCEPT !.ack[w]=result]
Observe == /\ s.pc="observe"
           /\ LET w == s.pos
                  n == s.db[w]
              IN IF w \in s.fresh /\ s.frame<=4 THEN
                   s'=[Move("observe",<<8,w,<<1,1,2,3>>[s.frame],<<2*n-1,2*n,n,n>>[s.frame]>>)
                       EXCEPT !.frame=@+1, !.sent[w]=@+1]
                 ELSE s'=[Advance("list",<<9,w>>) EXCEPT !.frame=1]
Read == /\ s.pc="list"
        /\ LET e == <<10,s.pos,s.db[s.pos]>> IN
           IF s.pos=3 THEN s'=[Move(IF s.round=3 THEN "done" ELSE "collect",e)
                               EXCEPT !.round=@+1, !.queue= <<>>, !.pos=1, !.fresh={}]
           ELSE s'=Advance("list",e)
Done == s.pc="done"
Action == Choose \/ Collect \/ Stage \/ Cut \/ Snapshot \/ Quiet \/ Boundary \/ Reply \/ Observe \/ Read
Next == Action \/ (Done /\ UNCHANGED s)
Isolation == \A i,j \in W: (i#j /\ s.db[i]#0) => s.db[i]#s.db[j]
Rollback == (s.round=1 /\ s.run \in {2,5}) => s.staged[2]=0
Atomic == (s.pc="reopen" \/ (s.pc="list" /\ Crash)) =>
          (\A w \in W: (s.db[w]#0) = (After /\ ~Reject(w)))
Stable == \A w \in W: /\ s.db[w]=s.receipt[w]
                       /\ (s.ack[w] \in {<<>>,<<1,3>>} \/ s.ack[w]=Success(s.receipt[w]))
Once == \A w \in W: /\ s.sent[w]<=4
                     /\ (Done => (s.db[w]>0 /\ s.ack[w]=Success(s.db[w]) /\
                         s.sent[w]=(IF s.run=4 \/ (s.run=5 /\ w#2) THEN 0 ELSE 4)))
====
