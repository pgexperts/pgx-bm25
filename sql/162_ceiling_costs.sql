-- 162_ceiling_costs: what the document ceiling costs, and the merge it never got (#399).
--
-- Raising the per-document token ceiling to 1,048,575 (ADR 0133) left four costs behind it.
-- This suite pins each decision (ADR 0134):
--
--   1. THE ACCUMULATOR'S PER-TERM FOOTPRINT. A seal or a build holds a term's postings in
--      an accumulator charged against the maintenance budget. Every term used to start
--      with room for 8 postings and every posting with a separately allocated position
--      list, so a document of distinct terms -- the shape of a near-distinct maximal
--      document -- cost several hundred bytes per token, and the opportunistic seal's
--      peak (budget + one document) reached 600-700 MB. A term now starts with one
--      posting and a posting keeps up to two positions inline. Seen from SQL as how many
--      documents a fixed budget buys: sql/106 deliberately does not assert that, because
--      it asserts the chunked drain's correctness, not its footprint; here the footprint
--      IS the property, so the count is asserted, with a margin.
--   2. THE SNIPPET'S PER-ROW BOUND. bm25_snippet analyzes at most 65,535 of a field's
--      tokens per row (BM25_SNIPPET_FIELD_TOKEN_LIMIT), not the document ceiling: a
--      per-call bound that does not grow with the ceiling. A hit past it is not shown.
--   3. A LONE TOMBSTONED SEGMENT IS REWRITTEN. bm25_merge_select chose nothing from a
--      one-segment catalog, so an index of one segment kept its deleted documents in N
--      and their lengths in avgdl until a second segment appeared. The tombstone rule
--      now fires on a lone segment too; the ladder and target-count rules still need two.
--   4. THE SNIPPET NEEDS A SCORING SCAN, by design. Only an ordered `col &@@ q` scan
--      registers the query the snippet reads; a bare @@@ index scan does not, and the
--      snippet returns NULL there, as with no scan at all. Unchanged; pinned so the
--      documented behaviour cannot drift.
CREATE EXTENSION bm25_native;

CREATE FUNCTION pg_temp.wait_for_xmin_horizon() RETURNS void AS $$
DECLARE
  deadline timestamptz := clock_timestamp() + interval '30 seconds';
BEGIN
  LOOP
    PERFORM pg_stat_clear_snapshot();   -- else pg_stat_activity is cached per xact
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM pg_stat_activity
       WHERE datname = current_database()
         AND pid <> pg_backend_pid()
         AND backend_xmin IS NOT NULL);
    IF clock_timestamp() > deadline THEN
      RAISE EXCEPTION
        'xmin horizon still held by another backend after 30s; VACUUM cannot reclaim';
    END IF;
    PERFORM pg_sleep(0.01);
  END LOOP;
