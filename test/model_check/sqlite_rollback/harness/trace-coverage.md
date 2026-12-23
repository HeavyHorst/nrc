# Separate a live snapshot from overlapping API calls

| Case | First reader query | Writer error | Explicit rollback |
|---|---|---|---|
| commit_fk | Before COMMIT | Deferred foreign key | Yes |
| check_abort | Before rejected statement | CHECK | Yes |
| trigger_rollback | Before rejected statement | RAISE(ROLLBACK) | No |
| before_rollback | After failed COMMIT, before rollback | Deferred foreign key | Yes |
| race_commit_0 through 3 | Shared start before COMMIT and first reader step | Deferred foreign key | Yes |
| wal_write | Before cache flush | WAL xWrite (778) | Yes |
| wal_sync | Before COMMIT | WAL xSync (1034), COMMIT returns 10 | No |
| rollback_denied | Before COMMIT | Deferred foreign key (19) | Denied (23), close writer |

All eleven traces must replay completely. At least one of the four synchronized
starts must produce a positive-duration overlap between the failed COMMIT
and the first reader step. Count all cross-owner pairs in the generated
ledger. A pinned read transaction can span the entire recovery even if none
of its individual calls overlap a write. Do not count waiting as overlap.

Reach the open transaction between failed COMMIT and rollback in both the
recording and the independent search. Change the first and second reader
views separately. Reject false success, a committed failed insert, a lost
connection marker, premature key removal and a residual credit. The model and
Odin mutations independently omit the cleanup of failed output.

For the last three cases reject a missing fault hit, the wrong handle marker,
a changed worker status and a failed fresh-process check. These cases pin the
reader before injection. Only the four race cases target concurrent API calls.
