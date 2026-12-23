# Execution and publication use different predecessors

At NRC 8f0e557, `workspace_db/executor_linux.odin:595-618` substitutes the last
same-order group member for the shared `finished` value during selection. Other
lanes see only the atomic value. Grouping starts immediately. Commit fd4fe15
removed the collection sleep still described in the development guide.

`execute_job` (754-789) runs each handler under a savepoint, seals output and
removes failed output. A constraint can mean either a local rejection or an
already aborted transaction. `execute_group` (899-910) tests autocommit before
continuing. An unsuccessful seal can stop collection before the third request.
`workspace_db/store.odin:145-161` finalizes projections before COMMIT. Either can
fail while the outer transaction still needs rollback. The publication loop
(executor:919-932) replaces all statuses and clears output on group failure.

History: 6d7a5f0 introduced the savepoint path. The group commit issue search
returned no matches. The test fixtures at executor_linux_test.odin:260-295
and 456-540 distinguish failure sites without changing SQLite return codes.
The bounded model collapses successful BEGIN into the first take and savepoint
cleanup into one execution step. It observes the actual group size at decision,
and keeps sequence advancement separate from publication.
