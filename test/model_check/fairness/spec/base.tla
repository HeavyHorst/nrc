---- MODULE base ----
EXTENDS Naturals, Sequences
CONSTANT Mode
VARIABLE s
vars == <<s>>
Hot == 1 + (Mode % 2)
Stream == Mode \in {2,3}
Rolling == Mode >= 4
Port(j) == 1 + ((j-1) % 2)
Window(j) == IF Mode = 6 /\ Port(j) = 2 THEN 2 ELSE 3
Total(j) == IF Mode = 4 THEN 24 ELSE IF Mode = 6 /\ Port(j) = 1 THEN 15 ELSE 9
\* Queues 1,2 are writer ports; 3,4 are their independent readers.
Queues == 1..4
Lane(i) == IF i <= 2 THEN 1 ELSE 2
Peer(i) == IF i % 2 = 1 THEN i+1 ELSE i-1
Batch(i) == IF i = Hot THEN (IF Stream THEN 2 ELSE 33)
            ELSE IF i = Hot+2 THEN 4 ELSE IF i > 2 THEN 2 ELSE 3
Init == s = [q |-> [i \in Queues |-> IF Rolling THEN 0 ELSE Batch(i)], cursor |-> <<1,3>>,
             loaded |-> [i \in Queues |-> 0],
             released |-> [i \in Queues |-> 0], held |-> <<0,0>>, closed |-> {}, retry |-> {},
             spool |-> 0, started |-> FALSE, checked |-> FALSE,
             skipped |-> [i \in Queues |-> 0]]
StartWork == /\ ~s.started /\ s' = [s EXCEPT !.started = TRUE]
\* Cyclic exploration abstracts identities and permits any arrival within the window.
Refill(i) == /\ s.started /\ ~(Stream /\ i = Hot)
             /\ Port(i) \notin s.closed
             /\ IF Rolling THEN s.q[i] < Window(i) /\ s' = [s EXCEPT !.q[i] = @+1]
                ELSE s.q[i] = 0 /\ s' = [s EXCEPT !.q[i] = Batch(i)]
\* 1/3: worker owns first/final chunk. 2/4: return queued for the writer.
ReturnChunk == /\ s.spool \in {1,3} /\ s' = [s EXCEPT !.spool = @+1]
Blocked(i) == i = Hot /\ s.spool # 0
AfterPop(i) == IF i # Hot THEN s.spool ELSE CASE s.spool = 2 -> 3
                [] s.spool = 4 -> 0 [] OTHER -> s.spool
Width(i) == IF i = Hot /\ AfterPop(i) # 0 THEN 0
            ELSE IF i = Hot /\ ~Stream /\ ~Rolling /\ s.q[i] > 32 THEN 32
            ELSE IF i = Hot /\ ~Stream /\ ~Rolling THEN s.q[i]
            ELSE IF s.q[i] > 0 THEN 1 ELSE 0
Visit(i) ==
    /\ s.started /\ ~s.checked /\ s.cursor[Lane(i)] = i
    /\ LET n == Width(i) other == Peer(i) IN
       s' = [s EXCEPT !.cursor[Lane(i)] = other, !.q[i] = @-n,
         !.spool = IF Stream /\ i = Hot /\ s.q[i] = 2 /\ n > 0 THEN 1 ELSE AfterPop(i),
         !.skipped[i] = IF n > 0 THEN 0 ELSE @,
         !.skipped[other] = IF n > 0 /\ s.q[other] > 0 /\ ~Blocked(other) THEN @+1 ELSE @]
Drained == (\A i \in Queues : s.q[i] = 0) /\ s.spool = 0
Check == /\ Drained /\ ~s.checked /\ s' = [s EXCEPT !.checked = TRUE]
         /\ Rolling => (\A i \in Queues : s.released[i] = Total(i))
         /\ Mode = 8 => s.closed = {1,2}
         /\ s.retry = {}
Done == s.checked /\ Drained
Live(j) == s.loaded[j] - s.released[j]
Close(p) == /\ Mode = 8 /\ p \in {1,2} \ s.closed /\ s.started
            /\ s' = [s EXCEPT !.closed = @ \cup {p}]
Refuse(j) == IF Mode = 8 THEN j \in s.closed /\ UNCHANGED s
             ELSE /\ Mode = 7 /\ s.held[Port(j)] = j /\ j \notin s.retry
                  /\ Live(Port(j)) + Live(Port(j)+2) = 6
                  /\ s' = [s EXCEPT !.retry = @ \cup {j}]
Offer(j) == /\ j \in Queues /\ s.loaded[j] < Total(j) /\ Live(j) < Window(j)
            /\ Port(j) \notin s.closed
            /\ Mode = 7 /\ s.started => j \in s.retry
            /\ s.held[Port(j)] = 0
            /\ s' = [s EXCEPT !.loaded[j] = @+1, !.q[j] = @+1, !.retry = @ \ {j}]
Receive(j) == /\ Rolling /\ s.held[Port(j)] = 0 /\ Live(j) > s.q[j]
              /\ s' = [s EXCEPT !.held[Port(j)] = j]
Release(j) == /\ Rolling /\ s.held[Port(j)] = j
              /\ s' = [s EXCEPT !.held[Port(j)] = 0, !.released[j] = @+1]
Enqueue(j) == /\ ~s.started /\ j \in Queues /\ s.loaded[j] < Batch(j)
              /\ j > 2 => s.loaded[j-2] = Batch(j-2)
              /\ s' = [s EXCEPT !.loaded[j] = @+1]
Step(op,j) == CASE op = "start" -> StartWork [] op = "visit" -> Visit(j)
               [] op = "enqueue" -> IF Rolling THEN Offer(j) ELSE Enqueue(j)
               [] op = "receive" -> Receive(j)
               [] op = "release" -> Release(j)
               [] op = "refuse" -> Refuse(j)
               [] op = "close" -> Close(j)
               [] op = "refill" -> Refill(j)
               [] op = "return" -> ReturnChunk [] op = "check" -> Check
====
