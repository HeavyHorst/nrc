# How the fixture holds both buffers

The runner copies the duplex recorder into an isolated Linux `nbio` build.
The first two sockets each supply a byte. The owner harvests their CQEs but
does not run callbacks. Both selected buffers now sit in `buffered_recvs`.
A readable third socket gets a real `ENOBUFS` CQE. For a second exhaustion,
a fourth socket claims the first returned buffer before the retry runs.

Stream 0 records CQEs at enqueue. `first` and `second` identify buffer 0
and 1. `ack` means the kernel accepted the cancel, `late` means `ENOENT`.
Stream 1 records submissions. Stream 2 records `callback` at user entry,
then `success` or `error` after dispatch returns. At entry the queue head is
already popped and a selected buffer is consumed but not recycled. The probe
checks the original completion pointer, socket-specific byte and selected
slice address. Neither `retry` nor `retire` invokes user code. Replay checks
the pending SQE and retry counter separately.

All streams belong to one owner. The model also permits dispatch before the
cancel CQE arrives and both CQE orders for the pending read. It assumes
successful submission and eventual completion, not an unlimited supply of
competing reads. It excludes SQ overflow, aggregate reads and socket close.

The separate socket replay measures `recv_provided` through CQE selection
against a peer thread's write. The writer starts timing only after the owner
submits the read. The selected byte is recorded in the callback without
extending the interval. This is read 5 (byte 45), except in `cancel_error`,
where read 5 must see the original unread byte and the peer supplies read 1
(byte 41) instead. The replay checks overlap and write-before-read semantics,
not a race between the peer and cancellation. See the duplex harness for
the shared clock, row format and controls.
