# Trace validation

The worker iterates actual list entries. An empty list produces no scan
event, so the model goes straight to the writer queue in those cases.
The harness records the list eligibility predicate and `POLLIN` separately.
The late case releases both publishers without waiting for either to finish.
All eight witnesses reached the final check.
