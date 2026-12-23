# Three lifetimes overlap

`schedule_next_recv` pins the handle. `connection_close` reserves a close
pin and a setup pin, cancels the receive, detaches the socket and shuts it
down. Its deferred unpin ends setup. `on_recv_websocket_fixed` clears the
one-shot handle, skips data processing in `.Closing` and always unpins.
The error path calls the idempotent close again.

`connection_try_submit_close` waits for just the reserved pin. The cancel
acknowledgement protects an nbio completion, not a separate NRC pin.
After kernel close the number can identify a new socket while the old
handle still resolves. `on_connection_close_complete` must reclaim the old
allocation without detaching the new one. Both `connection_detach_socket`
and `connection_remove` compare handles before changing the FD index.
