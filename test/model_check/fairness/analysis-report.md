# The scheduling unit is one visit

At 8f0e557, `workspace_db/executor_linux.odin:671-717` scans ports in array
order on each lane. A visit pops at most one return before dispatch. A writer
with a live spool skips dispatch on its own port. Processing the final return
can unblock a job in that same visit. `:885-929` gathers one group from that
port only. `:792-793` limits it to 32 jobs and 100 MiB. The harness uses small
jobs, one shard and independent keys for the two lanes. `:718-741` covers idle
polling, which the progress assumption abstracts away.

`docs/DEVELOPMENT.md:1234-1251,1281-1284,1330-1337` distinguishes lane delays,
admission headroom and the writer hold. The slow-port test at
`workspace_db/executor_linux_test.odin:1090-1135` drains a second port while
the first retains completions. It does not count dispatches under contention.
Commit `6d7a5f0` introduced the bounded sweep and stream handling. The issue
search for fairness or starvation returned no matches.
