#!/usr/bin/env bash
# bench/max_doc_append.sh -- report-only benchmark: the cost of appending a maximal
# document to the pending list, and what a concurrent single-row insert into the same
# index waits meanwhile (format v10, ADR 0133).
#
# Since v10 a document may hold BM25_DOC_TOKEN_LIMIT = 1,048,575 tokens. The append
# analyzes, de-duplicates and encodes the whole document before it writes, and then
# writes its records holding the index's metapage lock, so every other insert into the
# index waits for it. ADR 0133 accepted that cost on an estimate; this script measures
# it, for three shapes of document at the ceiling:
#   flood     one term in every slot (one entry, written as many pieces);
#   prose     terms drawn with a heavy skew from 5,000 words (few entries, long ones);
#   distinct  every token a different term (the most entries and records).
#
# Per shape and rep: a fresh table and index (no opportunistic seal), the document
# prepared beforehand in a source table so its generation is not timed, then one timed
# INSERT of it (EXPLAIN ANALYZE's execution time). A second session inserts one short
# row at a time into the same index for as long as the big INSERT runs, timing each in
# the server (clock_timestamp around the statement); its slowest insert is the wait the
# big append imposed. Each reported value is the minimum over reps (minimum, not mean,
# to damp noise upward-only, as the other scripts here do).
#
# Report-only per project policy (bench/README.md, .github/workflows/ci.yml): these
# numbers never gate a build, and a shared runner's are not a baseline.
#
# Usage:
#   PGHOST=... PGPORT=... ./bench/max_doc_append.sh [reps=3] [ntokens=1048575]
# Needs bm25_native installed in the target server and a role that may create a
# database. Output: CSV (shape,metric,value) on stdout after a '#' metadata line;
# metric is append_ms, concurrent_max_ms, concurrent_p50_ms or concurrent_inserts.
set -euo pipefail

REPS="${1:-3}"
NTOK="${2:-1048575}"
DB="bm25_bench_$$"

psql -d postgres -v ON_ERROR_STOP=1 -c "CREATE DATABASE \"$DB\";" >/dev/null
trap 'wait 2>/dev/null; psql -d postgres -c "DROP DATABASE IF EXISTS \"$DB\";" >/dev/null' EXIT

psql -d "$DB" -v ON_ERROR_STOP=1 -v ntok="$NTOK" -q <<'SQL' >/dev/null
CREATE EXTENSION bm25_native;
CREATE TABLE src (shape text PRIMARY KEY, body text);
INSERT INTO src SELECT 'flood', repeat('alpha ', :ntok);
-- A skewed draw from w1..w5000: low ranks dominate, as in prose. A hash of the slot,
-- so every run sees the same text.
INSERT INTO src SELECT 'prose',
  string_agg('w' || floor(exp(ln(5000) * (((g::bigint * 7919) % 10007) / 10007.0)))::int,
             ' ' ORDER BY g)
  FROM generate_series(1, :ntok) g;
INSERT INTO src SELECT 'distinct', string_agg('d' || g, ' ' ORDER BY g)
  FROM generate_series(1, :ntok) g;
-- The concurrent writer: one short row per statement until the big INSERT (named by
-- application_name) is no longer running, each insert timed in the server.
CREATE FUNCTION small_inserts(app text, OUT n int, OUT max_ms float8, OUT p50_ms float8) AS $$
DECLARE
    t0 timestamptz;
    ms float8[] := '{}';
BEGIN
    n := 0;
    LOOP
        t0 := clock_timestamp();
        INSERT INTO m VALUES (-1, 'short concurrent row');
        ms := ms || (extract(epoch FROM clock_timestamp() - t0) * 1000)::float8;
        n := n + 1;
        PERFORM pg_stat_clear_snapshot();
        EXIT WHEN n >= 100000 OR NOT EXISTS (
            SELECT 1 FROM pg_stat_activity WHERE application_name = app AND state = 'active');
    END LOOP;
    SELECT max(x), percentile_disc(0.5) WITHIN GROUP (ORDER BY x) INTO max_ms, p50_ms
      FROM unnest(ms) x;
END $$ LANGUAGE plpgsql;
SQL

min_of() { awk -v a="$1" -v b="$2" 'BEGIN { if (a == "" || b + 0 < a + 0) print b; else print a }'; }

echo "# ntokens=$NTOK reps=$REPS pg_version=$(psql -d "$DB" -Atc 'SHOW server_version;')"
echo "shape,metric,value"
for shape in flood prose distinct; do
  best_ms="" best_max="" best_p50="" best_n=""
  for _ in $(seq 1 "$REPS"); do
    psql -d "$DB" -v ON_ERROR_STOP=1 -q -c "SET client_min_messages = warning;" \
      -c "DROP TABLE IF EXISTS m;" \
      -c "CREATE TABLE m (id int, body text) WITH (autovacuum_enabled = off);" \
      -c "CREATE INDEX m_bm ON m USING bm25_native (body);" >/dev/null
    out=$(mktemp)
    # No opportunistic seal in either session: the append alone is timed.
    PGAPPNAME=bench_big PGOPTIONS="${PGOPTIONS:-} -c bm25_native.seal_threshold=1GB" \
      psql -d "$DB" -v ON_ERROR_STOP=1 -At \
      -c "EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON) INSERT INTO m SELECT 1, body FROM src WHERE shape = '$shape';" \
      >"$out" &
    big=$!
    # Start the writer only once the big INSERT is running.
    for _ in $(seq 1 500); do
      [[ $(psql -d "$DB" -Atc "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'bench_big' AND state = 'active';") != 0 ]] && break
      sleep 0.01
    done
    small=$(PGOPTIONS="${PGOPTIONS:-} -c bm25_native.seal_threshold=1GB" psql -d "$DB" \
      -v ON_ERROR_STOP=1 -At -F, \
      -c "SELECT n, round(max_ms::numeric, 3), round(p50_ms::numeric, 3) FROM small_inserts('bench_big');")
    wait "$big"
    ms=$(awk '/Execution Time:/ { print $3 }' "$out")
    rm "$out"
    IFS=, read -r n mx p50 <<<"$small"
    best_ms=$(min_of "$best_ms" "$ms")
    best_max=$(min_of "$best_max" "$mx")
    best_p50=$(min_of "$best_p50" "$p50")
    best_n=$(min_of "$best_n" "$n")
  done
  echo "$shape,append_ms,$best_ms"
  echo "$shape,concurrent_max_ms,$best_max"
  echo "$shape,concurrent_p50_ms,$best_p50"
  echo "$shape,concurrent_inserts,$best_n"
done
