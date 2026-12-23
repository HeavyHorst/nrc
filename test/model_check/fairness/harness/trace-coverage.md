# Both port positions get a turn

The four real runs execute 112 commands. Each has six reads on independent
keys across two ports. The table omits visits that dispatch no command.
Numbers in parentheses count writes per visit. A and B are ports in scan order.

| Workload | Writer dispatches | Committed writes |
|---|---|---:|
| Group first | A(32), B(1), A(1), B(1), B(1) | 36 |
| Group last | A(1), B(32), A(1), B(1), A(1) | 36 |
| Stream first | A opens, B runs three singles, B runs three more, A resumes | 8 |
| Stream last | A runs once, B opens, A runs twice, A runs three more, B resumes | 8 |

The driver returns the first chunk after both reader queues and the peer's
initial writes drain. It holds the last chunk until the peer completes three
new writes. The queued writer uses a different ordering key from the stream.
The writer executes it on the visit that processes the terminal return.
