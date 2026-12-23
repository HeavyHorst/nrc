Real coverage: 0/5 (0%) - below the 90% target

`python3 -B test/run_model_check.py --model lifecycle` recomputes simulation
coverage from accepted traces. `Init` and terminal stuttering are bookkeeping.
No step earns full real coverage: `test_model_close_barrier` reads actual pins,
handle retention and socket mapping, but also simulator queue counts and a
test callback record. Real coverage needs transport observations at the same
boundaries, not a queued synthetic partial send or error.

`Partial` selects success or error on the terminal send. `Begin` detaches
the socket. `Retire` runs the send and receive callbacks in either order.
`Close` retires the handle before `Reuse` installs a simulated replacement.
The hunt needs a failed send **before** receive retirement. The model's
`last`, `phase` and `failSend` track the schedule, not extra measurements.
