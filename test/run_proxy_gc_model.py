"""Single-publisher barriers, one filesystem/SQLite reading per action."""


def proxy_trace(data):
    return rf'''---- MODULE Proxy_gcTrace ----
EXTENDS ProxyGC
VARIABLE cursor
Log == <<{data}>>
Start == Init /\ cursor=0
Disk == <<Cardinality(s.temps),s.blob,s.grant,Cardinality(s.pending),
          IF Cardinality(s.pending)=0 THEN 0 ELSE s.confirmed,s.posts,
          Cardinality(s.receipts),Cardinality(s.receipts),s.quarantine,s.locks,
          s.blocked,s.replay,IF s.server THEN 1 ELSE 0,IF s.proxy THEN 1 ELSE 0>>
Do(k) == CASE k=1 -> Stage(1)
           [] k=2 -> Rename(1)
           [] k=3 -> Grant(1)
           [] k=4 -> Checkpoint
           [] k=5 -> Commit
           [] k=6 -> Observe
           [] k=7 -> RefuseServer
           [] k=8 -> RefuseProxy
           [] k=9 -> Sweep
           [] k=10 -> Resume
           [] k=11 -> MissingSource
           [] k=12 -> Republish
           [] k=13 -> Retry
           [] k=14 -> Shutdown
           [] k=15 -> FinalSweep
           [] OTHER -> FALSE
Snapshot(row) == CASE row[1]=6 -> <<row[2],row[3],row[4],row[6]>>
                   [] row[1]=10 -> s.snapshot \o <<row[11],row[3],row[10],row[8]>>
                   [] OTHER -> s.snapshot
Step == \/ /\ cursor<Len(Log) /\ Do(Log[cursor+1][1])
           /\ s'.snapshot=Snapshot(Log[cursor+1])
           /\ Disk'=Tail(Log[cursor+1]) /\ cursor'=cursor+1
        \/ UNCHANGED <<s,cursor>>
Missing == ~(s.pc=8 /\ cursor=Len(Log))
====
'''
