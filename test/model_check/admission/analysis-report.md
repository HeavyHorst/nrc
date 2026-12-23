# Admission is worker-owned

At 8f0e557, `workspace_db/executor_linux.odin:269-319` chooses a refusal class
before copying anything. For a nonzero key the connection slot test precedes
the shared slot test. Writer limits precede repeat headroom. For byte limits
the smallest remaining allowance wins, with ties going to the connection.
`fd4fe15` added admission diagnostics to the executor introduced in `6d7a5f0`.
The admission issue search returned no matches.

Lines 320-337 reserve the copied workspace and body, fixed structures and maximum
output for these commands. The fixture sets the output limit so that the whole
charge is exactly 1 or 4 MiB before adding an optional one-byte body. Lines
404-432 charge once before publication. Lines 436-480 separate receipt from
terminal release. Lines 675-695 let the writer publish the next chunk only after
the previous return. The model collapses execution into publication and allows
either lane to deliver first. Empty scans and wakeups have no accounting effect.