END
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------- 1. accumulator footprint
-- 400 documents of 500 terms that occur nowhere else: every token is a new term with
-- one posting of one position, the shape whose per-term overhead dominates. The pending
-- list is drained by one bm25_seal() under a 4 MB budget, so the documents per segment
-- are what 4 MB of accumulator holds. Before #399 the largest segment held 13 documents
-- (about 640 bytes a term) on a cassert build and 14 on a plain one; it now holds 33 and
-- 38 (about 250 bytes a term). The bound, 21, sits near the geometric middle of the old
-- plain count and the new cassert count, about 1.5x from each.
SET bm25_native.seal_threshold = '1GB';
CREATE TABLE af (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
CREATE INDEX af_bm ON af USING bm25_native (body);
INSERT INTO af SELECT i, (SELECT string_agg('t' || i || 'x' || g, ' ')
                           FROM generate_series(1, 500) g)
  FROM generate_series(1, 400) i;
SET bm25_native.debug_budget = '4MB';
SELECT bm25_seal('af_bm');
RESET bm25_native.debug_budget;
RESET bm25_native.seal_threshold;
SELECT sum(ndocs) AS docs, max(ndocs) >= 21 AS budget_buys_more_documents
  FROM bm25_debug_segcat('af_bm');
-- Chunking did not split or lose a document: each term is still found once.
SELECT count(*) AS found FROM af WHERE body @@@ 't1x1 OR t200x250 OR t400x500';
DROP TABLE af;

-- ------------------------------------------------------- 2. the snippet's per-row bound
-- A stored column of 70,001 tokens: 'early' is its third, 'late' its last. Within the
-- bound the hit is highlighted; past it the snippet is NULL, as for a row with no hit.
-- (sql/156 pins the bound's boundary on a computed value.)
CREATE TABLE sb (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
CREATE INDEX sb_bm ON sb USING bm25_native (body);
INSERT INTO sb VALUES
  (1, 'a b early ' || repeat('x ', 69997) || 'late'),
  (2, 'early late');
SET enable_seqscan = off;
SELECT id, bm25_snippet(body, max_num_chars => 20) LIKE '%<mark>early</mark>%' AS early_shown
  FROM sb WHERE body @@@ 'early' ORDER BY body &@@ 'early', id;
SELECT id, bm25_snippet(body, max_num_chars => 20) LIKE '%<mark>late</mark>%' AS late_shown
  FROM sb WHERE body @@@ 'late' ORDER BY body &@@ 'late', id;
-- Sealed, the same.
SELECT bm25_seal('sb_bm');
SELECT id, bm25_snippet(body, max_num_chars => 20) LIKE '%<mark>late</mark>%' AS late_shown_sealed
  FROM sb WHERE body @@@ 'late' ORDER BY body &@@ 'late', id;
RESET enable_seqscan;
DROP TABLE sb;

-- ---------------------------------------------------- 3. a lone tombstoned segment
-- One segment of 100 documents, 30 deleted: past the 15% tombstone threshold. VACUUM
-- tombstones them and its opportunistic merge now rewrites the segment alone, so the
-- catalog entry counts only the live documents.
CREATE TABLE lt (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
CREATE INDEX lt_bm ON lt USING bm25_native (body);
INSERT INTO lt SELECT i, 'alpha ' || repeat('beta ', 1 + i % 4) || 'w' || i
  FROM generate_series(1, 100) i;
SELECT bm25_seal('lt_bm');
DELETE FROM lt WHERE id <= 30;
SELECT pg_temp.wait_for_xmin_horizon();
VACUUM lt;
SELECT count(*) AS segments, sum(ndocs) AS ndocs, sum(live_ndocs) AS live_ndocs
  FROM bm25_debug_segcat('lt_bm');
SELECT ndocs FROM bm25_stats('lt_bm');
SELECT df AS dict_df FROM bm25_debug_terms('lt_bm') WHERE term = 'alpha';
-- Its statistics are a fresh index's over the live rows: every live row scores the same.
-- (Before #399 N and avgdl still counted the 30 deleted rows, and every score differed.)
CREATE TABLE lt_fresh (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO lt_fresh SELECT * FROM lt ORDER BY id;
CREATE INDEX lt_fresh_bm ON lt_fresh USING bm25_native (body);
SET enable_seqscan = off;
SELECT array_agg(id || ':' || round(s::numeric, 9) ORDER BY id) AS r
  FROM (SELECT id, bm25_score(ctid) AS s
          FROM lt WHERE body @@@ 'alpha beta' ORDER BY body &@@ 'alpha beta') q \gset rew_
SELECT array_agg(id || ':' || round(s::numeric, 9) ORDER BY id) AS r
  FROM (SELECT id, bm25_score(ctid) AS s
          FROM lt_fresh WHERE body @@@ 'alpha beta' ORDER BY body &@@ 'alpha beta') q \gset fresh_
SELECT :'rew_r' = :'fresh_r' AS scores_match_a_fresh_index;
RESET enable_seqscan;
DROP TABLE lt_fresh;

-- Control: 10 of 100 deleted is under the threshold. VACUUM tombstones them and leaves
-- the segment, and bm25_merge has nothing to choose either.
CREATE TABLE lc (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
CREATE INDEX lc_bm ON lc USING bm25_native (body);
INSERT INTO lc SELECT i, 'alpha w' || i FROM generate_series(1, 100) i;
SELECT bm25_seal('lc_bm');
DELETE FROM lc WHERE id <= 10;
SELECT pg_temp.wait_for_xmin_horizon();
VACUUM lc;
SELECT ndocs, live_ndocs, chosen FROM bm25_debug_merge_plan('lc_bm');
SELECT bm25_merge('lc_bm');
SELECT ndocs, live_ndocs FROM bm25_debug_segcat('lc_bm');
DROP TABLE lc;

-- Every document of the lone segment deleted: the rewrite leaves no segment, the index
-- answers nothing, and it still takes new rows.
DELETE FROM lt;
SELECT pg_temp.wait_for_xmin_horizon();
VACUUM lt;
SELECT count(*) AS segments FROM bm25_debug_segcat('lt_bm');
SELECT ndocs FROM bm25_stats('lt_bm');
SET enable_seqscan = off;
SELECT count(*) AS hits FROM lt WHERE body @@@ 'alpha';
INSERT INTO lt VALUES (500, 'alpha again');
SELECT id FROM lt WHERE body @@@ 'alpha' ORDER BY body &@@ 'alpha';
RESET enable_seqscan;
DROP TABLE lt;

-- ------------------------------------------------- 4. the snippet needs a scoring scan
-- The same rows, the same @@@ index scan: without the ordered &@@ scan the snippet has
-- no registered query and returns NULL; with it, the excerpt.
CREATE TABLE sn (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
CREATE INDEX sn_bm ON sn USING bm25_native (body);
INSERT INTO sn VALUES (1, 'the quick brown fox'), (2, 'a lazy dog');
SET enable_seqscan = off;
SET enable_bitmapscan = off;
-- The plan guard: a bm25 index scan runs, so the NULL below is not a missing scan.
EXPLAIN (COSTS OFF) SELECT id, bm25_snippet(body) FROM sn WHERE body @@@ 'fox';
SELECT id, bm25_snippet(body) IS NULL AS null_without_scoring_scan
  FROM sn WHERE body @@@ 'fox';
SELECT id, bm25_snippet(body) AS with_scoring_scan
  FROM sn WHERE body @@@ 'fox' ORDER BY body &@@ 'fox';
RESET enable_bitmapscan;
RESET enable_seqscan;
DROP TABLE sn;

DROP EXTENSION bm25_native;
