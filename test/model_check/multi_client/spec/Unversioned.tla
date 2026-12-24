---- MODULE Unversioned ----
EXTENDS Naturals, Sequences
VARIABLE s
\* Modes: CLI title vs browser color (direct, batch), drop, title, move,
\* task delete, document replacement, document delete, CLI task/document delete.
\* Mode 11 uses the standalone CLI replacement instead of the batch patch.
Doc(m) == m \in {7,8,10,11}
Empty == [name |-> 0, body |-> 0, color |-> 0, priority |-> 0, status |-> 0]
Seed(m) == [Empty EXCEPT !.name=1, !.body=1, !.color=IF Doc(m) THEN 0 ELSE 3,
                         !.priority=IF Doc(m) THEN 0 ELSE 128]
Initial == [mode |-> 0, actor |-> 0, phase |-> 0, row |-> Empty, ok |-> 0, commits |-> 0]
Init == s=Initial
Web(m,r) == CASE m \in {1,2} -> [r EXCEPT !.color=4]
              [] m=3 -> [r EXCEPT !.priority=210]
              [] m \in {4,9} -> [r EXCEPT !.name=2]
              [] m=5 -> [r EXCEPT !.status=1]
              [] m \in {6,8} -> Empty
              [] OTHER -> [r EXCEPT !.name=1, !.body=2]
CLI(m,r) == CASE m=5 -> [r EXCEPT !.status=2]
              [] m \in {9,10} -> Empty
              [] m=11 -> [r EXCEPT !.name=3, !.body=0]
              [] OTHER -> [r EXCEPT !.name=3]
Write(m,a,r) == LET stale == m=3 /\ a=1 /\ s.phase=1
                    ok == IF r=Empty \/ stale THEN 0 ELSE 1 IN
    [s EXCEPT !.mode=m, !.actor=a, !.phase=@+1, !.ok=ok, !.commits=@+ok,
              !.row=IF stale THEN r ELSE IF ok=0 THEN Empty ELSE IF a=1 THEN Web(m,r) ELSE CLI(m,r)]
Action == \/ /\ s.phase=0 /\ \E m \in 1..11, a \in 1..2 : s'=Write(m,a,Seed(m))
          \/ /\ s.phase=1 /\ s'=Write(s.mode,3-s.actor,s.row)
Next == Action \/ UNCHANGED s
Done == s.phase=2
Obs == <<s.mode,s.actor,s.ok,s.row.name,s.row.body,s.row.color,s.row.priority,s.row.status,s.commits>>
Color == Done /\ s.mode \in {1,2} => s.row.color=4 /\ s.row.name=3
Priority == Done /\ s.mode=3 => s.row.name=3 /\ s.row.color=3 /\
            IF s.actor=1 THEN s.row.priority=128 /\ s.ok=0 /\ s.commits=1 ELSE s.row.priority=210 /\ s.commits=2
Absent == Done /\ s.mode \in {6,8,9,10} => s.row=Empty /\ (s.ok=0 <=> s.commits=1)
\* Policy probes, not guarantees of the unversioned protocol.
NoLostTitle == ~(Done /\ s.mode=4 /\ s.actor=1 /\ s.row.name=2 /\ s.commits=2)
NoLostPreview == ~(Done /\ s.mode=7 /\ s.actor=1 /\ s.row.name=1 /\ s.commits=2)
NoStaleDelete == ~(Done /\ s.mode=8 /\ s.actor=1 /\ s.row=Empty /\ s.commits=2)
NoClearedBody == ~(Done /\ s.mode=11 /\ s.actor=2 /\ s.row.body=0 /\ s.commits=2)
====
