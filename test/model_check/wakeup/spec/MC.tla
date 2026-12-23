---- MODULE MC ----
EXTENDS base
\* Modes 0 and 5 leave both sides free. Other cuts isolate the fixture races.
CanStart(j) == CASE Mode = 1 -> Waiting \/ s.awake
                [] Mode = 2 -> Waiting /\ (j = 1 \/ s.p[1] = "write")
                [] Mode = 4 -> j = 1 \/ s.sample
                [] Mode = 6 -> s.pc = "poll" \/ s.awake
                [] Mode = 7 -> s.pc \in {"decision","poll","ready"}
                [] OTHER -> TRUE
Producer(j) == (CanStart(j) /\ Publish(j)) \/ Claim(j) \/
               (Write(j) /\ (Mode # 2 \/ j # 1 \/ s.sample))
Consumer == Partial \/ Drain \/ Clear \/ Closed \/ Decision \/
            (\E j \in 0..2 : Scan(j)) \/ Claim(3) \/ Write(3) \/
            (Sample /\ (Mode # 2 \/ s.p[2] = "done")) \/
            (Poll /\ (Mode \notin {2,4} \/ s.sample)) \/ Take \/ Exit(1)
Next == Producer(1) \/ Producer(2) \/ Consumer \/ Exit(2) \/ Finish \/ (Done /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars /\ WF_vars(Producer(1)) /\ WF_vars(Producer(2))
        /\ WF_vars(Consumer) /\ WF_vars(Exit(2)) /\ WF_vars(Finish)

\* A future publication must not be needed to rescue work already signalled.
Outstanding == \E j \in 1..2 : s.p[j] \in {"claim","write"}
NoLostWake == Waiting /\ (s.q # {} \/ 2 \in s.list) => s.fd > 0 \/ Outstanding
QuietBlocked == Mode = 4 /\ Waiting /\ s.q = {} => s.fd = 0 /\ ~s.pending
Shutdown == /\ 1 \in s.exits => s.taken
            /\ s.pc = "exit" => 1 \notin s.q
            /\ s.taken => s.awake \/ s.rescan
Progress == <>Done
====
