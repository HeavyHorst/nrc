# Linux timeboxes

Reuse the event-loop snapshot and budget probes. Record both lane logs and
the worker log independently. Gate the first 48 writes and 15 reads until
the first pre-drain returns. Submit subsequent jobs singly before a drain
or between pre-drain and tick. Wait for publication before advancing.

Give every send a distinct flag until teardown. Record missing callbacks
from all earlier waves at tick return, total sends, receives, outstanding I/O and fd
readiness. Reject any ppoll. Drain the last send without refilling only in
the finite replay. Never use this cleanup turn as a liveness assumption.
