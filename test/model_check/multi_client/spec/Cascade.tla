---- MODULE Cascade ----
EXTENDS Naturals, Sequences
VARIABLE s
\* One socket projection. 1/2: edit/create; 3: control update; 4..10: deletes.
\* 11..13: disconnect, session initialization and completion of explicit reads.
Live == <<1,1,1,1,1,1,1,0,1,1,1,1,1,1,1,0,0>>
Gone(t) == <<0,0,0,0,0,1,1,t,0,0,0,0,0,0,0,0,0>>
Direct(v) == [v EXCEPT ![4]=0, ![9]=0, ![10]=0]
Deep(v) == [v EXCEPT ![5]=0, ![11]=0, ![12]=0]
Apply(v,e) == CASE e=1 -> IF v[2]=0 THEN v ELSE [v EXCEPT ![16]=1]
                [] e=2 -> IF v[15]=0 THEN v ELSE [v EXCEPT ![17]=1]
                [] e=3 -> [v EXCEPT ![8]=1]
                [] e=4 -> Direct(v)
                [] e=5 -> Deep(v)
                [] e=6 -> [v EXCEPT ![17]=0]
                [] e=7 -> [v EXCEPT ![15]=0]
                [] e=8 -> [v EXCEPT ![3]=0, ![14]=0]
                [] e=9 -> [v EXCEPT ![2]=0, ![13]=0, ![16]=0]
                [] e=10 -> [Direct(v) EXCEPT ![1]=0]
                [] e=11 -> [v EXCEPT ![1]=0, ![7]=0, ![8]=0]
                [] e=12 -> [Deep(Direct(v)) EXCEPT ![2]=0, ![3]=0, ![13]=0, ![14]=0, ![15]=0]
\* k counts successful writes preceding deletion on the workspace owner.
\* tx: 0 single delete, 1 CLI commit, 2 injected failure after staging.
Plan(k,t) == (IF t#0 THEN <<3>> ELSE SubSeq(<<1,2>>,1,k))
             \o <<4,5>> \o (IF k=2 THEN <<6>> ELSE <<>>) \o <<7,8,9,10>>
Initials == {r \in {[tx |-> t, k |-> k, who |-> w, late |-> l, pending |-> Plan(k,t),
              out |-> <<>>, db |-> Live, staged |-> Live, v |-> Live, phase |-> 0, event |-> 0] :
             t \in 0..2, k \in 0..2, w \in 1..2, l \in 0..1} :
             (r.tx=0 \/ r.k=0) /\ (r.late=0 \/ (r.k=2 /\ r.who=1))}
Init == s \in Initials
Stage == /\ s.phase=0 /\ s.pending # <<>>
         /\ LET e == Head(s.pending)
                skip == e=4 /\ s.who=2 /\ s.tx=0
             IN s' = [s EXCEPT !.pending=Tail(@), !.staged=Apply(@,e),
                               !.out=IF skip THEN @ ELSE Append(@,e)]
Publish == /\ s.phase=0 /\ s.pending = <<>>
           /\ s' = [s EXCEPT !.phase=1, !.db=IF s.tx=2 THEN s.db ELSE s.staged,
                    !.out=IF s.tx=2 THEN <<>> ELSE IF s.late=1 THEN Tail(Tail(@)) \o <<1,2>> ELSE @]
Deliver == /\ s.phase=1 /\ s.out # <<>>
           /\ LET e == Head(s.out) IN s' = [s EXCEPT !.v=Apply(@,e), !.out=Tail(@), !.event=e]
Close == /\ s.phase=1 /\ s.who=1 /\ s.k=0
         /\ s' = [s EXCEPT !.phase=2, !.out = <<>>, !.event=11, !.v=Apply(@,11)]
Ready == /\ s.phase=2 /\ s' = [s EXCEPT !.phase=3, !.event=12, !.v=Apply(@,12)]
\* Missing ID rows are not negative records. A stale document survives a merge.
Reload == /\ s.phase=3 /\ s' = [s EXCEPT !.phase=4, !.event=13,
                  !.v=[s.db EXCEPT ![15]=IF s.db[15]=1 THEN 1 ELSE s.v[15]]]
Action == Stage \/ Publish \/ Deliver \/ Close \/ Ready \/ Reload
Counts == <<s.db[1],s.db[8],s.db[6]+s.db[2]+s.db[3]+s.db[15]+s.db[17],s.db[4]+s.db[5]>>
\* CLI batches expose the prepared frame and the durable output queue.
Sample == CASE s.phase=0 /\ s'.phase=0 -> <<14,Head(s.pending),Len(s'.out)>>
            [] s.phase=0 /\ s'.phase=1 -> <<15,Len(s'.out)>> \o Counts'
            [] OTHER -> <<s'.event>> \o s'.v \o (IF s'.event<=11 THEN s.v ELSE <<>>)
Next == Action \/ UNCHANGED s
Done == (s.phase=1 /\ s.out = <<>>) \/ s.phase=4
Atomic == s.db = (IF s.phase=0 \/ s.tx=2 THEN Live ELSE Gone(s.tx))
Rollback == s.tx=2 /\ s.phase=1 => s.out = <<>> /\ s.v=Live
Indexes == s.v[4]=s.v[9] /\ s.v[4]=s.v[10] /\ s.v[5]=s.v[11] /\ s.v[5]=s.v[12]
Fresh == s.phase=3 => s.v=[Gone(0) EXCEPT ![7]=0]
Converged == Done => s.v=s.db
NoLate == ~(Done /\ s.late=1)
NoSplit == ~(Done /\ s.k=1)
NoRollback == ~(s.phase=4 /\ s.tx=2)
NoCut == ~(s.phase=2 /\ s.v[4]=0 /\ s.v[5]=1)
====
