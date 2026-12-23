# Validation history

The first four searches found complete replay witnesses. TLC rejected an
ambiguous conjunction in the read-before-write invariant. Parenthesizing it
allowed all four explorations to finish.

The second fixture revision pinned the reader snapshot with a query on each
side of the first group decision. The trace adapter now preserves full keys as
decimal strings. All four temporal checks and explorations passed together.
Replacing the new generation with the old one and corrupting the final credit
count each prevented a complete replay.
