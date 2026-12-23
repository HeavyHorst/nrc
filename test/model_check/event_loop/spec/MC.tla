---- MODULE MC ----
EXTENDS Match
Next == Database("fill",0)
        \/ (d.pc = "initial" /\ (Database("publish",1+d.q[1]) \/ Database("publish",49+d.q[2])))
        \/ (d.pc = "publishing" /\ Database("publish",d.issued))
        \/ Database("take",d.released+1) \/ Database("refill",d.issued+1)
        \/ Database("release",d.released+1) \/ Database("check",0)
        \/ Boundary("pre",l.turn) \/ Poll(l.turn) \/ Tick(l.turn) \/ Boundary("post",l.turn)
        \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Limits == /\ l.batch <= 1024 /\ d.used <= 64 /\ d.credits = d.issued-d.released
          /\ l.phase = "polled" => ~l.pending
          /\ l.phase = "tick" /\ d.pc = "run" => l.fd
\* A later publisher may set the fd again before tick returns.
Drained == [][l.phase = "tick" /\ l'.phase = "polled" =>
              /\ ~l'.fd /\ ~l'.pending /\ d'.credits = d.credits]_vars
CompleteTurn == /\ l.phase = "end" =>
                      /\ d.released = B!Target /\ d.credits = 0 /\ ~l.fd /\ ~l.pending
                      /\ l.sent = Sends /\ l.received = Receive
                /\ l.turn = 2 /\ Mode = 4 /\ l.phase = "pre" => d.released >= 64 /\ l.received = 1 /\ l.sent = 1023
Progress == <>Done
====
