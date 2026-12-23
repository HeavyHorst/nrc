# Validation controls

`CallbackCount` checks each request's invocation count independently of its
terminal result and lease status. `Duplicate.cfg` runs `MC.tla` with a second
invocation on the same selected buffer before release. It violates the count
without changing the payload, result, queue or lease. The matcher also requires
one `callback` before each `success` or `error` from the same owner and job.

All five complete witnesses passed temporal replay. Six altered traces
failed to match: missing retry SQE, early target release, success replaced
with an error, wrong pool balance after cancel dispatch, wrong retry count
and a remaining lease at the end.

Four disposable model changes violated `Ownership`: release before cancel
retirement, omit the deferred release, retry after cancellation, or return
the wrong buffer. Requiring an error even after a successful read violated
`Result` in the cancel-data case.
