# Validation history

The first seven replays matched at the end of each savepoint. That observation
alone could not distinguish rollback from a handler that never wrote a row.
The second round added the prepared row and frame, checked writer-visible IDs
on both sides of cleanup and added a wrong-ID control. The worker now drains
after all submissions, as in the fixture, so its ordering key stays live.

All seven temporal replays and bounded explorations passed together. Both
altered traces failed to match. The original four executor replays and models
also passed with the shared trace wrapper.
