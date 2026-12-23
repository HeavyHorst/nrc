# Validation history

The worker trace distinguishes the pre-tick and post-tick drains. The poll
probe captures all three descriptors before nbio reads either counter. The
ring-first exploration also permits SQLite publication between the kernel
poll and tick return. The physical descriptor can become readable again in
that interval, so the drain property checks the poll transition itself.

Negative traces change one observation at a time: a retained database wake,
a missing connection wake, a missing receive, a missing pre-tick rearm,
a dropped send backlog or a nonzero final credit count.
