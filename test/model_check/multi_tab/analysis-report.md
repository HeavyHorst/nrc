# Where the traces meet the implementation

`client/db-retry.js` used to accept an absent prior value even for an old
retry. The two-tab probe reproduced a confirmed comment returning to storage.
A stale File dialog could send another create. The server receipt prevented a
second row, but the browser still issued the request. The journal now compares
the expected value and updates it inside a per-key Web Lock. The lock ends
before the socket send, so a second tab can still reach the executor first.

`Comments.Write` covers admission to that slot. `Store` models an insert or
the receipt response, `Ack` handles the delayed callback from `detail-ui.js`.
`comments.mjs` records event, scoped draft, two independent row counts and
login/workspace matches, tab and logical operation. It checks each operation
key on the actual packet.
Events 140 and 186 come from the reply; 2 and 8 read a retry, 3/5 and 9/10
deliver replies, 4 tries a stale save, and 6/7 sample the two foreign scopes.
The two concurrent replies after restart are sampled in tab order, not timed.
The model compares the scoped lookup with the original namespace. The browser
also changes the full login while keeping the same socket nickname.

`Contest.Save` compares each tab's expected predecessor while it holds the
lock. Both composers first compete for an empty slot, then for the same
saved comment after reopening. The probe records the winning submission and
losing draft, checks sent frames and reads the comments back from NRC. Tab
numbers identify accepted saves, and 10 plus the tab identifies a refusal.

`Files.Check` follows `files.js` through the scoped edge read. `Send`, `Link`
and `Deliver` separate sending, storing and observing each reply. The probe
records the POST (1), resume click (3), requests (30/40), and correlated
responses (140/150/186), each offset by 1000 times the tab number.
The final vector records stale case, upload count,
create count and distinct keys, link count and distinct keys, File and edge
counts, and initial and final journal sizes. Browser assertions check exact
keys and endpoints. TLC can interleave unobserved actions between samples.

`run_multi_tab.py` requires complete replay witnesses and rejects a lost
retry, missing confirmation, wrong tab on either protocol path and extra
stale File create. It checks the late-ACK and simultaneous-link premises
separately. Mutations cover unconditional removal, resurrection, duplicate
writes, both namespace dimensions, unguarded replacement, stale resume
and a different link key per tab. The client
control restores the old empty-slot behavior in a disposable checkout.
