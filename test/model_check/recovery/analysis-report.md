# The cancellation flag precedes retry accounting

`dispatch_cqe` places selected buffers in `buffered_recvs` and errors and
cancel acknowledgements in `completed`. `run_completed_callbacks` alternates
the two queues. A queued buffer still belongs to its receive until dispatch.

`recv_provided_callback` checks `cancelled` on negative results before the
`ENOBUFS` branch. Only the latter increments the counter and queues the same
completion again. A positive result follows the data path even if cancel
was requested after selection. The original `cancel_recv_provided` comment
at `8f0e557` promised a terminal error even in that case.

`recv_provided_release` sets `terminal_done` and waits for `cancel_pending`
to clear. `recv_cancel_callback` clears the flag and releases the target if
it already finished. An acknowledgement alone cannot deliver user data.
