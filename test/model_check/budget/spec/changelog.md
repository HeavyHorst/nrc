# Validation history

The production read reservation and byte charge rule out the older test's
65 outstanding reads. The fixture now starts at the reachable limit and uses
callback submissions to cross the budget. The 65-result trace postpones the
last submission until the last callback so the queue path has no list entry
to mask a missed wake.

The Category B search found a complete interleaving for each of the four
traces. All four witnesses replayed through the final balance check. Search
rejected a wrong wave count, a spurious wake, a missing writer queue entry,
a missing list entry and a nonzero final credit balance.
