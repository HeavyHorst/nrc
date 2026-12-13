#!/usr/bin/env python3
"""Check targeted faults in a disposable snapshot of the working tree."""

import argparse
import difflib
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile

from campaign_report import campaign_report, pinned_hegel


ROOT = Path(__file__).resolve().parent.parent
# Exact anchors intentionally fail closed when implementation or diagnostics drift.
CREDIT = """if !job.result.command.more do job.order.received += 1
\t\t\treturn job, true
\t\t}
\t\tif job.lane == 0 do writer_blocked = true
\t\tprevious = job
\t}
\treturn nil, false
}

// Worker-only, exactly once after receive, including disconnected recipients.
// Do not retain any pointers into the completion after this call.
release_completion :: proc(port: ^Worker_Port, job: ^Completion) {
\tif !job.result.command.more {
\t\tport.in_flight -= 1"""
MUTATIONS = [
    dict(name="ack-before-fsync", file="websocket_handler.odin",
         old="item.message_record <= store.wal.durable_record_count",
         new="item.message_record <= store.wal.record_count",
         test="test_retained_group_commit_ack_history_duplicate_and_failure",
         failure="expected nrc_sim_client_frame_count(&ctx.sim, conn.sock) to be 0, got 2"),
    dict(name="stale-socket", file="connection.odin",
         old="connection_from_io_context :: proc(ctx: Connection_IO_Context) -> ^NRC_Connection {\n\tconn := connection_get_by_handle(ctx.handle)",
         new="connection_from_io_context :: proc(ctx: Connection_IO_Context) -> ^NRC_Connection {\n\tconn := connection_get(ctx.sock)",
         test="test_io_context_rejects_stale_handle_after_socket_reuse",
         failure="stale context must not resolve to the replacement"),
    dict(name="dm-access-bypass", file="dm_handlers.odin",
         old="\treturn is_participant && is_user_in_dm(ws, username, conv_id)",
         new="\treturn true",
         test="test_simulation_dm_non_member_cannot_subscribe_leave_or_send",
         failure="expected nrc_sim_client_frame_count(&ctx.sim, alice.sock) to be 0, got 1"),
    dict(name="workspace-fanout-bypass", file="broadcast.odin",
         old="broadcast_new_message_with_workspace :: proc(msg: pr.NewMessageEvent, sender_sock: net.TCP_Socket, ws: ^Workspace_State) {",
         new="broadcast_new_message_with_workspace :: proc(msg: pr.NewMessageEvent, sender_sock: net.TCP_Socket, ws: ^Workspace_State) {\n"
             "\tfor _, target in td.workspaces {\n"
             "\t\tmutation_broadcast_in_workspace(msg, sender_sock, target)\n\t}\n}\n\n"
             "mutation_broadcast_in_workspace :: proc(msg: pr.NewMessageEvent, sender_sock: net.TCP_Socket, ws: ^Workspace_State) {",
         test="test_simulation_send_sink_captures_message_fanout_with_workspace_isolation",
         failure="expected nrc_sim_client_frame_count(&ctx.sim, conn_c.sock) to be 0, got 1"),
    dict(name="sqlite-drop-disconnected-commit", file="worker_db.odin",
         old="if !pending.resync_started && !job.result.delivery_failed {",
         new="if (c != nil || job.request.operation != .Create_Task) && !pending.resync_started && !job.result.delivery_failed {",
         test="test_hegel_sqlite_commit_interleavings",
         failure="hegel native failure origin: missing, duplicate or stale creation"),
    dict(name="sqlite-publish-cancelled-suffix", file="runtime_simulation.odin",
         old="if value.job.result.command.more {\n\t\t\t\tpending.resync_started = true",
         new="if value.job.result.command.more {\n\t\t\t\tpending.resync_started = false",
         test="test_hegel_sqlite_stream_interleavings",
         failure="hegel native failure origin: missing stream frames or visible discarded suffix"),
    *[dict(name=f"sqlite-stale-portal-{role}", file="worker_db.odin",
           old=f"c.portal_account_{role} != job.request.portal_account_{role} ||",
           new="",
           test="test_hegel_sqlite_authorization_interleavings",
           failure="hegel native failure origin: SQLite authorization recipient mismatch")
      for role in ("admin", "bot")],
    dict(name="sqlite-early-credit", file="workspace_db/executor_linux.odin",
         old=CREDIT, new=CREDIT.removesuffix("\n\t\tport.in_flight -= 1").replace(
             "do job.order.received += 1", "{job.order.received += 1; port.in_flight -= 1}"),
         test="test_simulation_db_completion_order_and_discard",
         failure="expected port.in_flight to be 2, got 1"),
    dict(name="sqlite-double-callback", file="worker_db.odin",
         old="pending.callback(c, pending.correlation, job)",
         new="for _ in 0 ..< 2 do pending.callback(c, pending.correlation, job)",
         test="test_simulation_db_completion_order_and_discard",
         failure="expected worker_db_test_count to be 1, got 2"),
    dict(name="sqlite-internal-correlation", file="worker_db.odin",
         old="correlation      = correlation,", new="correlation      = u32(id),",
         test="test_simulation_db_completion_order_and_discard",
         failure="expected worker_db_test_results[0].correlation to be 73, got 1"),
    dict(name="broadcast-publisher-ref", file="subscriptions.odin",
         old="shared_frame_release(shared_buf)\n\n\treturn sent_count", new="return sent_count",
         test="test_send_shared_to_subscribers_releases_publisher_ref_with_stale_entries",
         failure="expected shared.ref_count to be 9, got 10"),
    dict(name="broadcast-before-fsync", file="websocket_handler.odin",
         old="!shard_independent && store != nil {",
         new="!shard_independent && store != nil && (lease.(Shared_Frame_Lease) or_else Shared_Frame_Lease{}).buffer == nil {",
         test="test_retained_group_commit_ack_history_duplicate_and_failure",
         failure="expected nrc_sim_client_frame_count(&ctx.sim, peer.sock) to be 0, got 1"),
    dict(name="sqlite-no-read-resync", file="worker_db.odin",
         old="if c != nil do worker_db_resync_client(connection_get_by_handle(pending.handle))", new="",
         test="test_worker_db_query_oom_resync_only_requester",
         failure="delivery failure left affected client open"),
    dict(name="sqlite-requester-only-write-resync", file="worker_db.odin",
         old="worker_db_resync_workspace(job.request.workspace)", new="worker_db_resync_client(c)",
         test="test_worker_db_spool_failure_resync",
         failure="delivery failure left affected client open"),
    dict(name="task-cursor-first-id", file="sqlite_task_reads.odin",
         old="page.next_cursor_task_id = id", new="page.next_cursor_task_id = tasks[0].id",
         test="test_worker_db_task_protocol",
         failure="expected page.next_cursor_task_id to be 1, got 9"),
    dict(name="task-cursor-unsigned-time", file="sqlite_task_reads.odin",
         old="page.next_cursor_sort_at = sql.column_int64(s, 1)",
         new="page.next_cursor_sort_at = abs(sql.column_int64(s, 1))",
         test="test_worker_db_task_protocol",
         failure="expected page.next_cursor_sort_at to be -9, got 9"),
    dict(name="slice-count-all-assigned", file="sqlite_slices.odin",
         old="msg.assigned_tasks = u32(covered)", new="msg.assigned_tasks = u32(all)",
         test="test_worker_db_task_protocol",
         failure="expected page.assigned_tasks to be 3, got 4"),
    dict(name="slice-blocked-from-backlog", file="sqlite_slices.odin",
         old="s.done,s.blocked,s.notes,s.files,s.tickets,s.oldest",
         new="s.done,s.backlog,s.notes,s.files,s.tickets,s.oldest",
         test="test_worker_db_task_protocol",
         failure="expected entry.blocked to be 1, got 0"),
    dict(name="sqlite-stale-slice-membership", file="sqlite_task_query.odin",
         old=" AND changes=total_changes()", new="",
         test="test_work_order_cache_current_data_and_rollback",
         failure="slice cache survived membership deletion"),
]
FLAGS = ["-build-mode:test", "-o:speed", "-define:NRC_SIMULATION=true",
         "-define:HEGEL_REQUIRED=true", "-define:ODIN_TEST_THREADS=1",
         "-define:ODIN_TEST_RANDOM_SEED=12345", "-define:ODIN_TEST_LOG_LEVEL=error",
         "-define:ODIN_TEST_TRACK_MEMORY=true", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]


