---- MODULE MC ----
EXTENDS base
\* Vary the callback that submits each replacement while keeping the load
\* continuous. The last outstanding callback must refill if work remains.
Next == Fill \/ (s.pc = "initial" /\ (Publish(1+s.q[1]) \/ Publish(49+s.q[2])))
        \/ (s.pc = "publishing" /\ Publish(s.issued))
        \/ Take(s.released+1) \/ Refill(s.issued+1) \/ Release(s.released+1)
        \/ Wave(s.wave+1) \/ Check \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)
Held == IF s.pc \in {"callback","publishing","replaced"} THEN 1 ELSE 0
InTransit == IF s.pc = "initial" THEN 63-Ready ELSE IF s.pc = "publishing" THEN 1 ELSE 0
Accounting == /\ s.credits = s.issued-s.released /\ s.credits \in 0..63
              /\ s.credits = Ready + Held + InTransit
Budget == /\ s.used <= 64
          /\ s.pc \in {"run","callback","publishing","replaced"} => s.released = 64*s.wave+s.used
Boundary == /\ s.pc = "run" /\ s.used = 0 => s.awake /\ s.credits > 0
            /\ s.pc \in {"quiet","done"} =>
                /\ ~s.awake /\ s.credits = 0 /\ s.released = Target
                /\ s.wave = (Target+63) \div 64
Progress == <>Done
====
