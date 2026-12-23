# Where order changes hands

At NRC 8f0e557, `workspace_db/executor_linux.odin:404-432` assigns sequence
numbers on the worker before publication. `:595-619` scans lane-local pending
jobs. The atomic `finished` store (`:572-575,713`) precedes completion publication,
so the other lane can already run. A spool delays the store until the lane takes
the terminal return (`:675-694`). The worker instead advances `received` at
terminal receive (`:436-455`) and refunds a slot at release (`:459-480`).

The model combines the pending list and request FIFO. A scan can miss a newly
ready predecessor while testing another key, so dispatch may select a later job
if the first was blocked when scanned. The harness times the whole scan.
On receive, the worker drains writers to an empty pop, then readers to an empty
pop, then scans the persistent merge list. A writer published after its empty
pop waits for the next call, even if it arrives before the reader drain ends.

History: 6d7a5f0 introduced lanes and spooling, fd4fe15 changed group timing,
1080c78 separated committed delivery failure from rollback, cf0891a added
deterministic coverage. The executor issue and PR searches returned no matching
reports. These commits motivate the scope, not claims of outstanding defects.
