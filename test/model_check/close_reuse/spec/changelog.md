# Validation controls

The matcher rejected five altered observations: an extra parser call, a
closed descriptor at detach, the wrong pin count, a lost replacement mapping
and an outstanding completion at the final check.

Four disposable model changes produced counterexamples. Submitting close
with a retained extra pin violated `Barrier`. Unconditionally clearing the
FD mapping, processing the late byte or skipping buffer return each violated
`Isolation`.
