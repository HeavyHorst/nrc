# Can a second tab erase a newer retry or restore a confirmed one?

Two Chromium tabs share one localStorage namespace and use independent NRC
sockets. Check one task with two distinct comment IDs and one company with
one File and one link. Hold the first reply while the other tab retries.
After confirmation, try the stale key again. Deliver the old reply after a
new comment reaches SQLite. Reopen the same profile under a different login,
then the original login in a second workspace and in the first one. Both
original tabs retry the second comment before either consumes its reply.

The browser checks that both Web Lock requests actually queue for an empty
slot and only one succeeds. It also checks draft preservation and the account
and workspace presented by the fixture. A separate File run gates both sends
after empty edge reads, then reloads both tabs and compares persisted records.

TLC explores two tabs, at most two restarts and one outstanding comment per
tab. It assumes cooperative Web Locks, a stable login per connection, persistent
storage, receipt retention and no external deletes. It checks safety, not
progress or generic cache convergence. It does not model local edits, quota
failures, manual discard, mixed client versions or process kills. The browser
uses a disposable HTTP fixture for uploads. The proxy has separate tests.
