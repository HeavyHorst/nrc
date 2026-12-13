#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# The full suite keeps the fixtures for its Go and JS receivers.
if (( $# )); then
	wire_dir=$1
else
	wire_dir=$(mktemp -d "${TMPDIR:-/tmp}/nrc-wire.XXXXXXXX")
	trap 'rm -rf "$wire_dir"' EXIT
fi
mkdir "$wire_dir/normal" "$wire_dir/simulation"

odin_test() {
	printf '\n==> Odin %s (wire: %s)\n' "$*" "${NRC_WIRE_DIR:-none}"
	./test/run_odin_tests.sh "$@" -o:speed -define:ODIN_TEST_LOG_LEVEL=error -define:ODIN_TEST_THREADS=4
}

NRC_WIRE_DIR="$wire_dir/normal" odin_test .
NRC_WIRE_DIR="$wire_dir/simulation" odin_test . -define:NRC_SIMULATION=true
# Status pages sample the wall clock. Both decoders check that page separately.
diff -qr -x 179.bin "$wire_dir/normal" "$wire_dir/simulation"

for package in websocket protocol persistence storage_io sqlite benchmark/sqlite workspace_db \
	btree work_order monitoring vendor/tlsf byte_pool spsc clock nbio hegel; do
	odin_test "$package/"
	case "$package" in
		persistence|storage_io) odin_test "$package/" -define:NRC_SIMULATION=true ;;
	esac
done

./test/run_protocol_fuzz.sh --check-seeds
# The full matrix runs this package after Go and JS have written their receipts.
# Standalone server checks only need Odin for the parser and corpus tests.
if (( $# == 0 )); then
	unset NRC_WIRE_DIR
	odin_test test/protocol_fuzz/
fi
