# Trace boundaries

Bracket `submit` including refusals, `await_completion`, `release_completion`
and `finish_submissions` on the worker. Copy job fields before returning the
pointer. Sample port and writer totals and the affected order after the call.
On attempts record the candidate cost, lane, boolean result and rejection enum.
Each publisher brackets the completion push, including spool refills. Check
the chunk flag on publication, receipt and return. After join, read the task
IDs through a separate connection. Reuse the executor search and temporal replay.
