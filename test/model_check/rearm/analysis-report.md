# Queue ownership and signal ownership end at different times

`workspace_db/executor_linux.odin:714-716` publishes the completion before
calling `wake_signal`. A previous wake lets `receive` take that result while
the producer still owes its exchange or write. The next request can already
be in flight, but that lane cannot publish it until its old signal finishes.

`receive` at lines 435-454 drains the writer queue and then the reader queue
into a persistent list. The two empty observations can straddle a push.
Model each pop separately. With independent keys, the first list entry wins.
`worker_db.odin:103-149` rearms even after a budget yield. Reduce the budget
from 64 to one so a single remaining entry exercises this path on every turn.

The drain and pending exchange at `executor_linux.odin:507-518` do not cancel
an earlier write. Carry both the counter and each publisher's program counter
between turns. A wake with no result can be legitimate; a permanently busy
descriptor after all writes finish cannot.
