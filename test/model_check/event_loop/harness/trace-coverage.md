# SQLite progressed with and without ppoll

Each trace started with 48 writes and 15 reads admitted on one port. The
gates control when the lanes can publish. Counts below come from the Linux
worker turn at `8f0e557`.

| Case | What woke the worker | SQLite callbacks before / after tick | TLC states |
|---|---|---|---:|
| db_poll | SQLite eventfd alone | 0 / 63 | 180 |
| all_ready | Ring and both eventfds in the same poll | 0 / 63 | 180 |
| ring_first | Ring alone, then SQLite published after tick return | 0 / 63 | 227 |
| pre_tail | The first drain rearmed SQLite for its last result | 64 / 1 | 801 |
| io_backlog | Two callback waves, neither entered ppoll | 0 / 64, then 64 / 1 | 20,700 |

In `all_ready` the tick consumed both external signals and dispatched the
receive. All 63 SQLite credits remained until the post-tick drain. In
`io_backlog` the first tick dispatched the receive and 1,023 sends. The
SQLite eventfd was still readable. The worker processed 64 SQLite results
before the turn ended, then another 64 before the last send callback. One
SQLite result remained for the final drain. Both balances reached zero.
