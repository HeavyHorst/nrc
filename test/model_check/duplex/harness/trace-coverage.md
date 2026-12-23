# Both buffers returned after the callbacks

The Linux fixture at `8f0e557` replenished both classes for 16 ticks per
case. The final ticks drained the queues without adding work.

| Limit | Receives / sends in 16 ticks | Additional ticks | Total buffer returns | Replay states | Cyclic states |
|---:|---:|---:|---:|---:|---:|
| 1 | 8 / 8 | 3 | 10 | 104 | 28 |
| 3 | 24 / 24 | 1 | 25 | 176 | 43 |
| 1,024 | 32 / 16,352 | 1 | 32 | 212 | 23 |

At the worker limit, each full tick started with two receives and 1,024
sends ready. It ran receive, send, receive, then 1,021 sends. Both buffers
returned to the ring and two sends remained. Each buffer made 16 trips.
All three traces finished with no outstanding operations or pool leases.

The cyclic model has no final drain. It keeps both queues supplied, allows
either free buffer to appear first, and requires only the combined next
step to make progress. It compresses the send-only suffix of each tick.
