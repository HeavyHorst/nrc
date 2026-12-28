---- MODULE Match ----
EXTENDS base
\* Each queue contains a prefix: disconnected handles never return, and
\* stopping suppresses all remaining requester replies. Pack one byte per chunk.
Markers(j,n) == LET m == 16*j IN
    CASE n = 0 -> 0 [] n = 1 -> m+1 [] n = 2 -> (m+1)*256 + (m+2)
      [] n = 3 -> ((m+1)*256 + (m+2))*256 + (m+3)
Matches(t,e,j) ==
    /\ t = (IF e.op = "exit" THEN j ELSE IF e.op \in {"take","publish","consume","dispose"} THEN 1 ELSE 3)
    /\ t = 3 => e.credits = s'.credits
    /\ e.op = "submit" => (e.found = (j \in s'.pending) /\ e.own_slots = j)
    /\ e.op = "take" => e.own_slots = j
    /\ e.op = "publish" => e.own_slots = 1
    /\ e.op = "receive" => (e.found = (j \in s'.pending) /\ e.own_slots = (IF j = 1 THEN s.chunk % 3 ELSE 1))
    /\ e.op = "consume" => (e.found /\ e.own_slots = s'.pops % 3)
    /\ e.op = "stop" => (e.found = s'.stopping /\ e.accepted = s'.stopping)
    /\ e.op = "detach" => (e.found = ~s'.detached /\ e.counter = Cardinality(s'.pending))
    /\ e.op \in {"publish","receive","callback","release","consume"} =>
        /\ e.status = 0 /\ ~e.failed /\ e.more = More(j) /\ e.frames = (IF j = 1 THEN 2 ELSE 0)
    /\ e.op = "callback" =>
        /\ e.accepted = (j \in s'.pending) /\ e.write = s'.stopping
        /\ e.found = Recipient(j) /\ e.counter = (IF j = 1 THEN 32+s.chunk ELSE 0)
        /\ e.own_slots = s'.replies-s.replies /\ e.writers = s'.events-s.events
    /\ e.op = "release" =>
        /\ e.counter = Cardinality(s'.pending) /\ e.accepted = (j \in s'.pending)
        /\ e.own_slots = s'.releases % 3
    /\ e.op = "disconnect" =>
        /\ e.found = (j \in s'.live)
        /\ e.counter = (IF j = 1 THEN s.replies ELSE s.events)
        /\ ~e.failed /\ e.sequence = Markers(j,e.counter)
        /\ e.bytes = e.counter * (IF j = 1 THEN 18 ELSE 2504)
    /\ e.op \in {"consume","dispose"} => j = 1
    /\ (Mode = 5 /\ e.op = "consume" /\ ~e.more) => s.detached
    /\ e.op = "dispose" => (e.credits = 0 /\ ~e.more /\ ~e.found)
    /\ e.op = "join" =>
        /\ e.counter = (IF Mode = 5 THEN 1 ELSE 3)
        /\ e.own_slots = 0 /\ e.bytes = 0 /\ e.found = ~s'.detached
====
