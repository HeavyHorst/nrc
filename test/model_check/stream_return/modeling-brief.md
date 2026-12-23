# Who returns the final chunk?

The fairness model allowed a worker to retain the last chunk forever. Replace
that environment choice with the real worker drain, callback and release path.
Does a three-chunk mutation release the writer port after the initiator leaves
or the worker stops accepting requests? Can the worker detach before the
executor consumes the final return? Check worker and executor ownership
separately, including an independent queued writer on another connection.

Use Category B intervals on the worker, writer and reader. Run a live control,
disconnect before delivery or after chunk one, stop with both handles live,
enter the shutdown loop after one chunk, and hold the executor until detach
with a single stream. Explore other legal disconnect and stop points in TLC.

Assume runnable owners take steps, calls finish, and the fixture eventually
requests graceful shutdown. Do not assume any particular chunk is returned.
One worker, one shard, successful I/O, finite output. Check queue insertion,
not delivery over TCP. Exclude crashes, failed spools, lost wakes and an
unbounded backlog. The test uses fixture handles, not live client sockets.
