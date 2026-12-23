# A held stream delays only its own writer port

TLC checked 7,686 distinct states: 1,703 in each group configuration and
2,117 and 2,163 in the stream configurations. A continuously ready queue
waited for at most one competing dispatch on its lane. One dispatch can
include 32 writes. This says nothing about wall time or equal throughput.

The stronger claim that every admitted writer eventually runs is false in
this model. With the worker holding the last chunk, the other port can drain
and refill indefinitely while the local writer waits. The executor deliberately
preserves broadcast order. The [real runs](../harness/trace-coverage.md)
exercise a finite wait and recovery. They do not show that NRC ever loses a
return. No executor defect was confirmed.

Disposable controls caught an oversized group (`Quantum`), an extra turn
(`Bound`), early dispatch during streaming (`Hold`) and a lost return
(`Returns`). Applying the spool block to both writer ports broke `Bound` and,
checked separately, `Progress`. Removing reader scheduling fairness also
broke `Progress`. The search rejected three altered traces: a 33-command
visit, a cleared spool after the first return and a residual credit.
