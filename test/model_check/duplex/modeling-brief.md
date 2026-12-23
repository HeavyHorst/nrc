# Can both callback classes progress with only two receive buffers?

Keep sends and provided-buffer receives ready together. Check whether the
worker returns each selected buffer exactly once, after its callback returns,
and whether either class can wait forever. Compare limits of 1, 3 and the
worker's 1,024. Refill between ticks and check cycles without a cleanup tick.

Use successful single-shot receives on two Linux stream pairs. Exclude
cancellation, partial aggregate reads, error completions and kernel latency.
