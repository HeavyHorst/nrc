"""Match the lost-ack/peer-edit run without using its final Obs as a history."""


def wrapper(data):
    return rf'''---- MODULE CliTrace ----
EXTENDS Recovery
VARIABLE i
Log == <<{data}>>
Start == Init /\ i=0
Disk == <<s.pending,s.checkpoint,s.rev,s.live,s.files,s.receipts>>
Match == CASE i=0 -> Publish /\ Log[1]=Append(Append(Disk',s'.posts),s'.blob)
           [] i=1 -> Checkpoint /\ Log[2]=Disk'
           [] i=2 -> Forward
           [] i=3 -> Execute /\ Log[3]=Disk'
           [] i=4 -> Reply
           [] i=5 -> Crash /\ Log[4]=Disk' /\ Log[4][6]=s'.before
           [] i=6 -> Peer(1) /\ Log[5]=Disk'
           [] i=7 -> Resume(FALSE)
           [] i=8 -> Forward
           [] i=9 -> Execute
           [] i=10 -> Finish /\ Log[6] = <<s'.pending,s'.rev,s'.live,s'.files,s'.receipts>>
           [] OTHER -> FALSE
Step == (Match /\ i'=i+1) \/ UNCHANGED <<s,i>>
Missing == ~(i=11 /\ s.pc=8)
====
'''
