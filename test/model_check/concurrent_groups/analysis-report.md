# Three independent orderings

NRC 8f0e557, `workspace_db/executor_linux.odin`. Commit 6d7a5f0 introduced the
pending scan, writer barrier and streaming gate. The group-commit issue search
returned no matches. The fixtures at `executor_linux_test.odin:103-249,299-387`
cover reader bypass, writer delivery and spooling separately.

* Lines 595-618 use the last matching member of the current group instead of
  the shared finished counter. A scan skips W1 while R5 runs. W4 must match B,
  even when C is the last job in the group. The reader never sees this list.
* Lines 899-932 stop collection at an open spool, then resolve the transaction.
  A failed commit destroys output before testing whether to increment streaming.
  Lines 675-695 only advance a live spool on terminal return.
* Lines 436-480 merge by sequence and preserve writer order. Model the projection
  onto each lane, allowing either eligible lane to win when both are ready. This
  omits the exact timing of queue drains. A counterexample depending on that
  choice needs an executor replay. The earlier executor model covers individual
  queue pops. Successful BEGIN and savepoint setup stay implicit.
