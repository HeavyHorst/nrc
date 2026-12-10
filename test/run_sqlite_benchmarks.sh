#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

# Keep the test names explicit so benchmarks for other storage backends and
# correctness tests never run during a SQLite timing sample.
tests=(
	benchmark_sqlite_assets_history
	benchmark_sqlite_asset_writes
	benchmark_sqlite_calendar
	benchmark_sqlite_chronicle
	benchmark_sqlite_chronicle_processing
	benchmark_sqlite_chronicle_startup
	benchmark_sqlite_customer_projects
	benchmark_sqlite_dm
	benchmark_sqlite_edges_transactions
	benchmark_sqlite_graph_queries
	benchmark_sqlite_monitoring
	benchmark_sqlite_monitoring_delivery
	benchmark_sqlite_monitoring_maintenance
	benchmark_sqlite_monitoring_transitions
	benchmark_sqlite_portal_accounts
	benchmark_sqlite_projections
	benchmark_sqlite_mixed_projection_rebuild
	benchmark_sqlite_reviews
	benchmark_sqlite_shard_access
	benchmark_sqlite_slice_register
	benchmark_sqlite_slice_workorder
	benchmark_sqlite_tasks
	benchmark_sqlite_task_writes
	benchmark_sqlite_tickets
	benchmark_sqlite_workspace
)

export BENCH_SQLITE_ASSETS_HISTORY=1 BENCH_SQLITE_ASSET_WRITES=1 BENCH_SQLITE_CALENDAR=1
export BENCH_SQLITE_CHRONICLE=1 BENCH_SQLITE_CHRONICLE_PROCESSING=1 BENCH_SQLITE_DM=1
export BENCH_SQLITE_EDGES_TRANSACTIONS=1 BENCH_SQLITE_GRAPH=1 BENCH_SQLITE_MONITORING=1
export BENCH_SQLITE_LIFECYCLE=1
export BENCH_SQLITE_CUSTOMER_PROJECTS=1
export BENCH_SQLITE_MONITORING_DELIVERY=1
export BENCH_SQLITE_MONITORING_MAINTENANCE=1 BENCH_SQLITE_MONITORING_TRANSITIONS=1
export BENCH_SQLITE_PORTAL_ACCOUNTS=1 BENCH_SQLITE_PROJECTIONS=1 BENCH_SQLITE_REVIEWS=1
export BENCH_SQLITE_SLICE=1 BENCH_SQLITE_SLICE_REGISTER=1 BENCH_SQLITE_TASKS=1
export BENCH_SQLITE_TASK_WRITES=1 BENCH_SQLITE_TICKETS=1 BENCH_SQLITE_WORKSPACE=1

names="$(printf 'sqlite_bench.%s,' "${tests[@]}")"
exec "$repo_root/test/run_odin_tests.sh" benchmark/sqlite -o:speed \
	-define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_TRACK_MEMORY=false \
	-define:ODIN_TEST_LOG_LEVEL=error "-define:ODIN_TEST_NAMES=${names%,}"
