# Can a lost reply duplicate a note?

Use the actual WebSocket server, one empty workspace and a single note. Kill
the server at SQL COMMIT entry or after a successful return but before the
executor can publish. Restart and send the same write with a new correlation.
Compare recovered and final SQLite rows with the reply, including its type
and entity ID. Repeat the second cut without an operation ID as a control.

The note search also allows a second lost reply. A second model follows
nine distinct keys through one workspace. Start with a four-operation batch,
create a comment and edge, remove the edge, edit and delete the comment,
then edit, move and delete the task. Kill the process after each commit.
Retry the original comment once more after both it and its parent are gone.
Explore retries of any earlier key between the fixed first submissions.

These bounds cover process death, not power loss, multiple simultaneous
writers or transport delivery guarantees. The Go tests check conflicts,
attachments, subscribers and principal isolation outside the model.
