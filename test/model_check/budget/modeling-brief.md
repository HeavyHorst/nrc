# Can a saturated worker cross its 64-result budget?

Exercise the production admission limits and the unmodified drain loop. Fill
both lanes before the executors run. Reject an extra write and an extra read
on an independent handle. Refill from callbacks so a single wave can reach
64 despite admission charging each outstanding result until release.

Compare 63, 64, 65 and 129 callbacks. Check the last callback in each wave,
the queue and merge-list tails, readability after rearming and final credits.
Assume successful SQLite operations, independent keys and fair scheduling.
The fixture controls publication boundaries; the rearm model covers races
inside a notification. Neither model predicts wall-clock throughput.
