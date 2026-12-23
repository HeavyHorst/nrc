# The previous send ran on the next tick

Each Linux trace at `8f0e557` dispatched 16 full waves of 1,024 callbacks
without entering `ppoll`. A final tick delivered the remaining send. Each
run used 16,384 sends and one provided-buffer receive.

| Publication schedule after the initial 63 | SQLite results | Replay states | Cyclic states |
|---|---:|---:|---:|
| Alternate pre-tick and post-tick service | 78 | 257 | 260 |
| Supply both drains each turn | 93 | 317 | 256 |

Both witnesses consumed every event and ended with zero credits. On every
saturated tick one send remained, and none belonged to a previous turn.
With a disposable last-in-first-out worker, one old send remained at every
tick from 2 through 16. The matcher rejected both altered runs.
