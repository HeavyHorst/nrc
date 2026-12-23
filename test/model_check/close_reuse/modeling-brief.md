# Can the next TCP connection use the FD before close dispatch?

Follow an armed NRC WebSocket receive through logical close, cancellation,
the last I/O pin, physical close and handle reclamation. Compare a pending
receive with a queued successful read. Reuse the FD both before and after
the old close callback and check the new mapping and bidirectional traffic.

Use isolated Linux loopback pairs, one worker and one replacement. Include
shutdown and an extra retained pin. Exclude failed close and failed SQ submission.
