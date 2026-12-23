# A late cancel can still deliver data

The `cancel_recv_provided` comment at `8f0e557` promised a terminal error.
The [cancel-data trace](../harness/trace-coverage.md) contradicts that promise.
After `ENOBUFS`, the retry read the byte and queued the selected buffer.
The kernel returned `ENOENT` for the subsequent cancel. The receive callback
delivered the byte exactly once, then returned the buffer.

The API comment now describes this race. Runtime behavior is unchanged.
Treating every late cancel as an error would discard an already-read byte.
No retry after cancellation, duplicate callback or outstanding lease remained
in the five workloads. The model does not establish eventual recovery while
other reads reclaim every available buffer indefinitely.
