# When the descriptor became readable

| Case | Observation on Linux | Distinct TLC states |
|---|---|---:|
| coalesced | The reader skipped its write between drain and clear. The worker saw both queues and wrote once. | 235 |
| late | Both publishers started after the empty scan. Poll returned readable. | 25 |
| delayed_write | The reader saw pending set. Poll stayed quiet until the writer resumed. | 13 |
| merge_ready | Both queues were empty. The remaining reader result triggered a worker write. | 25 |
| merge_blocked | The second result alone caused no wake. Its predecessor woke the worker. | 16 |
| close_during_drain | The close shared the request signal. The writer saw closure and rescanned. | 222 |
| request_before_poll | The empty scan preceded the final request. Poll returned readable. | 27 |
| request_during_scan | The writer observed an open port and then found the final request without polling. | 53 |

`coalesced` and `close_during_drain` explore all interleavings of their
respective one-pass models. The other configurations restrict the starting
conditions or use a partial receive. Their state spaces overlap.
