#!/usr/bin/env bash
# bench/cjk_build_query.sh -- report-only benchmark of tokenizer = 'cjk' against
# the standard tokenizer on one synthetic CJK corpus: CREATE INDEX wall clock,
# index size, and ranked top-10 query latency.
#
# Report-only per project policy (README.md / .github/workflows/ci.yml): these
# numbers never gate a build. A shared VM can swing a run 2x+ on byte-identical
# code, so read the CSV across several runs/commits, not one number.
#
# The corpus is space-separated 2-4 character Han words drawn from a 1000-word
# vocabulary with a cubic skew (a few very common words, a long rare tail), so
# the SAME text indexes under both tokenizers: 'standard' stores each word as one
# term, 'cjk' stores its overlapping bigrams. That is the cost the option adds
# (roughly one extra token per character of CJK text) and the comparison this
# script exists to track. A corpus with no spaces would not do: under 'standard'
# an unspaced clause is one run, which the 2047-byte term cap drops once it is
# long, so there would be nothing to compare against.
#
# Queries are a frequent word, a rare word and a two-word OR. A query word is a
# whole term under 'standard' and a bigram set under 'cjk', so the two modes
# answer different row sets by design; only the latency is compared.
#
# Usage:
#   PGHOST=... PGPORT=... ./bench/cjk_build_query.sh [ndocs=20000] [reps=3]
# Requires bm25_native built and installed into the target PostgreSQL and a
# database reachable through the standard PG* libpq variables. The scratch
# database is created as UTF8 (the 'cjk' tokenizer refuses any other encoding)
# and dropped on exit.
set -euo pipefail

NDOCS="${1:-20000}"
REPS="${2:-3}"
DB="bm25_bench_$$"
export PGCLIENTENCODING=UTF8

# template0 + libc + C locale: the only combination that lets CREATE DATABASE
# choose the encoding whatever the cluster's own default is.
psql -d postgres -v ON_ERROR_STOP=1 -q -c \
  "CREATE DATABASE \"$DB\" TEMPLATE template0 ENCODING 'UTF8' LOCALE_PROVIDER libc LC_COLLATE 'C' LC_CTYPE 'C';"
trap 'psql -d postgres -c "DROP DATABASE IF EXISTS \"$DB\";" >/dev/null' EXIT

# The word at slot i of document g is a pure function of (g, i), a multiplicative hash
# cubed for the skew, so the corpus is identical across runs, plans and PG majors, and
# both tokenizers index the same table. random() would make it depend on the join order.
psql -d "$DB" -v ON_ERROR_STOP=1 -v ndocs="$NDOCS" -q <<'SQL' >/dev/null
CREATE EXTENSION bm25_native;
CREATE TABLE words (k int PRIMARY KEY, w text NOT NULL);
INSERT INTO words
SELECT k, (SELECT string_agg(chr(19968 + (k * 131 + j * 977) % 20000), '' ORDER BY j)
             FROM generate_series(0, 1 + k % 3) j)
  FROM generate_series(0, 999) k;
CREATE TABLE docs (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO docs
SELECT g, (SELECT string_agg(w.w, ' ' ORDER BY i)
             FROM generate_series(1, 15) i
             JOIN words w ON w.k = floor(1000 * power(
                  (((g::bigint * 15 + i) * 2654435761) % 1000003) / 1000003.0, 3))::int)
  FROM generate_series(1, :ndocs) g;
ANALYZE docs;
SQL

now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }

# Minimum of $REPS from-scratch builds (minimum, not mean: outside interference
# only ever slows a run). DROP INDEX IF EXISTS is untimed and precedes every rep
# so each rep is a real build. The last build is left in place for the queries.
build_index() {
  local tok="$1" best="" start end ms
  for _ in $(seq 1 "$REPS"); do
    psql -d "$DB" -v ON_ERROR_STOP=1 -q -c "SET client_min_messages = warning; DROP INDEX IF EXISTS docs_bm25;" >/dev/null
    start=$(now_ms)
    psql -d "$DB" -v ON_ERROR_STOP=1 -q -c \
      "CREATE INDEX docs_bm25 ON docs USING bm25_native (body) INCLUDE (id) WITH (key_field='id', tokenizer='$tok');" >/dev/null
    end=$(now_ms)
    ms=$((end - start))
    if [[ -z "$best" ]] || (( ms < best )); then best="$ms"; fi
  done
  echo "$best"
}

# Minimum of $REPS EXPLAIN ANALYZE runs. The query reaches psql as a variable, so
# the CJK text needs no shell or SQL quoting here.
time_query() {
  local query="$1" best="" ms
  for _ in $(seq 1 "$REPS"); do
    ms=$(psql -d "$DB" -v ON_ERROR_STOP=1 -v q="$query" -Atq <<'SQL' | grep '^Execution Time:' | awk '{print $3}'
SET enable_seqscan = off;
EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON, COSTS OFF)
SELECT id FROM docs WHERE body @@@ :'q'
  ORDER BY body &@@ :'q' LIMIT 10;
SQL
)
    if [[ -z "$best" ]] || awk "BEGIN{exit !($ms < $best)}"; then best="$ms"; fi
  done
  echo "$best"
}

word() { psql -d "$DB" -v ON_ERROR_STOP=1 -Atq -c "SELECT w FROM words WHERE k = $1;"; }

frequent=$(word 0)
rare=$(word 999)
pair="$frequent $(word 500)"

echo "# ndocs=$NDOCS reps=$REPS pg_version=$(psql -d "$DB" -Atc 'SHOW server_version;')"
echo "tokenizer,metric,query,value"
for tok in standard cjk; do
  echo "$tok,build_ms,,$(build_index "$tok")"
  echo "$tok,index_bytes,,$(psql -d "$DB" -Atq -c "SELECT pg_relation_size('docs_bm25');")"
  for query in "$frequent" "$rare" "$pair"; do
    echo "$tok,query_ms,\"$query\",$(time_query "$query")"
  done
done
