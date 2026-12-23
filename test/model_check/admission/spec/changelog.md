# A blocked read can yield to another key

The first connection-byte trace stopped matching after six attempts. Read 4
published before read 3, which depended on writer 1. `take_lane_job` scans past
blocked orders. The first model had imposed FIFO across the entire read lane.

The revised model keeps publication order within a key and lane and receipt
order within a key. It abstracts away readiness across keys. The original
trace now replays to completion. The `Stream` invariant also checks the retry
results independently of the model's charge counters.
