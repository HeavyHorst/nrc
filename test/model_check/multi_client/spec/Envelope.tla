---- MODULE Envelope ----
EXTENDS Naturals, FiniteSets, Sequences
VARIABLE s
Ops == {21,22,23,31,32}
Domain(o) == IF o<30 THEN 1 ELSE 2
Initial == [rev |-> <<2,2>>, files |-> {}, receipts |-> [o \in Ops |-> 0],
            history |-> 2, op |-> 0, attempt |-> 0, reply |-> 0]
Init == s=Initial
Saved(v) == {o \in Ops : v.receipts[o]#0}
\* One distinct operation ID per opcode. 100/101/102 try a future/stale/current base;
\* 103/104 change/remove the saved guard; 105 reuses the original base.
Attempt(o,a) ==
    LET d == Domain(o)
        r == s.rev[d]
        prior == s.receipts[o]
        guard == CASE a=100 -> r+1 [] a=101 -> r-1 [] a=102 -> r [] a=103 -> prior+1 [] a=104 -> 0 [] OTHER -> prior
        del == o \in {22,32}
        result == IF prior#0 THEN (IF prior=guard THEN 186 ELSE 104)
                  ELSE IF guard=r THEN o+110 ELSE IF d=1 THEN 134 ELSE 104
        v == [s EXCEPT !.op=o, !.attempt=a, !.reply=result]
    IN /\ IF prior=0 THEN r>0 /\ a<=102 ELSE a>=103
       /\ s'=IF result=o+110 THEN
                [v EXCEPT !.rev[d]=IF del THEN 0 ELSE r+1,
                          !.files=IF del THEN @ \ {d} ELSE IF o=23 THEN @ ELSE @ \cup {d},
                          !.receipts[o]=guard, !.history=@+1]
             ELSE v
Action == \E o \in Ops, a \in 100..105 : Attempt(o,a)
Next == Action \/ UNCHANGED s
Live(d) == IF s.rev[d]=0 THEN 0 ELSE 1
Obs == <<s.op,s.attempt,s.reply,Live(1),Live(2),Cardinality(s.files),s.history,Cardinality(Saved(s))>>
Stale == s.attempt \in {100,101} => s.op \notin Saved(s)
Identity == s.attempt \in {103,104} => s.reply=104
Replay == s.attempt=105 => s.reply=186
Atomic == s.history=2+Cardinality(Saved(s)) /\
          s.files={d \in 1..2 : Live(d)=1 /\ (IF d=1 THEN 21 ELSE 31) \in Saved(s)}
NoLateReplay == ~(s.attempt=105 /\ s.op=21 /\ s.rev = <<0,0>> /\ Saved(s)=Ops)
====
