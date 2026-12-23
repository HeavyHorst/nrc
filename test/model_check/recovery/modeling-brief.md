# Does a receive survive buffer pressure and finish exactly once?

Hold both provided buffers in the callback queue. Submit a third readable
stream, then compare retry, a second exhaustion, cancellation before error
dispatch, cancellation after retry success, and a pending kernel receive.
Require a fresh receive on the same socket after every case.

Separate the user callback from retirement of the receive and cancel objects.
Check both completion orders and buffer ownership. Do not assume a cancel
request can undo a successful kernel read.
