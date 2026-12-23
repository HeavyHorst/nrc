---- MODULE MC ----
EXTENDS Naturals, FiniteSets, Sequences
VARIABLE s

Init == s \in {[file |-> f, pc |-> IF f THEN "upload" ELSE "save", event |-> 0,
              uploads |-> 0, journal |-> 0, restarts |-> 0, before |-> 0, cut |-> 0,
              key |-> 1, saved |-> 0, creates |-> 0, links |-> 0, createKeys |-> {}, linkKeys |-> {},
              assets |-> 0, edges |-> 0, receipts |-> {}, grants |-> 0,
              held |-> 0, postCommit |-> 0, edgeReplay |-> FALSE] : f \in BOOLEAN}

Upload == /\ s.pc = "upload"
          /\ s' = [s EXCEPT !.pc = "http", !.event = 1, !.uploads = @+1, !.grants = 1]
Save == /\ s.pc \in {"http", "save"}
        /\ s' = [s EXCEPT !.pc = "create", !.event = 0, !.journal = 1, !.saved = s.key]
Create == /\ s.pc = "create"
          /\ s' = [s EXCEPT !.pc = "write", !.event = 30, !.creates = @+1,
                   !.createKeys = @ \cup {s.key}]
Store == /\ s.pc = "write"
         /\ LET hit == s.key \in s.receipts IN
            s' = [s EXCEPT !.pc = "ack", !.event = IF hit THEN 186 ELSE 140,
                  !.assets = IF hit THEN @ ELSE @+1, !.receipts = @ \cup {s.key}]
Reconcile == /\ s.pc = "ack" /\ s.file
             /\ s' = [s EXCEPT !.pc = IF s.edges > 0 THEN "linked" ELSE "link", !.event = 0]
LinkKey == 10+s.key
Link == /\ s.pc = "link"
        /\ s' = [s EXCEPT !.pc = "edge", !.event = 40, !.links = @+1,
                 !.linkKeys = @ \cup {LinkKey}]
StoreEdge == /\ s.pc = "edge"
             /\ LET hit == LinkKey \in s.receipts IN
                s' = [s EXCEPT !.pc = "linked", !.event = IF hit THEN 186 ELSE 150,
                      !.edges = IF hit THEN @ ELSE @+1, !.receipts = @ \cup {LinkKey}, !.edgeReplay = hit]
Late == /\ s.held # 0
        /\ LET hit == s.held \in s.receipts IN
           s' = [s EXCEPT !.held = 0, !.event = IF hit THEN 186 ELSE 150,
                 !.edges = IF hit THEN @ ELSE @+1, !.receipts = @ \cup {s.held}]
Finish == /\ s.pc = "linked" \/ (s.pc = "ack" /\ ~s.file)
          /\ s' = [s EXCEPT !.pc = "done", !.event = 0, !.journal = 0]

Cut == CASE s.pc = "http" -> 0 [] s.pc = "create" -> 1
         [] s.pc = "ack" -> IF s.file THEN 2 ELSE 4 [] s.pc = "linked" -> 3
         [] s.pc = "edge" -> 5 [] OTHER -> 6
Restart == /\ s.restarts < 2 /\ s.pc \in {"http","create","write","ack","link","edge","linked"}
           /\ s' = [s EXCEPT !.pc = "wait", !.event = 2, !.restarts = @+1,
                    !.held = IF s.pc = "edge" THEN LinkKey ELSE @,
                    !.postCommit = IF s.pc = "ack" THEN @+1 ELSE @,
                    !.cut = Cut, !.before = s.journal, !.key = 0]
Resume == /\ s.pc = "wait"
          /\ s' = [s EXCEPT !.pc = IF s.journal = 1 THEN "create" ELSE "upload",
                   !.event = 3, !.key = IF s.journal = 1 THEN s.saved ELSE s.restarts+1]

Next == Upload \/ Save \/ Create \/ Store \/ Reconcile \/ Link \/ StoreEdge \/ Finish
        \/ Restart \/ Resume \/ Late \/ (s.pc = "done" /\ UNCHANGED s)
Observation == <<s.cut,s.uploads,s.creates,Cardinality(s.createKeys),s.links,
                 Cardinality(s.linkKeys),s.assets,s.edges,s.before,s.journal>>
Once == s.assets <= 1 /\ s.edges <= 1 /\ s.edges <= s.assets
Pending == s.pc = "create" \/ (s.pc # "done" /\ s.creates > 0) => s.journal = 1
Complete == s.pc = "done" => s.assets = 1 /\ s.journal = 0 /\
            (IF s.file THEN s.edges = 1 /\ s.grants = 1 ELSE s.edges = 0 /\ s.uploads = 0)
NoSecondLoss == ~(s.pc = "done" /\ s.postCommit = 2 /\ s.creates = 3 /\ s.edges = 1)
NoEdgeReplay == ~(s.pc = "done" /\ s.edgeReplay /\ s.links = 2 /\ s.edges = 1)
OneEdge == s.edges <= 1
====
