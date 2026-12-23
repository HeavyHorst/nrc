# Validation history

The finite exploration initially used the lane number to compute every
replacement ID. TLC found a loop at IDs 3 and 4 when the workload grew past
one replacement. The finite run now uses the same refill transition as trace
replay and checks the terminal IDs. Only the cyclic run reuses lane identities.

The gated trace requires drain counts 0, 1 and 2, so a missing pause cannot
silently turn it into a second ungated run. Both traces replayed in full
before the final explorations.
