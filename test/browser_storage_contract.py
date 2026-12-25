"""Browser journal recovery across offline GC and a same-content CLI upload."""


def contract():
    expected = {(cut, peer) for cut in (1, 2, 3) for peer in (1, 2, 3) if (cut, peer) != (3, 3)}
    fields = ('initialFiles initialEdges initialPending activeAfterGC quarantineCopies '
              'missingRefusals fileSyncRefusals directorySyncRefusals beforeCreate beforeLink browserCreateSends '
              'browserLinkSends finalFiles finalEdges finalAttachments finalPending downloadOK restored')
    invariants = 'SweepSafe Journal Refusals Confirmed Gates Order Sends Once OneEdge Reconciled Complete Restored'
    mutations = [('SweepSafe', 'IF s.attachments=0 THEN 0 ELSE @', '0'),
                 ('Journal', '!.missing=1', '!.missing=1, !.pending=0'),
                 ('Refusals', '!.dirFail=1', '!.dirFail=0'),
                 ('Confirmed', '!.heads=@ \\cup {t}, !.synced=TRUE', '!.heads=@ \\cup {t}'),
                 ('Gates', 's.linking=Tabs /\\ t', 's.linking#{} /\\ t'),
                 ('Order', 's.replies={} \\/ s.done=Tabs', 's.replies={} \\/ s.replies=Tabs'),
                 ('Sends', '!.creates=@+1', '!.creates=@'),
                 ('Once', '!.files=@+(1-s.created)', '!.files=@+1'),
                 ('OneEdge', '!.edges=@+(1-s.linked)', '!.edges=@+1'),
                 ('Reconciled', 'IF s.edges>0', 'IF FALSE'),
                 ('Complete', '!.files=@+1, !.attachments=@+1', '!.files=@, !.attachments=@'),
                 ('Restored', '!.blob=s.quarantine', '!.blob=0')]
    return expected, fields, invariants, mutations
