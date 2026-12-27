---- MODULE Update ----
EXTENDS Pressure

\* d4d85608: worker_db_submit_monitor_maintenance remembers Worker_Limit;
\* worker_db_release retries inside the drain. Pressure owns both changes
\* and the revised one-tick fixture (including Dispatch's page position).
AffectedActions == Refuse \/ (Retry /\ Admit) \/ Collect \/ Dispatch
\* Keep the unchanged socket producers that saturate the port and the final
\* drain concrete. Focus stops after the first 32 completions, before refill.
InteractionActions == (s.admitted<48 /\ Admit) \/ Drain
Concrete == AffectedActions \/ InteractionActions
FocusNext == Concrete \/ (Idle /\ s.collected=32 /\ UNCHANGED s)

\* test/e2e/maintenance_load_test.go: the next burst starts after the group.
\* Coalesce any nonempty prefix of socket refills, retaining its last event.
\* Only occupancy, admitted and event may change. No invented completions.
EnvUpdate == /\ Idle /\ s.collected>=32
             /\ \E k \in 1..(48-s.used):
                  /\ s.admitted+k<=112
                  /\ s'=[s EXCEPT !.used=@+k, !.admitted=@+k,
                                  !.event= <<1,s.admitted+k,s.used+k>>]
OpenNext == Concrete \/ EnvUpdate \/ (Done /\ UNCHANGED s)
\* Check all omitted real edges, not just those satisfying our rely guard.
Discharge == [][Concrete \/ EnvUpdate]_s

\* Pressure!Collect(1) -> Admit(49) -> Collect(2): release restores all
\* 48 occupied slots before the next completion, not at the next timer.
FirstRelease == /\ (s.collected=1 /\ s.admitted>48 =>
                      s.event= <<3,49,48>> /\ s.used=48 /\ s.refused=1)
                /\ (s.collected=2 => s.admitted=49 /\ s.used=47)
\* Pressure!Dispatch / Collect: FIFO delivery after a replacement burst.
PageOrder == /\ (s.sent=64 /\ s.collected=32 => s.event= <<4,33,32,17>>)
             /\ (s.collected=49 => s.event= <<6,49,31>> /\ s.pages=1)

\* Negated reachability canaries, checked independently of safety.
MissingRetry == s.collected#2
MissingPage == s.collected#49
====
