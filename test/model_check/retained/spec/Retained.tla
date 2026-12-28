---- MODULE Retained ----
EXTENDS Naturals, Sequences
VARIABLE s
Init == s = [pc |-> "start", run |-> 0, pending |-> <<>>, rows |-> <<>>,
             synced |-> 0, acked |-> {}, sealed |-> 0, reading |-> FALSE, broadcasts |-> 0,
             alice |-> 0, bob |-> 0, left |-> FALSE, floor |-> 0, event |-> <<>>]
Move(pc, e) == [s EXCEPT !.pc=pc, !.event=e]
FirstId == IF s.run>=6 THEN 1 ELSE 41
RECURSIVE Page(_)
Page(n) == IF n<=s.floor THEN <<>> ELSE <<n,s.rows[n]>> \o Page(n-1)
History == <<2,0,s.synced>> \o Page(Len(s.rows))
Choose == /\ s.pc="start" /\ \E r \in 1..8:
             s'=[Move(IF r>=6 THEN "pair" ELSE "stage", <<0,r>>) EXCEPT !.run=r]
Pair == /\ s.pc \in {"pair","rejoin"}
        /\ s'=[Move(IF s.left THEN "dmPage" ELSE "stage", <<6>>) EXCEPT !.alice=1, !.bob=1]
Stage == /\ s.pc="stage"
         /\ s'=[Move(CASE s.run=1 -> "exit" [] s.run=4 -> "follow" [] OTHER -> "write", <<>>)
                  EXCEPT !.pending= <<FirstId>>]
Follow == /\ s.pc="follow" /\ s.pending= <<41>>
          /\ s'=[Move("write", <<17>>) EXCEPT !.pending=s.pending]
Write == /\ s.pc="write"
         /\ s'=[Move("sync", IF s.run=3 THEN <<16>> ELSE <<>>) EXCEPT !.rows=s.pending, !.pending= <<>>]
Sync == /\ s.pc="sync"
        /\ s'=[Move(CASE s.run=2 -> "exit" [] s.run=4 -> "follower" [] OTHER -> "ack", <<>>)
                  EXCEPT !.synced=Len(s.rows)]
Exit == /\ s.pc="exit" /\ s'=Move("restart", <<4,80+s.run>>)
Ack(pc,cid,n) == [Move(pc, <<1,cid,n>>) EXCEPT !.acked=@ \cup {n}]
Primary == /\ s.pc="ack"
           /\ s'=Ack(CASE s.run=4 -> "followerPage" [] s.run=5 -> "append" [] s.run \in {6,8} -> "hold"
                       [] s.run=7 -> "peer" [] OTHER -> "restart",11,1)
Follower == /\ s.pc="follower" /\ s'=Ack("ack",15,1)
\* Later appends collapse write and sync; only the first has an internal crash cut.
\* The probe waits for both the preceding ACK and the sealed prefix before posting again.
AppendRoom == /\ s.pc \in {"append","fourth","fresh"}
              /\ s.sealed=Len(s.rows)-1
              /\ LET n == Len(s.rows)+1 IN
                 s'=[Ack(CASE n=3 -> "read" [] n=4 -> "index" [] n=5 -> "shrink" [] OTHER -> "append",
                         IF n=5 THEN 19 ELSE 10+n,n)
                     EXCEPT !.rows=Append(@,IF n=5 THEN 55 ELSE n), !.synced=n]
Seal == /\ s.run=5 /\ ~s.reading /\ s.sealed<4 /\ s.sealed<Len(s.rows)-1
        /\ s'=[s EXCEPT !.sealed=@+1, !.event= <<>>]
Pin == /\ s.pc="read" /\ (s.run#5 \/ s.sealed=2)
       /\ s'=[Move(IF s.run=5 THEN "blocked" ELSE "leave", <<13>>) EXCEPT !.reading=TRUE]
Block == /\ s.pc="blocked" /\ s.reading /\ s'=Move("release", <<18>>)
Release == /\ s.pc="release" /\ s'=[Move("fourth", <<2,3,s.synced>> \o Page(2)) EXCEPT !.reading=FALSE]
Index == /\ s.pc="index" /\ s.sealed=3 /\ s'=Move("restart", <<5>>)
Hold == /\ s.pc="hold" /\ (IF s.run=8 THEN s.alice=1 ELSE s.bob=1)
        /\ s'=[Move("read", <<12>>) EXCEPT !.pending= <<2>>]
Peer == /\ s.pc="peer" /\ ~s.reading /\ (IF s.left THEN s.pending= <<2>> ELSE s.bob=1)
        /\ s'=[Ack(IF s.left THEN "deny" ELSE "read",12,2) EXCEPT !.rows=Append(@,2), !.synced=2, !.pending= <<>>]
\* Membership publication finishes the held reader before queueing the held writer.
Leave == /\ s.pc="leave" /\ s.reading
         /\ s'=[Move(IF s.run=7 THEN "deny" ELSE "peer", <<7>>) EXCEPT !.alice=0, !.left=TRUE, !.reading=FALSE]
Deny == /\ s.pc="deny" /\ s.alice=0 /\ ~s.reading /\ s'=Move("restart", <<14>>)
Restart == /\ s.pc="restart"
           /\ s'=[Move(IF s.left THEN "list" ELSE "page", <<3>>) EXCEPT
                   !.rows=SubSeq(s.rows,1,s.synced), !.pending= <<>>]
