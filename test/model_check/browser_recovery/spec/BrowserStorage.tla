---- MODULE BrowserStorage ----
EXTENDS Naturals, Sequences, FiniteSets
VARIABLE s
Tabs == {1,2}
\* The browser saved one upload with two operation IDs. File counts omit the company.
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, snapshot |-> <<>>, pending |-> 1,
            blob |-> 1, quarantine |-> 0, synced |-> TRUE, missing |-> 0,
            fileFail |-> 0, dirFail |-> 0, creates |-> 0, links |-> 0,
            created |-> 0, linked |-> 0, files |-> 0, edges |-> 0, attachments |-> 0,
            cli |-> 0, beforeCreate |-> 0, beforeLink |-> 0,
            heads |-> {}, sent |-> {}, replies |-> {}, linking |-> {},
            done |-> {}, download |-> 0, restored |-> 0]
Init == s=Initial
FirstCreate == /\ s.pc=0 /\ s.created=0
               /\ s'=[s EXCEPT !.creates=1, !.created=1, !.files=1, !.attachments=1]
FirstLink == /\ s.pc=0 /\ s.created=1 /\ s.linked=0
             /\ s'=[s EXCEPT !.links=1, !.linked=1, !.edges=1]
\* Stop before create or with the last ACK withheld, then stop both storage owners.
Kill == /\ s.pc=0
        /\ s'=[s EXCEPT !.pc=1, !.cut=1+s.created+s.linked,
                         !.snapshot= <<s.files,s.edges,s.pending>>]
Sweep == /\ s.pc=1
         /\ s'=[s EXCEPT !.pc=2, !.blob=IF s.attachments=0 THEN 0 ELSE @,
                          !.quarantine=IF s.attachments=0 THEN 1 ELSE 0,
                          !.synced=s.attachments>0]
Restart == /\ s.pc=2
           /\ s'=[s EXCEPT !.pc=IF s.blob=0 THEN 3 ELSE 5,
                            !.snapshot=@ \o <<s.blob,s.quarantine>>]
MissingHead == /\ s.pc=3 /\ s.blob=0 /\ s.missing=0
               /\ s'=[s EXCEPT !.missing=1]
\* CLI and proxy die after rename, before directory sync or a CLI File write.
LoseRename == /\ s.pc=3 /\ s.missing=1
              /\ s'=[s EXCEPT !.pc=4, !.blob=1, !.synced=FALSE]
FileRefusal == /\ s.pc=4 /\ s.fileFail=0
               /\ s'=[s EXCEPT !.fileFail=1]
DirRefusal == /\ s.pc=4 /\ s.fileFail=1
              /\ s'=[s EXCEPT !.pc=5, !.dirFail=1]

\* Both tabs verify storage and queue encoded creates before either write is released.
TabHead(t) == /\ s.pc=5 /\ s.blob=1 /\ s.pending=1 /\ t \notin s.heads
              /\ s'=[s EXCEPT !.heads=@ \cup {t}, !.synced=TRUE]
Send(t) == /\ s.pc=5 /\ t \in s.heads /\ t \notin s.sent
           /\ s'=[s EXCEPT !.sent=@ \cup {t}, !.creates=@+1]
CLI == /\ s.pc=5 /\ s.sent=Tabs /\ s.cli=0
       /\ (s.replies={} \/ s.done=Tabs \/ (s.linking=Tabs /\ s.done={}))
       /\ s'=[s EXCEPT !.cli=1, !.peer=IF s.replies={} THEN 1 ELSE IF s.done=Tabs THEN 2 ELSE 3,
                        !.files=@+1, !.attachments=@+1]
\* Each tab uses the saved create and link keys, not the CLI key or blob digest.
Create(t) == /\ s.pc=5 /\ s.sent=Tabs /\ t \notin s.replies
             /\ s'=[s EXCEPT !.replies=@ \cup {t}, !.created=1,
                              !.beforeCreate=IF s.replies={} THEN s.cli ELSE @,
                              !.files=@+(1-s.created), !.attachments=@+(1-s.created)]
Reconcile(t) == /\ s.pc=5 /\ t \in s.replies /\ t \notin (s.linking \cup s.done)
                /\ IF s.edges>0 THEN s'=[s EXCEPT !.done=@ \cup {t}, !.pending=0]
                   ELSE s'=[s EXCEPT !.linking=@ \cup {t}, !.links=@+1]
Link(t) == /\ s.pc=5 /\ s.linking=Tabs /\ t \notin s.done
           /\ s'=[s EXCEPT !.linked=1, !.edges=@+(1-s.linked),
                            !.beforeLink=IF s.done={} THEN s.cli ELSE @,
                            !.done=@ \cup {t}, !.pending=0]
Download == /\ s.pc=5 /\ s.done=Tabs /\ s.cli=1
            /\ s'=[s EXCEPT !.pc=6, !.download=s.blob]
Finish == /\ s.pc=6 /\ s.cut#1 /\ s'=[s EXCEPT !.pc=8]
RemoveActive == /\ s.pc=6 /\ s.cut=1 /\ s'=[s EXCEPT !.pc=7, !.blob=0, !.synced=FALSE]
Restore == /\ s.pc=7 /\ s.attachments>0 /\ s.blob=0 /\ s.quarantine=1
           /\ s'=[s EXCEPT !.pc=8, !.blob=s.quarantine, !.restored=1, !.synced=TRUE]
Action == FirstCreate \/ FirstLink \/ Kill \/ Sweep \/ Restart \/ MissingHead \/ LoseRename
          \/ FileRefusal \/ DirRefusal \/ CLI \/ Download \/ Finish \/ RemoveActive \/ Restore
          \/ (\E t \in Tabs: TabHead(t) \/ Send(t) \/ Create(t) \/ Reconcile(t) \/ Link(t))
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer>> \o s.snapshot \o <<s.missing,s.fileFail,s.dirFail,s.beforeCreate,s.beforeLink,s.creates,s.links,
       s.files,s.edges,s.attachments,s.pending,s.download,s.restored>>

SweepSafe == s.pc=2 => s.blob=s.attachments /\ s.blob+s.quarantine=1
Journal == (s.pending=1)=(s.done={}) /\ (s.done#{} => s.linked=1)
Refusals == s.pc>=5 => s.missing=s.quarantine /\ s.fileFail=s.missing /\ s.dirFail=s.missing
Confirmed == s.sent \subseteq s.heads /\ (s.heads#{} /\ s.blob=1 => s.synced)
Gates == (s.replies#{} => s.sent=Tabs) /\ (s.done#{} /\ s.cut#3 => s.linking=Tabs)
Order == /\ (s.peer=2 => s.done=Tabs)
         /\ (s.peer=3 => s.linking=Tabs /\ s.beforeCreate=0 /\ (s.done#{} => s.beforeLink=1))
Sends == s.cut#0 => s.creates=Cardinality(s.sent)+s.snapshot[1] /\ s.links=Cardinality(s.linking)+s.snapshot[2]
Once == s.files=s.created+s.cli /\ s.attachments=s.files
OneEdge == s.edges=s.linked /\ s.linked<=s.created
Reconciled == s.cut=3 => s.links=1
Complete == s.pc=8 => s.files=2 /\ s.edges=1 /\ s.pending=0 /\ s.download=1
Restored == s.pc=8 => s.blob=1 /\ s.restored=s.quarantine
NoLate == ~(s.pc=8 /\ s.cut=1 /\ s.peer=2 /\ s.restored=1 /\ s.links=2)
====
