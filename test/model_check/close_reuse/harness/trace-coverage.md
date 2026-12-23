# The replacement stayed active through old callbacks

The four Linux runs at `8f0e557` used the same FD number for two different
TCP connections. Each replacement exchanged bytes in both directions after
the old callbacks finished. No old receive entered the WebSocket parser.

| Case | Old receive | When the FD was reused | Replay states | TLC states |
|---|---|---|---:|---:|
| Late data | One byte | Before cancel and close callbacks | 11 | 14 |
| Pending read | Terminal error | After cancel, before close callback | 10 | 14 |
| Extra pin | One byte | After close callback | 12 | 18 |
| Shutdown | One byte | Before cancel and close callbacks | 11 | 14 |

In the late-data and shutdown runs, the old handle still held one pin at
reuse. The worker retained two allocations but only one active connection.
The cancel callback reduced the nbio lease count from three to one. The
close callback released the final lease and only the old handle.

With the extra pin, nbio reached zero leases while NRC still held two pins.
Only releasing the extra pin submitted close. That trace checks the opposite
ordering: reclamation before replacement.
