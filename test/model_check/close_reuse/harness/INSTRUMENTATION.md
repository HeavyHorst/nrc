# What the three streams observe

The runner adds a driver to the existing Linux close-barrier test in a
disposable snapshot. It uses the fixture's TLSF heap, byte pool, two TCP
loopback pairs and isolated descriptor. The probe calls `schedule_next_recv`
and `connection_close` directly. Only the test controls when nbio harvests
CQEs and when it dispatches each callback.

The logs share one owner. Stream 0 records connection actions, stream 1
records submission and collection, and stream 2 records callback dispatch.
`physical` requires a successful kernel close and an `EBADF` observation
before the replacement claims the free number. `reclaim` runs the real old
close callback. No operation overwrites an occupied descriptor.

| Probe fields | Meaning |
|---|---|
| `job`, `found`, `accepted` | Old pin count, old context resolves, FD is open |
| `more`, `write` | Active lookup exists, active handle differs from the old one |
| `writers`, `own_slots` | Active sockets and retained connection allocations |
| `failed`, `autocommit` | Old connection is closing or has submitted close |
| `own_writes`, `writer_bytes` | Receive handle present, logical cleanup recorded |
| `credits`, `frames`, `own_bytes` | nbio leases, queued SQEs, operations in kernel |
| `bytes`, `counter`, `sequence` | Accumulated input bytes, buffers consumed and produced |
| `rows_before`, `rows_after`, `ids_after` | Buffered and ordinary callback depths, replacement pins |

The fixture also checks callback context, payload, active-set membership,
replacement identity and distinct bytes in both directions. It does not
use a second WebSocket handshake or replay an old callback artificially.

The separate socket replay checks an independent peer reading the old TCP
stream until EOF. It must overlap `connection_close` itself, not the later
CQE harvest or descriptor reuse. The owner records its remaining pin count
on return (two, or three with the extra pin). The peer must observe EOF
without receiving data. The model orders detach before EOF. See the duplex
harness for the shared clock, row format and controls.
