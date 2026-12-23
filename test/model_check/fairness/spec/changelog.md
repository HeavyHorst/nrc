# Validation history

The first four traces validated the scan order and group split. Giving the
second writer a separate key isolated the port hold from per-key ordering.

Checking unconditional progress produced a cycle with a retained final chunk
and repeated peer refills. The stream fixtures now exercise a finite prefix
of that behavior before returning the chunk. A gate between visits makes the
three submissions one refill, as in the model. The trace also checks the
remaining credits after each return.
