# Recording admission decisions

Run `python3 -B test/run_executor_model.py --model admission --output /tmp/nrc-admission-check`
from the repository root with a fresh output directory. The runner copies this
fixture and the [shared probe](../../sqlite_executor/harness/probe.odin) into
the temporary `workspace_db` package. Only the two completion pushes need
instrumentation inside the executor. The fixture observes the worker calls.

The three logs per case contain writer, reader and worker events, respectively.
For `attempt`, `status` holds the rejection enum and `counter` holds the full
candidate charge. For `check`, `counter` holds the task mask (bit zero is ID 1).
The worker reads the order map after each call, so the last release sees zero
even if the executor has already removed the order. See the [event boundaries](../spec/instrumentation-spec.md).
