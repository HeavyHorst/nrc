---- MODULE Guarded ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
\* Both clients captured revision 1. A delete removes the guard target.
Initial == [phase |-> 0, kind |-> 0, pair |-> 0, winner |-> 0, rev |-> 1,
            value |-> 1, receipts |-> {}, history |-> 1, ok |-> 0, extra |-> 0]
Init == s=Initial
Delete(pair,i) == pair=3 \/ (pair=2 /\ i=2)
Apply(v,i,del,guard) ==
    IF i \in v.receipts THEN [v EXCEPT !.ok=1]
    ELSE IF v.rev#0 /\ v.rev=guard THEN
        [v EXCEPT !.ok=1, !.rev=IF del THEN 0 ELSE @+1,
                  !.value=IF del THEN 0 ELSE i+1, !.history=@+1, !.receipts=@ \cup {i}]
    ELSE [v EXCEPT !.ok=0]
First == /\ s.phase=0
         /\ \E k \in 1..2, p \in 1..3, w \in 1..2 :
              s'=[Apply(s,w,Delete(p,w),1) EXCEPT !.kind=k, !.pair=p, !.winner=w, !.phase=1]
\* The second attempt, repeat and two-operation batch use the original guard.
Contend == /\ s.phase \in 1..3
           /\ LET i == 3-s.winner
                  v == Apply(s,i,Delete(s.pair,i),1)
              IN s'=[v EXCEPT !.phase=@+1, !.extra=IF s.phase=3 THEN v.ok ELSE 0]
Fresh == /\ s.phase=4 /\ s.rev#0
         /\ s'=[Apply(s,3,TRUE,s.rev) EXCEPT !.phase=5]
Replay == /\ s.phase \in {4,5} /\ s.rev=0
          /\ s'=[Apply(s,s.winner,Delete(s.pair,s.winner),1) EXCEPT !.phase=6]
Action == First \/ Contend \/ Fresh \/ Replay
Next == Action \/ UNCHANGED s
Bit(b) == IF b THEN 1 ELSE 0
Obs == <<s.kind,s.pair,s.winner,s.phase,s.ok,s.value,s.history,
         Bit(1 \in s.receipts),Bit(2 \in s.receipts),Bit(3 \in s.receipts),s.extra,s.rev>>
Single == s.phase \in 2..4 => s.ok=0 /\ s.history=2 /\ s.receipts={s.winner}
Unchanged == s.phase \in 1..4 => IF Delete(s.pair,s.winner)
             THEN s.rev=0 /\ s.value=0 ELSE s.rev=2 /\ s.value=s.winner+1
Atomic == s.extra=0
Stable == s.phase=6 => s.ok=1 /\ s.rev=0 /\ s.value=0 /\
          s.history=Cardinality(s.receipts)+1 /\ s.receipts=(IF Delete(s.pair,s.winner) THEN {s.winner} ELSE {s.winner,3})
NoStaleDelete == ~(s.phase=4 /\ s.pair=2 /\ s.winner=1 /\ s.kind=1)
NoMissing == ~(s.phase=4 /\ s.pair=2 /\ s.winner=2 /\ s.kind=2)
NoFreshReplay == ~(s.phase=6 /\ 3 \in s.receipts)
====
