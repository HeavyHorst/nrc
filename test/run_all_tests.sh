#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

export ODIN_BIN="${ODIN_BIN:-odin}"

run() {
	printf '\n==> '
	printf '%q ' "$@"
	printf '\n'
	"$@"
}

# Check inventory and runners before building.
run python3 -B test/run_browser_tests.py --check
run python3 -B test/run_specular.py check
run env PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s test -p 'test_*.py'

# Main package in both production and deterministic-simulation configurations.
wire_dir=$(mktemp -d "${TMPDIR:-/tmp}/nrc-wire.XXXXXXXX")
trap 'rm -rf "$wire_dir"' EXIT
run ./test/run_core_tests.sh "$wire_dir"

# Go protocol, CLI, and real-process server tests.
run env NRC_WIRE_DIR="$wire_dir/normal" go -C protocol-go test -v -count=1 -timeout=5m ./...
run env NRC_WIRE_DIR="$wire_dir/simulation" go -C protocol-go test -run '^TestOdinWire' -count=1 ./...
for mode in normal simulation; do
	run env NRC_WIRE_DIR="$wire_dir/$mode" node --test test/wire/*.cjs
	run env NRC_WIRE_DIR="$wire_dir/$mode" ./test/run_odin_tests.sh test/protocol_fuzz/ -o:speed -define:ODIN_TEST_LOG_LEVEL=error
done
# The Go binding ships its own native library; an Odin override must not reach it.
run env -u HEGEL_LIBHEGEL_PATH NRC_WIRE_DIR="$wire_dir/normal" go -C test/hegel_go test -v -count=1 -timeout=5m ./...
# The AI sidecar reads the same protocol enums as the server: its relation mask
# and its asset names follow the protocol table, so it is tested with it.
# nrc-search is not here: it links libtokenizers, which is not a build
# dependency of this repository.
run go -C services/bots/nrc-ai test -count=1 -timeout=5m ./...
# SQLite telemetry decoding, histogram exposition and worker deduplication.
run go -C services/bots/nrc-metrics test -race -count=1 -timeout=5m ./...
run go -C services/bots/nrc-incidents test -race -count=1 -timeout=5m ./...
# Publication snapshots and the anonymous/private serving boundary.
run go -C services/auth/tailscale-proxy test -race -count=1 -timeout=5m ./...
run go -C services/bots/nrc-publish test -race -count=1 -timeout=5m ./...
# Newsletter consent, durable delivery and Mailjet contract (local fake provider only).
run go -C services/bots/nrc-newsletter test -race -count=1 -timeout=5m ./...
run go -C services/bots/nrc-tickets test -race -count=1 -timeout=5m ./...
run go -C services/calls test -race -count=1 -timeout=5m ./...
# The CLI's own unit tests. Its end-to-end tests are opt-in behind
# NRC_CUSTOMER_CLI_TEST_URL and skip when that is unset.
run go -C cli test -count=1 -timeout=5m ./...
run go -C test/e2e mod download
run go -C test/e2e test -v -count=1 -timeout=30m .

# Client unit tests also import build dependencies such as acorn.
run npm ci --prefix client
run node --test client/*.test.mjs

# Production client CSS/font build and generated service-worker contract.
run npm run test:build --prefix client
run npm run build --prefix client

# Browser E2E. This requires Playwright and its Chromium browser to be installed.
run env NRC_CHRONICLE_CLIENT_ACCEPTANCE=1 go -C test/e2e test -v -count=1 -timeout=5m -run '^TestChronicleFakeWorkerProcess$' .
run python3 -B test/run_browser_tests.py

# Fixed trial budget per Tear scenario. Timed campaigns and mutations stay opt-in.
run npm ci --prefix test/tear --no-audit --no-fund
run python3 -B test/run_tear_campaign.py --runs 3 --seed 12345

printf '\nAll test suites passed.\n'
