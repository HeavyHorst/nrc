# Validation history

The first single-job replay exposed a model lookup for the absent second job.
The writer exit check now ranges over submitted jobs. The final probe separates
worker receipt from callback execution and brackets the actual spool free.

The matcher checks that the last pop follows detach in the gated run. Other
runs permit either order where the outstanding work allows it. All six full
replays and explorations passed with the final probes.