List == /\ s.pc="list" /\ s'=Move("partner", <<8,s.alice>>)
Partner == /\ s.pc="partner" /\ s'=Move("offline", <<15,s.bob>>)
Offline == /\ s.pc="offline" /\ s'=Move("rejoin", <<3>>)
ReadBack == /\ s.pc \in {"followerPage","otherPage","before","page","dmPage","verify","observer","short","long"}
            /\ s'=Move(CASE s.pc="before" -> "restart"
                       [] s.pc="followerPage" -> "before" [] s.pc="otherPage" -> "retry"
                       [] s.pc="page" -> IF s.run=4 THEN "other" ELSE "retry"
                       [] s.pc="verify" -> "observer" [] s.pc="observer" -> "broadcasts"
                       [] s.pc="short" -> "expand" [] OTHER -> "done", History)
Observe == /\ s.pc="broadcasts" /\ s'=Move(IF s.run=5 THEN "fresh" ELSE "done", <<19,s.broadcasts>>)
Hit == 41 \in {s.rows[i]: i \in DOMAIN s.rows}
Retry == /\ s.pc \in {"other","retry"}
         /\ LET seq == IF Hit THEN 1 ELSE Len(s.rows)+1 IN
            s'=[Ack(IF s.pc="other" THEN "otherPage" ELSE "conflict", IF s.pc="other" THEN 22 ELSE 21, seq)
                EXCEPT !.rows=IF Hit THEN @ ELSE Append(@,41), !.synced=IF Hit THEN @ ELSE seq,
                       !.broadcasts=IF Hit THEN @ ELSE @+1]
Conflict == /\ s.pc="conflict" /\ Hit /\ s'=Move("verify", <<9>>)
Shrink == /\ s.pc="shrink" /\ s.sealed=4 /\ s'=[Move("snapshot", <<20>>) EXCEPT !.reading=TRUE]
Snapshot == /\ s.pc="snapshot" /\ s'=[Move("expire", History) EXCEPT !.reading=FALSE]
Expire == /\ s.pc="expire" /\ ~s.reading /\ s'=[Move("adopted", <<21>>) EXCEPT !.floor=4]
Reopen == /\ s.pc="adopted" /\ s'=Move("config", <<3>>)
Config == /\ s.pc="config" /\ s'=Move("short", <<10>>)
Expand == /\ s.pc="expand" /\ s'=Move("long", <<3>>)
Action == Choose \/ Pair \/ Stage \/ Follow \/ Write \/ Sync \/ Exit \/ Primary \/ Follower
          \/ Seal \/ AppendRoom \/ Pin \/ Block \/ Release \/ Index \/ Hold \/ Peer \/ Leave \/ Deny
          \/ Restart \/ List \/ Partner \/ Offline \/ ReadBack \/ Observe \/ Retry \/ Conflict
          \/ Shrink \/ Snapshot \/ Expire \/ Reopen \/ Config \/ Expand
Done == s.pc="done"
Next == Action \/ (Done /\ UNCHANGED s)
Durable == \A n \in s.acked: n<=s.synced /\ n<=Len(s.rows)
Once == \A i,j \in DOMAIN s.rows: i#j => s.rows[i]#s.rows[j]
Membership == s.left /\ s.pc \notin {"dmPage","done"} => s.alice=0 /\ s.bob=1
Retention == s.run=5 /\ s.pc \in {"short","expand","long","done"} => History= <<2,0,5,5,55>>
Pinned == s.run=5 /\ s.reading => s.floor=0 /\ s.sealed=(IF s.pc="snapshot" THEN 4 ELSE 2)
NoPeerFirst == ~(s.run=7 /\ s.synced=2 /\ ~s.left)
NoLeaveFirst == ~(s.run=6 /\ s.left /\ s.synced=1)
====
