# No executor violation in these six workloads

TLC exhausted 9,238 distinct states across the six configurations: 1,181 for
slots, 1,091 for bytes, 6,016 for connection count, 241 for connection bytes,
58 for stream pressure and 651 for borrowing. The only trace mismatch came
from the [model's FIFO assumption](changelog.md). These checks cover one port
and successful commands, not fairness or network backpressure.

Six changes to disposable model copies each produced a counterexample.
`BurstReasons` caught removing repeat slot headroom, rejecting an exact byte
fit and applying the writer slot cap to readers. `Limits` caught a fifth
connection job. `Balance` caught a missing byte refund. `Stream` caught a
terminal return on the first chunk. Separately, the replay search rejected a
wrong refusal class and a nonzero final slot count.
