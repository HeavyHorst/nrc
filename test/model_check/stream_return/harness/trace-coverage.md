# All 18 chunks came back

The table counts frames queued before each fixture handle disappeared. The
subscriber also submitted a second write, except in the last case. That write
committed after spool disposal in all five runs.

| Intervention | Requester frames | Subscriber frames | Returns consumed |
|---|---:|---:|---:|
| Live until drain | 3 | 3 | 3 |
| Initiator gone before receipt | 0 | 3 | 3 |
| Initiator gone after chunk one | 1 | 3 | 3 |
| Stop submissions with both handles live | 0 | 3 | 3 |
| Remove both handles after chunk one, drain in shutdown | 1 | 1 | 3 |
| Delay final pop until after detach | 3 | 3 | 3 |

`stop_live` calls `worker_db_begin_shutdown` before pumping the worker. The
callback receives nil even though both handles still exist. `shutdown_mid`
instead leaves the remaining work to `_server_thread_shutdown`. No client
remains for the last two chunks. Both callbacks still run and return the data.

In `detach_first` the worker releases its last credit and detaches before the
writer consumes the return. The writer then disposes the spool and exits. The
coordinator joins both threads before destroying the executor.
