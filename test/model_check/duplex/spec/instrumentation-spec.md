# Observe one owner at the queue and callback boundaries

Capture the kernel bid at enqueue, the slice identity inside the callback,
its return, and the bid in the published descriptor. Count actual send CQ
pushes during refill. Record every send callback against CQ retirement order.
`begin` samples the dispatch loop's `n`; `left` uses `n` minus the current
one-based iteration. `end` samples the return to `flush`. Before replay,
check each send's budget, queue depths, pool leases, last class and ring
counters, then fold adjacent sends using the final sample and run length.
Use separate receive, send and owner
logs with a common clock. They describe one thread, not three schedulers.

Top up both queues for 16 ticks. Then drain without new work. Check this
finite suffix in replay only. Explore both possible buffer selection orders
without assuming the kernel assigns buffer IDs in socket order.
