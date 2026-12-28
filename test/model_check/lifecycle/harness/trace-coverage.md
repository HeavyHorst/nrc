`python3 -B test/run_model_check.py --model lifecycle` runs a separate Linux
probe in the close-barrier fixture. It dispatches a short send CQE before
close, counts terminal callbacks for one send and one receive, and samples
pins, close submission, handle retention and socket mapping. A different
connection claims the freed TCP descriptor. The negative control reports
close submission while both operations are outstanding. Only the Linux
witness counts toward real coverage. `Init` and stuttering do not count.

`Partial` selects success or error on the terminal send. `Begin` detaches
the socket. `Retire` runs the send and receive callbacks in either order.
`Close` retires the handle before `Reuse` installs a simulated replacement.
The hunt needs a failed send **before** receive retirement. The model's
`last`, `phase` and `failSend` track the schedule, not extra measurements.
