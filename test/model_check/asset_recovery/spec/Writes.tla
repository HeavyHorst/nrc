---- MODULE Writes ----
EXTENDS Naturals, Sequences
VARIABLE s
Ops == <<27,30,40,41,31,32,21,23,22>>
Init == s = [tasks |-> 0, assets |-> 0, edges |-> 0, history |-> 0,
             receipts |-> <<>>, op |-> 0, result |-> <<>>]
N == Len(s.receipts)
\* Each new operation commits before the process dies. The reply is lost.
Recover ==
    /\ N < Len(Ops)
    /\ LET op == Ops[N+1]
           ids == CASE op = 27 -> <<1,2,1,1>>
                    [] op = 30 -> <<s.assets+1>>
                    [] op = 40 -> <<s.edges+1>>
                    [] OTHER -> <<2>>
       IN s' = [s EXCEPT !.op = op, !.result = <<>>,
                 !.tasks = CASE op = 27 -> @+2 [] op = 22 -> @-1 [] OTHER -> @,
                 !.assets = CASE op \in {27,30} -> @+1 [] op = 32 -> @-1 [] OTHER -> @,
                 !.edges = CASE op \in {27,40} -> @+1 [] op = 41 -> @-1 [] OTHER -> @,
                 !.history = IF op = 27 THEN @+4 ELSE @+1,
                 !.receipts = Append(@,ids)]
Retry == \E i \in 1..N : s' = [s EXCEPT !.op = Ops[i], !.result = s.receipts[i]]
Next == Recover \/ Retry
Observation == <<s.op,s.tasks,s.assets,s.edges,s.history,N>> \o s.result
Balance == s.history = (IF N = 0 THEN 0 ELSE N+3) /\ s.tasks <= 2 /\ s.assets <= 2 /\ s.edges <= 2
Identity == s.result # <<>> => s.result = (IF s.op = 27 THEN <<1,2,1,1>> ELSE <<2>>)
NoLateComment == ~(N = 9 /\ s.assets = 1 /\ s.tasks = 1 /\ s.op = 30 /\ s.result # <<>>)
====
