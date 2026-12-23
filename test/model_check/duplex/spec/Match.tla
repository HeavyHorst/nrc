---- MODULE Match ----
EXTENDS Duplex
VARIABLE turn, recycled
vars == <<s,turn,recycled>>
Init == Boot /\ turn = 1 /\ recycled = 0
Step(op,j) ==
    /\ CASE op = "supply" -> turn <= 16 /\ Supply(j)
         [] op = "select" -> Select(j)
         [] op = "begin" -> j = turn /\ Begin(turn > 16)
         [] op = "rx" -> Receive(j)
         [] op = "returned" -> Returned(j)
         [] op = "recycle" -> Recycle(j)
         [] op = "tx" -> Send(j)
         [] op = "end" -> j = turn /\ End
    /\ turn' = IF op = "end" THEN turn+1 ELSE turn
    /\ recycled' = IF op = "recycle" THEN recycled+1 ELSE recycled
Matches(t,e,j) ==
    /\ t = CASE e.op = "select" -> 1 [] e.op = "supply" -> 2 [] OTHER -> 3
    /\ e.rx = Len(s'.rx) /\ e.tx = s'.tx /\ e.last_rx = s'.last
    /\ e.tail = recycled'+2 /\ e.produced = recycled'+2
    /\ e.consumed = recycled'+(IF s'.held = None THEN 0 ELSE 1)
    /\ e.kernel = (IF e.op \in {"supply","select"} THEN 2-e.rx ELSE 0)
    /\ e.credits = CASE e.op \in {"supply","select"} -> Depth+2
                     [] e.op \in {"rx","returned","recycle"} -> e.rx+e.tx+1
                     [] e.op = "tx" -> e.rx+e.tx+j
                     [] OTHER -> e.rx+e.tx
Done == turn > 16 /\ s.phase = "fill" /\ Pending = 0 /\ s.free = Buffers /\ s.held = None
====