def execute(command, cwd, log, env, timeout):
    """Stop the entire process group before releasing its working directory."""
    with log.open("w") as stream:
        process = subprocess.Popen(command, cwd=cwd, env=env, stdout=stream,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            return process.wait(timeout=timeout)
        finally:
            # Also stop descendants when their parent exits first.
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()


def classify(code, log, mutation=None):
    if re.search(r"\[FATAL\]|Caught signal|Segmentation_Fault|panic:|\+\+\+", log, re.I):
        return "invalid-failure"
    count = 1 if mutation else len({m["test"] for m in MUTATIONS})
    if code == 0:
        success = "The test was successful." if count == 1 else "All tests were successful."
        if not re.search(rf"Finished {count} tests? in .*" + re.escape(success), log):
            return "invalid-output"
        return "survived" if mutation else "passed"
    if mutation and code == 1 and re.search(r"Finished 1 test in .*The test failed\.", log):
        if mutation["test"].startswith("test_hegel_") and not re.search(
                r"\[hegel diag\] finish .*?caller=" + re.escape(mutation["test"]) +
                r" .*?executed=[1-9]\d* interesting=[1-9]\d* passed=false err=Property_Failed\b", log):
            return "unexpected-failure"
        if (mutation["failure"] in log and
                re.search(r"^ - main\." + re.escape(mutation["test"]) + r"\s", log, re.M)):
            return "detected"
    return "unexpected-failure"


def mutate(source, mutation):
    if source.count(mutation["old"]) != 1:
        raise ValueError(f"{mutation['name']}: expected exactly one source anchor")
    return source.replace(mutation["old"], mutation["new"], 1)


def audit(work, output, odin, env, timeout, results):
    for mutation in [None, *MUTATIONS]:
        name = mutation["name"] if mutation else "baseline"
        case = output / name
        case.mkdir()
        path = work / mutation["file"] if mutation else None
        original = path.read_text() if path else None
        record = {"name": name, "status": "incomplete"}
        results.append(record)
        try:
            if mutation:
                changed = mutate(original, mutation)
                path.write_text(changed)
                (case / "mutation.patch").write_text("".join(difflib.unified_diff(
                    original.splitlines(True), changed.splitlines(True),
                    fromfile="a/" + mutation["file"], tofile="b/" + mutation["file"])))
            tests = [mutation["test"]] if mutation else list(dict.fromkeys(m["test"] for m in MUTATIONS))
            binary = work / "mutation-tests"
            build = [odin, "build", ".", *FLAGS, "-out:" + str(binary),
                     "-define:ODIN_TEST_NAMES=" + ",".join("main." + test for test in tests)]
            record["build_command"] = build
            print(f"{name}: building", flush=True)
            code = execute(build, work, case / "build.log", env, timeout)
            record["build_exit"] = code
            if code:
                record["status"] = "build-failed"
                return False
            # Each process starts with a fresh Hegel database and disposable data.
            with tempfile.TemporaryDirectory(prefix="mutation-run-", dir=work) as run:
                run = Path(run)
                (run / "data").mkdir()
                try:
                    code = execute([str(binary)], run, case / "test.log", env, timeout)
                    record["test_exit"] = code
                    record["status"] = classify(code, (case / "test.log").read_text(), mutation)
                finally:
                    if (run / ".hegel").exists():
                        shutil.copytree(run / ".hegel", case / "hegel")
            print(f"{name}: {record['status']}", flush=True)
            if record["status"] != ("detected" if mutation else "passed"):
                return False
        except subprocess.TimeoutExpired:
            record["status"] = "timeout"
            return False
        finally:
            if path:
                path.write_text(original)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, help="new directory for logs, patches and metadata")
    parser.add_argument("--timeout", type=int, default=300, help="seconds per build/test (default: 300)")
    args = parser.parse_args()
    if args.timeout < 1:
        parser.error("timeout must be positive")
    odin = shutil.which(os.environ.get("ODIN_BIN", "odin"))
    if not odin:
        parser.error("Odin not found; set ODIN_BIN")
    try:
        with campaign_report(ROOT, "mutation-audit", args) as (work, output, report):
            report.update(seed=12345, timeout=args.timeout, mutations=MUTATIONS, results=[],
                          odin=subprocess.check_output([odin, "version"], text=True).strip())
            env = {**os.environ, "HEGEL_SEED": "12345", "HEGEL_DIAGNOSTICS": "1",
                   "HEGEL_TEST_CASE_MULTIPLIER": "1"}
            env["HEGEL_LIBHEGEL_PATH"] = pinned_hegel(ROOT, work)
            passed = audit(work, output, odin, env, args.timeout, report["results"])
            report["status"] = "passed" if passed else "failed"
    except KeyboardInterrupt:
        return 130
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        print(f"Audit error: {error}", flush=True)
        return 1
    print(f"Audit {report['status']}; see {output / 'summary.json'}", flush=True)
    return 0 if report["status"] == "passed" else 1


if __name__ == "__main__":
    raise SystemExit(main())
