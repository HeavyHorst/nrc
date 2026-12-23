# Where a wake can be coalesced

At 8f0e557, `workspace_db/executor_linux.odin:951-974` exchanges `pending`
before the write. Another publisher may skip its write even while the first
publisher has not entered the kernel. `spsc/spsc.odin:66-93` publishes a slot
with a release store and checks the head with an acquire load. The model splits
publication, exchange and write, and records the actual value read on drain.

The worker drains, clears and rechecks the merge list and both lanes at
`:507-518`. A partial receive can leave ready work only in the list. A later
sequence alone must not cause a busy loop. On the executor side `:718-738`
checks closure before the queues. Pending work forces a rescan before the
exit decision. `:428-432,521-524` publish the final request and then closure.

Commit `6d7a5f0` introduced this protocol. The eventfd issue search returned
no matches. `docs/DEVELOPMENT.md:1340-1355` describes the contract. The slow
port test at `workspace_db/executor_linux_test.odin:1130-1136` samples poll
after rearm; the new cases also sample inside the producer's notification gap.
