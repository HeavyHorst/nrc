---- MODULE Streams ----
EXTENDS Integers
CONSTANT Fault
VARIABLES last, a, b, stopped, joined, obs
vars == <<last, a, b, stopped, joined, obs>>
Observed == obs
Init == /\ last = "Init" /\ a = 0 /\ b = 0 /\ stopped = FALSE /\ joined = FALSE
        /\ obs = [pending |-> 2, credits |-> 2, frames |-> 0, reads |-> 0,
                  consumed |-> 0, charged |-> TRUE]

\* The 4096-byte spool fixture returns six 32-frame chunks and an 8-frame tail.
Size(offset) == IF offset = 192 THEN 8 ELSE 32
Output(n, visible, delta, read) ==
    obs' = [pending |-> obs.pending + delta, credits |-> obs.credits + delta,
            charged |-> obs.credits + delta > 0, frames |-> visible,
            reads |-> obs.reads + read, consumed |-> n]

ChunkA == /\ a < 200 /\ (a < 64 \/ joined)
          /\ last' \in IF stopped THEN {"ChunkA"} ELSE {"ChunkA", "CancelA"}
          /\ stopped' = (stopped \/ last' = "CancelA")
          /\ a' = a + Size(a)
          /\ Output(Size(a), IF last' = "CancelA" \/ (stopped /\ Fault # "suffix")
                             THEN 0 ELSE Size(a), IF a' = 200 THEN -1 ELSE 0, 0)
          /\ UNCHANGED <<b, joined>>
Join == /\ a = 64 /\ ~joined /\ joined' = TRUE /\ last' = "SubmitB"
        /\ Output(0, 0, 1, 0) /\ UNCHANGED <<a, b, stopped>>
ChunkB == /\ joined /\ b < 200 /\ last' = "ChunkB" /\ b' = b + Size(b)
          /\ Output(Size(b), Size(b), IF b' = 200 THEN -1 ELSE 0, 0)
          /\ UNCHANGED <<a, stopped, joined>>
Read == /\ a = 200 /\ obs.reads = 0 /\ last' = "Read"
        /\ Output(0, 0, -1, 1) /\ UNCHANGED <<a, b, stopped, joined>>
Step == ChunkA \/ Join \/ ChunkB \/ Read
Done == a = 200 /\ b = 200 /\ obs.reads = 1
Next == Step \/ (Done /\ UNCHANGED vars)

NoSuffix == (stopped /\ last \in {"CancelA", "ChunkA"}) => obs.frames = 0
IndependentStream == last = "ChunkB" => obs.frames = obs.consumed
OrderedRead == obs.reads > 0 => a = 200
CreditBalance == /\ obs.credits = (IF a < 200 THEN 1 ELSE 0) + (1 - obs.reads)
                                  + (IF joined /\ b < 200 THEN 1 ELSE 0)
                 /\ obs.pending = obs.credits /\ obs.charged = (obs.credits > 0)

DiscardedTail == stopped /\ last = "ChunkA" /\ a = 200
TailReleasesOnlyA == DiscardedTail =>
    /\ obs.consumed = 8 /\ obs.frames = 0 /\ obs.reads = 0
    /\ obs.pending = (IF b < 200 THEN 2 ELSE 1)
    /\ obs.credits = obs.pending /\ obs.charged
Unreached == ~DiscardedTail
====
