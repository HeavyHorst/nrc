# Measure each visit, including skips

Gate each executor before its first sweep. The driver submits the initial
batch before opening the gates. Start an interval before the return pop;
end it on leaving the port, including `continue` paths. Record lane, port,
handler calls, first request ID, return kind and remaining spools. Stop each
lane log after its last expected command. Empty visits before that point count.

Bracket both stream returns on the driver. After publishing the last chunk,
pause the writer between visits so it sees all three peer submissions at once.
Resume before waiting for peer results. End after join and check the worker
balances and committed IDs through an independent handle. Keep the raw clocks
per owner. Search overlapping intervals for a full witness, then replay it
with the shared temporal checker. Reject a bad group width, an early spool
clear and a residual credit.
