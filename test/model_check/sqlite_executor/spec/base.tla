---- MODULE base ----
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT Mode
Jobs == 1..4
Lanes == {1,2}  \* writer, reader; worker is 3
Key(j) == <<1,1,2,3>>[j]
WireKey(j) == <<"1","2","4294967297">>[Key(j)]
Lane(j) == IF j = 3 THEN 1 ELSE IF j = 4 THEN 2 ELSE IF Mode \in {2,3} THEN j ELSE 3-j
Spool(j) == j = 1 /\ Mode \in 1..3

VARIABLES phase, submitted, seq, finished, received, active, queues, pending, drain,
          held, credits, chunk, failed, writes, delivered
vars == <<phase,submitted,seq,finished,received,active,queues,pending,drain,
          held,credits,chunk,failed,writes,delivered>>
Zero == [j \in Jobs |-> 0]
Init == /\ phase = [j \in Jobs |-> "new"]
        /\ drain = 1
        /\ submitted = Zero /\ seq = Zero /\ finished = Zero /\ received = Zero
        /\ active = [t \in Lanes |-> 0] /\ queues = [t \in Lanes |-> <<>>]
        /\ pending = <<>> /\ held = 0 /\ credits = 0 /\ chunk = 1 /\ failed = FALSE
        /\ writes = <<>> /\ delivered = <<>>
Move(j,s) == phase' = [phase EXCEPT ![j] = s]
More(j) == Spool(j) /\ chunk = 1

\* workspace_db/executor_linux.odin:404-432. Worker submits the fixture in order.
Submit(j) ==
    /\ phase[j] = "new" /\ \A i \in 1..(j-1) : phase[i] # "new"
    /\ submitted' = [submitted EXCEPT ![Key(j)] = @+1]
    /\ seq' = [seq EXCEPT ![j] = submitted'[Key(j)]]
    /\ credits' = credits+1 /\ Move(j,"queued")
    /\ UNCHANGED <<finished,received,active,queues,pending,drain,held,chunk,failed,writes,delivered>>

\* :595-619,694-696. Lane scans in submission order, skipping blocked keys.
Ready(j) == phase[j] = "queued" /\ seq[j] = finished[Key(j)]+1
Streaming == Spool(1) /\ phase[1] \in {"posted","pending","held","returned"}
Take(j) ==
    /\ active[Lane(j)] = 0 /\ Ready(j)
    /\ ~(Lane(j) = 1 /\ Lane(1) = 1 /\ Streaming)
    /\ \A i \in 1..(j-1) : Lane(i) # Lane(j) \/ ~Ready(i)
    /\ active' = [active EXCEPT ![Lane(j)] = j] /\ Move(j,"running")
    /\ writes' = IF Lane(j) = 1 THEN Append(writes,j) ELSE writes
    /\ UNCHANGED <<submitted,seq,finished,received,queues,pending,drain,held,credits,chunk,failed,delivered>>

\* :709. Linearize independent reads at snapshot acquisition and writes at commit.
Execute(j) ==
    /\ Mode >= 4 /\ phase[j] = "running" /\ Move(j,"executed")
    /\ UNCHANGED <<submitted,seq,finished,received,active,queues,pending,drain,held,credits,chunk,failed,writes,delivered>>
Rows == Cardinality({j \in {2,3} : phase[j] \notin {"new","queued","running"}})

\* :572-575,677-680,713. The other lane can advance the frontier before readback.
Store(j) ==
    /\ IF Spool(j) THEN phase[j] = "returned" /\ ~More(j) /\ active[Lane(j)] = 0
                   ELSE phase[j] = (IF Mode >= 4 THEN "executed" ELSE "running")
    /\ finished' = [finished EXCEPT ![Key(j)] = seq[j]]
    /\ active' = [active EXCEPT ![Lane(j)] = j] /\ Move(j,"stored")
    /\ UNCHANGED <<submitted,seq,received,queues,pending,drain,held,credits,chunk,failed,writes,delivered>>
