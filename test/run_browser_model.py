"""Journal matcher for the closed-profile comment retry (cut 4)."""


def wrapper(data):
    return rf'''---- MODULE BrowserTrace ----
EXTENDS MC
VARIABLE i
Log == <<{data}>>
Start == Init /\ ~s.file /\ i=0
Match == CASE i=0 -> Save /\ Log[1] = <<s'.journal,s'.saved>>
           [] i=1 -> Create /\ Log[2] = <<s'.journal,s'.saved,s'.key>> /\ Log[2][3] \in s'.createKeys
           [] i=2 -> Store /\ s'.event=140
           [] i=3 -> Restart /\ Log[3] = <<s'.before,s'.saved>>
           [] i=4 -> Resume /\ Log[4] = <<s'.journal,s'.saved,s'.key>>
           [] i=5 -> Create /\ Log[5] = <<s'.journal,s'.saved,s'.key>> /\ Log[5][3] \in s'.createKeys
           [] i=6 -> Store /\ s'.event=186 /\ Log[6] = <<s'.journal,s'.saved,s'.event>> /\ Log[6][2]=Log[5][3]
           [] i=7 -> Finish /\ Log[7] = <<s'.journal>>
           [] OTHER -> FALSE
Step == (Match /\ i'=i+1) \/ UNCHANGED <<s,i>>
Missing == ~(i=8 /\ s.pc="done")
====
'''
