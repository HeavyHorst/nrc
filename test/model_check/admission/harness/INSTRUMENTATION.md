# Recording admission decisions

Run `python3 -B test/run_executor_model.py --model admission --output /tmp/nrc-admission-check`
from the repository root with a fresh output directory. The runner copies this
fixture and the [shared probe](../../sqlite_executor/harness/probe.odin) into
the temporary `workspace_db` package. The executor probes sample the request
handoff and both completion pushes. The fixture observes the worker calls.

The three logs per case contain writer, reader and worker events, respectively.
For `attempt`, `status` holds the rejection enum and `counter` holds the full
candidate charge. `charge` records `job.charge` before an accepted handoff;
zero denotes no handoff observed.
For `check`, `counter` holds the task mask (bit zero is ID 1).
The worker reads the order map after each call, so the last release sees zero
even if the executor has already removed the order. See the [event boundaries](../spec/instrumentation-spec.md).

Repeat all six bursts with a rendezvous before `put_task` for job 1 and
`submit` for job 2. Time the calls after the rendezvous. For attempts use
`point_stop` at submit return, before sampling the balances. Replay the
whole burst including refusals. Adding a credit to attempt 2 must fail.
Require overlap for both an accepted and a refused attempt. Baseline attempts
still end after the balance sample.
