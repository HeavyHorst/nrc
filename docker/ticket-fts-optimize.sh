#!/usr/bin/env bash
# Run only against a backed-up shard with the NRC server and other writers stopped.
set -euo pipefail

db=${1:-}
index=${2:-ticket_trigrams}
if [[ $# -lt 1 || $# -gt 2 || ${db##*/} != workspace.sqlite3 || ! -f $db || -L $db ||
      ( $index != ticket_trigrams && $index != ticket_rank_trigrams ) ]]; then
    echo "Usage: bash $0 /path/to/shard_NNN/workspace.sqlite3 [ticket_trigrams|ticket_rank_trigrams]" >&2
    exit 2
fi
db=$(realpath -- "$db")
parent=$(dirname -- "$db")
shard=${parent##*/}
if [[ ! $shard =~ ^shard_([0-9]{3})$ ]] || (( 10#${BASH_REMATCH[1]} > 255 )); then
    echo "Expected a logical shard directory (shard_000 through shard_255)" >&2
    exit 2
fi
shard=$((10#${BASH_REMATCH[1]}))
generation=$(dirname -- "$parent")
lock=$(dirname -- "$generation")/storage-layout.lock
sqlite=("${SQLITE3:-sqlite3}" -batch -bail -init /dev/null -ifexists -noheader -list)
segments() {
    "${sqlite[@]}" -readonly "$db" "SELECT count(DISTINCT segid) FROM ${index}_idx;"
}

started=$(date +%s%3N)
before=unknown after=unknown result=error
trap 'rc=$?; printf "sqlite_ticket_fts_optimize shard=%s duration_ms=%s result=%s exit_status=%s segments_before=%s segments_after=%s index=%s\n" "$shard" "$(( $(date +%s%3N) - started ))" "$result" "$rc" "$before" "$after" "$index"' EXIT
if [[ ! ${generation##*/} =~ ^sharded-[0-9]{20}$ || ! -f $lock || -L $lock ]]; then
    echo "Expected an NRC storage generation with an existing storage-layout.lock" >&2
    exit 2
fi
exec 9< "$lock"
if ! flock -xn 9; then
    echo "Cannot acquire NRC storage-layout.lock; stop the server before optimizing" >&2
    exit 1
fi
if [[ $("${sqlite[@]}" -readonly "$db" 'SELECT application_id, journal_mode FROM pragma_application_id, pragma_journal_mode;') != '1314014033|wal' ]]; then
    echo "Not an NRC WAL database" >&2
    exit 1
fi
before=$(segments) || { before=unknown; exit 1; }
rc=0
"${sqlite[@]}" "$db" "PRAGMA synchronous=FULL; INSERT INTO $index($index) VALUES('optimize');" || rc=$?
after=$(segments) || after=unknown
if (( rc != 0 )); then exit "$rc"; fi
if [[ $after == unknown ]]; then exit 1; fi
if (( after > 1 )); then
    echo "FTS optimize left more than one segment" >&2
    exit 1
fi
result=ok
