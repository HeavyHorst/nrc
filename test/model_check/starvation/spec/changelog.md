# Why the model tracks earlier waves

A constant backlog of one does not tell us which send is waiting. Keep a
flag per send for the whole run and check the remaining old sends separately
from the queue length. Replay also rejects a missing SQLite wake on the
last saturated tick and a nonzero final credit count.

The cyclic model starts with the same empty pre-drain as the fixture. After
that, mode 0 allows 0 to 63 publications per interval, and mode 1 requires
1 to 63. The alternating trace is one possible mode 0 schedule. Only replay
stops replenishing the socket queue after turn 16.
