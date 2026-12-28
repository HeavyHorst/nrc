# Trace boundaries

Bracket `submit` including refusals, `await_completion`, `release_completion`
and `finish_submissions` on the worker. Copy job fields before returning the
pointer. Sample port and writer totals and the affected order after the call.
On attempts record the candidate cost, lane, boolean result and rejection enum.
Reset the worker's `charge` sample to zero before each attempt. Copy `job.charge`
just before the request push while the worker still owns the job. Check this
against `Charge(j)` on acceptance and zero on refusal, independently of the
candidate cost in `counter`.
The shared event's `autocommit` bit records the worker port's atomic `closed`
flag, not transaction state. Receipt reads the selected job's `lane`,
`sequence` and `order.received` (`counter`); a nonterminal chunk leaves
the frontier one behind. `publish.own_slots` measures the producer cursor
advance modulo the completion ring size, independent of concurrent pops.
Each publisher brackets the completion push, including spool refills. Check
the chunk flag on publication, receipt and return. After join, read the task
IDs through a separate connection. Reuse the executor search and temporal replay.
