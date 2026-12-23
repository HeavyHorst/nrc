# Observe one owner at the queue and callback boundaries

Capture the kernel bid at enqueue, the slice identity inside the callback,
its return, and the bid in the published descriptor. Record consecutive
send callbacks as a run, checking every callback against CQ retirement order
before coalescing. Sample both queue depths, pool leases, last class, ring
tail and counters at tick boundaries. Use separate receive, send and owner
logs with a common clock. They describe one thread, not three schedulers.

Top up both queues for 16 ticks. Then drain without new work. Check this
finite suffix in replay only. Explore both possible buffer selection orders
without assuming the kernel assigns buffer IDs in socket order.
