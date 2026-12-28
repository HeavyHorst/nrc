# Capture submission, kernel retirement and dispatch separately

Use local stream pairs with a two-entry provided-buffer ring. Stage one
submission at a time except for the outstanding read and its cancellation.
Observe actual CQE results after enqueue. Dispatch one real callback at a
time and sample pool leases, both queues, SQEs, retry and ring counters.
Check the payload and completion identity independently of the counters.
For `cancel`, copy `op.cancelled` inside `cancel_recv_provided` after the
assignment, before the target can retire. Record the copy with the submission
counts. The one-shot handle is no longer valid after cancellation.
At `callback`, compare the popped completion's `picked` ID with the user
data ID. Record `retry` at ENOBUFS re-enqueue after checking the new SQE's
user data against that completion. For `retire`, copy `cancel_pending`
before releasing the target and sample leases on return from the cancel
handler. Neither event is inferred from a missing callback.
Do not synthesize errors or change the production retry policy.
