# A late successful receive did not reach the parser

In the [Linux traces](../harness/trace-coverage.md), NRC detached the old
connection before physical close. A successful receive still ran, returned
its buffer and released its pin. When the descriptor number was already in
use again, the old close callback left the replacement mapped and active.

TLC varied the order of the pending read and cancel acknowledgement, the
extra pin release, and reuse relative to reclamation. The model requires
eventual progress of the combined next step. It covers one replacement,
successful close and a single worker. Shutdown means the `shutdown = true`
connection path, not teardown of the entire server. No runtime change was
needed for these cases.
