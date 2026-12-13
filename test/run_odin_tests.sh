#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
runs="${NRC_ODIN_TEST_RUNS:-1}"
if [[ ! "$runs" =~ ^[1-9][0-9]{0,5}$ ]]; then
	printf 'NRC_ODIN_TEST_RUNS must be an integer from 1 to 999999\n' >&2
	exit 2
fi
library="$("$repo_root/test/fetch_libhegel.sh")"
export HEGEL_LIBHEGEL_PATH="$library"
defaults=()
for name in HEGEL_REQUIRED ODIN_TEST_TRACK_MEMORY ODIN_TEST_FAIL_ON_BAD_MEMORY; do
	for argument in "$@"; do
		[[ "$argument" == -define:"$name"=* ]] && continue 2
	done
	defaults+=("-define:$name=true")
done

# Preserve the caller's working directory for package paths and test fixtures.
# Let the compiler exit before running tests so its memory is not retained.
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/nrc-tests.XXXXXXXX")"
trap 'rm -rf "$test_dir"' EXIT

"${ODIN_BIN:-odin}" build "$@" "${defaults[@]}" -build-mode:test -out:"$test_dir/nrc-tests"
for ((sample=1; sample<=runs; sample++)); do
	if ((runs > 1)); then printf 'ODIN_TEST_SAMPLE,%d\n' "$sample"; fi
	"$test_dir/nrc-tests"
done
