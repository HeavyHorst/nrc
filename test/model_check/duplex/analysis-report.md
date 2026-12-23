# Selection precedes accounting

`dispatch_cqe` queues a receive with `IORING_CQE_F_BUFFER` in `buffered_recvs`.
The kernel has already selected the buffer, but `consumed` changes only in
`recv_provided_callback`. A balance based on `produced - consumed` alone
therefore misses queued leases.

`run_completed_callbacks` snapshots the combined length, applies the limit
and remembers the last class across ticks. With both queues ready it takes
a receive unless the previous callback was a receive. With just one class
left it takes that class. `worker_wait_io` requests one wave per tick.

The successful non-aggregate path calls the application with the selected
slice. `_pbuf_ring_recycle` writes the descriptor at the masked tail, publishes
the tail and increments `produced`. The callback must finish before that
publication. Check the descriptor and the next use as well as both counters.
