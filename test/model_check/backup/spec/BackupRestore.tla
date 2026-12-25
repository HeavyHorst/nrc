---- MODULE BackupRestore ----
EXTENDS Naturals, Sequences
VARIABLE s
Initial == [pc |-> 0, cut |-> 0, peer |-> 0, partial |-> <<0,0>>, online |-> FALSE,
            rows |-> 0, files |-> 0, before |-> <<>>, blocked |-> 0, posts |-> 0,
            replay |-> 0, pending |-> 1, downloads |-> 0]
Init == s=Initial
Choose == /\ s.pc=0 /\ \E c \in 1..2: s'=[s EXCEPT !.cut=c, !.pc=1]
Interrupt(d,f) == /\ s.pc=1
                  /\ s'=[s EXCEPT !.pc=2, !.peer=1+d+2*f, !.partial= <<d,f>>]
\* Operator discards any interrupted extraction and starts from the verified pair.
Extract == /\ s.pc=2 /\ s'=[s EXCEPT !.pc=3, !.rows=s.cut, !.files=s.cut]
StartServices == /\ s.pc=3
                 /\ s'=[s EXCEPT !.pc=4, !.online=TRUE, !.before= <<s.rows,s.files>>]
\* HEAD denies access both before and after the local source returns.
Refuse == /\ s.pc=4 /\ s.files=1
           /\ s'=[s EXCEPT !.pc=IF s.blocked=0 THEN 4 ELSE 5, !.blocked=@+1]
Reupload == /\ s.pc=5 /\ s'=[s EXCEPT !.pc=6, !.files=@+1, !.posts=@+1]
Confirm == /\ s.pc=4 /\ s.files=2 /\ s'=[s EXCEPT !.pc=6]
Retry == /\ s.pc=6 /\ s'=[s EXCEPT !.pc=7, !.rows=@+(2-s.rows), !.replay=s.rows-1, !.pending=0]
Download == /\ s.pc=7 /\ s'=[s EXCEPT !.pc=8, !.downloads=s.files]
Action == Choose \/ Interrupt(0,0) \/ Interrupt(1,0) \/ Interrupt(0,1) \/ Extract \/ StartServices
          \/ Refuse \/ Reupload \/ Confirm \/ Retry \/ Download
Next == Action \/ UNCHANGED s
Obs == <<s.cut,s.peer>> \o s.partial \o s.before \o <<s.blocked,s.posts,s.replay,s.rows,s.pending,s.downloads>>
Offline == s.online => s.pc>=4
Paired == s.pc=4 => s.rows=s.cut /\ s.files=s.cut
Source == s.pc>=5 => s.blocked+2*s.cut=4 /\ (s.pc>=6 => s.posts+s.cut=2)
Once == s.pc>=7 => s.rows=2
Replay == s.pc>=7 => s.replay=s.cut-1
Cleanup == (s.pending=0)=(s.pc>=7)
Available == s.rows<=s.files /\ (s.pc=8 => s.downloads=2)
NoLate == ~(s.pc=8 /\ s.peer=3 /\ s.blocked=2 /\ s.posts=1)
====