Finish(j) ==
    /\ phase[j] = "stored"
    /\ active' = IF Spool(j) THEN [active EXCEPT ![Lane(j)] = 0] ELSE active
    /\ Move(j, IF Spool(j) THEN "done" ELSE "ready")
    /\ UNCHANGED <<submitted,seq,received,finished,queues,pending,drain,held,credits,chunk,failed,writes,delivered>>

\* :682-690,713-716. Only a returned nonterminal chunk triggers another read.
Publish(j) ==
    /\ IF phase[j] = "returned"
       THEN /\ More(j) /\ active[Lane(j)] = 0 /\ chunk' = chunk+1 /\ failed' = (Mode = 3)
       ELSE /\ phase[j] = (IF Spool(j) THEN "running" ELSE "ready") /\ UNCHANGED <<chunk,failed>>
    /\ queues' = [queues EXCEPT ![Lane(j)] = Append(@,j)] /\ Move(j,"posted")
    /\ active' = [active EXCEPT ![Lane(j)] = 0]
    /\ UNCHANGED <<submitted,seq,finished,received,pending,drain,held,credits,writes,delivered>>

\* :436-441. Empty pops end each lane. A later push waits for the next call.
Draining == phase[4] # "new" /\ credits > 0 /\ held = 0
Pop(j) ==
    /\ Draining /\ drain = Lane(j) /\ queues[drain] # <<>> /\ Head(queues[drain]) = j
    /\ queues' = [queues EXCEPT ![Lane(j)] = Tail(@)] /\ pending' = Append(pending,j)
    /\ Move(j,"pending")
    /\ UNCHANGED <<submitted,seq,finished,received,active,drain,held,credits,chunk,failed,writes,delivered>>
Empty(lane) ==
    /\ Draining /\ lane \in Lanes /\ drain = lane /\ queues[lane] = <<>> /\ drain' = lane+1
    /\ UNCHANGED <<phase,submitted,seq,finished,received,active,queues,pending,held,credits,chunk,failed,writes,delivered>>

\* :443-454. An earlier skipped writer blocks all later writers in this scan.
Eligible(i) == LET j == pending[i] IN
    /\ seq[j] = received[Key(j)]+1
    /\ Lane(j) # 1 \/ (\A k \in 1..(i-1) : Lane(pending[k]) # 1)
Receive(j) ==
    /\ drain = 3 /\ drain' = 1 /\ phase[j] = "pending"
    /\ \E i \in DOMAIN pending :
        /\ pending[i] = j /\ Eligible(i) /\ \A k \in 1..(i-1) : ~Eligible(k)
    /\ pending' = SelectSeq(pending,LAMBDA x : x # j) /\ held' = j /\ Move(j,"held")
    /\ received' = IF More(j) THEN received ELSE [received EXCEPT ![Key(j)] = @+1]
    /\ delivered' = IF More(j) THEN delivered ELSE Append(delivered,j)
    /\ UNCHANGED <<submitted,seq,finished,active,queues,credits,chunk,failed,writes>>
Miss ==
    /\ drain = 3 /\ drain' = 1 /\ \A i \in DOMAIN pending : ~Eligible(i)
    /\ UNCHANGED <<phase,submitted,seq,finished,received,active,queues,pending,held,credits,chunk,failed,writes,delivered>>

\* :459-484. Releasing the last chunk refunds credit before lane cleanup.
Release(j) ==
    /\ held = j /\ held' = 0 /\ credits' = IF More(j) THEN credits ELSE credits-1
    /\ Move(j,IF Spool(j) THEN "returned" ELSE "done")
    /\ UNCHANGED <<submitted,seq,finished,received,active,queues,pending,drain,chunk,failed,writes,delivered>>

Step(op,j) == CASE op = "submit" -> Submit(j) [] op = "take" -> Take(j)
               [] op = "execute" -> Execute(j)
               [] op = "store" -> Store(j) [] op = "empty" -> Empty(j) [] op = "miss" -> j = 0 /\ Miss
               [] op = "finish" -> Finish(j) [] op = "publish" -> Publish(j)
               [] op = "pop" -> Pop(j) [] op = "receive" -> Receive(j) [] op = "release" -> Release(j)
Done == (\A j \in Jobs : phase[j] = "done") /\ credits = 0 /\ Len(delivered) = 4
====
