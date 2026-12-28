---- MODULE Match ----
EXTENDS Recovery
Step(op,j) ==
    /\ (s.invoking # 0) = (op \in {"success","error"})
    /\ CASE op = "submit" -> Submit(j)
                [] op = "callback" -> Callback(j)
                [] op = "resubmit" -> j = 3 /\ Resubmit
                [] op = "cancel" -> j = 3 /\ Cancel
                [] op = "first" -> Data(j,0)
                [] op = "second" -> Data(j,1)
                [] op = "retry" -> j = 3 /\ Retry
                [] op = "error" -> j = 3 /\ Error
                [] op = "success" -> Success(j)
                [] op = "retire" -> j = 6 /\ Retire
                [] OTHER -> Ordinary(op,j)
Matches(t,e,j) ==
    /\ t = CASE e.op \in {"first","second","empty","aborted","ack","late"} -> 1
             [] e.op \in {"submit","resubmit","cancel"} -> 2
             [] OTHER -> 3
    /\ e.credits = Cardinality(s'.live) /\ e.kernel = Cardinality(s'.kernel)
    /\ e.op = "cancel" => e.cancelled = s'.cancel
    /\ e.op = "retire" => e.pending = (6 \in s'.live)
    /\ e.op = "retry" => e.sqe = j
    /\ IF e.op = "callback"
       THEN /\ e.picked = s'.invoking
            /\ e.last_rx = PreferRx
            /\ e.rx = Len(s.rx)-(IF PreferRx THEN 1 ELSE 0)
            /\ e.tx = Len(s.ordinary)-(IF PreferRx THEN 0 ELSE 1)
       ELSE e.rx = Len(s'.rx) /\ e.tx = Len(s'.ordinary) /\ e.last_rx = s'.last
    /\ e.retries = s'.retries /\ e.queued = (IF s'.queued THEN 1 ELSE 0)
    /\ e.consumed = s'.returned+(IF e.op = "callback" /\ PreferRx THEN 1 ELSE 0)
    /\ e.produced = 2+s'.returned /\ e.tail = e.produced
====
