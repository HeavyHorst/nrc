"""Proxy publication cut followed by a rollback and a second receipt cut."""


def contract():
    expected = {(cut, peer) for cut in (1, 2, 3) for peer in (1, 2)}
    fields = ('temp active grant initialSaved saved1 posts1 receipt1 quarantine1 '
              'visible replacementPosts savedOnRefusal refusals saved2 locks remaining quarantine2 receipt2 blocked posts replay receipts pending blob')
    invariants = 'Journal Boundary Exclusion Live Once Restored Replay Confirmed Cleared Republished'
    mutations = [('Journal', '!.saved=1', '!.saved=0'),
                 ('Boundary', '!.locks=@+1, !.staged=0', '!.locks=@+1, !.staged=1'),
                 ('Exclusion', '!.pc=5, !.locks=@+1', '!.pc=5, !.locks=@'),
                 ('Live', 'IF s.receipt=0 THEN 0 ELSE @', '0'),
                 ('Once', '!.writes=@+(1-s.receipt)', '!.writes=@+1'),
                 ('Restored', r's.blob=0 /\ s.blocked=1', 's.blob=0'),
                 ('Replay', '!.replay=s.receipt', '!.replay=0'),
                 ('Cleared', '!.synced=IF s.receipt=0 THEN FALSE ELSE @', '!.synced=@'),
                 ('Republished', '!.posts=@+1, !.synced=TRUE', '!.posts=@+1'),
                 ('Confirmed', '!.pc=2, !.staged=1, !.synced=TRUE', '!.pc=2, !.staged=1, !.synced=FALSE')]
    return expected, fields, invariants, mutations
