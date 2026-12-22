-- 161_doc_token_ceiling -- format v10: a document may hold up to 1,048,575 tokens (ADR 0133).
--
-- The per-document token ceiling was 65,535, the width of a pending term entry's on-disk
-- tf. Since v9 an oversized entry is written as pieces that each fit a page (ADR 0131), so
-- the width no longer limits a document, and the ceiling is now BM25_DOC_TOKEN_LIMIT =
-- 2^20 - 1: a bound on the append's memory and on how long it holds the metapage lock, the
-- same number on both ingest paths. Segments have stored tf, positions and doclen as
-- uint32 all along, so only the pending list changes, and a pending document over 65,535
-- tokens raises min_read_version to 10: a v9 binary bounds a pending position at 65,535
-- and would report a legitimate one past it as corruption.
--
-- What this suite pins, beside what sql/100 (both paths agree), sql/156 (analysis stops at
-- the first token past the ceiling; the snippet's field cap; the query cap) and sql/77 /
-- sql/68 (the refusal; the old wrap shape) pin:
--   1. 65,536 occurrences of one term, accepted on both paths with the right tf;
--   2. the boundary: 1,048,575 accepted and 1,048,576 refused on both paths, summed
--      across fields;
--   3. a 1,000,000-token document: pending == sealed == built, phrases, WAND ==
--      exhaustive, bm25_score == bm25_score_key;
--   4. positions past 65,535 in phrases, pending and sealed;
--   5. the v10 floor;
--   6. merge and DELETE + VACUUM of wide documents;
--   7. the snippet's per-row field cap over an indexed wide column, and the query cap kept;
--   8. analysis memory per token at the new size;
--   9. sql/160's cut points on a wide document.
--
-- "Pending == built" compares every query's ranked (id, score) between an index the rows
-- were INSERTed into and one CREATE INDEX built over the same rows, so the scores carry N,
-- df, avgdl and each document's tf and length.
CREATE EXTENSION bm25_native;
SET enable_seqscan = off;
SET bm25_native.seal_threshold = '1GB';     -- nothing seals unless this suite says so
\set canary 'repeat(''z'', 3000)'

-- A pending table (index first, rows INSERTed) and a built one (rows first, then CREATE
-- INDEX), keyed so bm25_score_key works.
CREATE FUNCTION pg_temp.pending_tbl(t text) RETURNS void AS $$
BEGIN
    EXECUTE format('CREATE TABLE %I (id int, body text) WITH (autovacuum_enabled = off)', t);
    EXECUTE format('CREATE INDEX %I ON %I USING bm25_native (body) INCLUDE (id)
                    WITH (key_field = ''id'')', t || '_bm', t);
END; $$ LANGUAGE plpgsql;
CREATE FUNCTION pg_temp.build(t text, src text) RETURNS void AS $$
BEGIN
    EXECUTE format('CREATE TABLE %I WITH (autovacuum_enabled = off) AS SELECT * FROM %I', t, src);
    EXECUTE format('CREATE INDEX %I ON %I USING bm25_native (body) INCLUDE (id)
                    WITH (key_field = ''id'')', t || '_bm', t);
END; $$ LANGUAGE plpgsql;

-- Ranked (id, score) for one query against one table, through the index.
CREATE FUNCTION pg_temp.ranked(tbl text, q jsonb) RETURNS TABLE (id int, s numeric) AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT id, round(bm25_score_key(id)::numeric, 9) FROM %I
          WHERE body @@@ $1 ORDER BY body &@@ $1', tbl) USING q;
END; $$ LANGUAGE plpgsql;
CREATE TEMP TABLE qs (name text PRIMARY KEY, q jsonb);
CREATE TEMP TABLE ans (state text, name text, id int, s numeric);
CREATE FUNCTION pg_temp.snap(state text, tbl text, pat text) RETURNS bigint AS $$
    DELETE FROM ans WHERE ans.state = snap.state;
    INSERT INTO ans SELECT state, qs.name, r.id, r.s
      FROM qs, LATERAL pg_temp.ranked(tbl, qs.q) r WHERE qs.name ~ pat;
    SELECT count(*) FROM ans WHERE ans.state = snap.state;
$$ LANGUAGE sql;
CREATE FUNCTION pg_temp.agree(a text, b text, skip int DEFAULT NULL) RETURNS boolean AS $$
    SELECT NOT EXISTS (SELECT name, id, s FROM ans WHERE state = a AND id IS DISTINCT FROM skip
                       EXCEPT ALL
                       SELECT name, id, s FROM ans WHERE state = b AND id IS DISTINCT FROM skip)
       AND NOT EXISTS (SELECT name, id, s FROM ans WHERE state = b AND id IS DISTINCT FROM skip
                       EXCEPT ALL
                       SELECT name, id, s FROM ans WHERE state = a AND id IS DISTINCT FROM skip);
$$ LANGUAGE sql;
-- The segments hold the same terms (with df) and postings (with tf and doclen).
CREATE FUNCTION pg_temp.segs_eq(a regclass, b regclass) RETURNS boolean AS $$
    SELECT NOT EXISTS (SELECT * FROM bm25_debug_terms(a) EXCEPT ALL SELECT * FROM bm25_debug_terms(b))
       AND NOT EXISTS (SELECT * FROM bm25_debug_terms(b) EXCEPT ALL SELECT * FROM bm25_debug_terms(a))
       AND NOT EXISTS (SELECT * FROM bm25_debug_postings(a) EXCEPT ALL SELECT * FROM bm25_debug_postings(b))
       AND NOT EXISTS (SELECT * FROM bm25_debug_postings(b) EXCEPT ALL SELECT * FROM bm25_debug_postings(a));
$$ LANGUAGE sql;
-- Pending chain length in pages, walked until the chain ends.
CREATE FUNCTION pg_temp.chain_len(idx regclass) RETURNS int AS $$
DECLARE n int := 0;
BEGIN
    WHILE bm25_debug_pending_nth_page(idx, n) IS NOT NULL LOOP
        n := n + 1;
    END LOOP;
    RETURN n;
END; $$ LANGUAGE plpgsql;

INSERT INTO qs VALUES
  ('alpha',        bm25_term('body', 'alpha')),
  ('beta',         bm25_term('body', 'beta')),
  ('gamma',        bm25_term('body', 'gamma')),
  ('alph_wild',    bm25_wildcard('body', 'alph*')),
  ('alpha_x3',     bm25_phrase('body', 'alpha alpha alpha', 0, true)),
  ('alpha_beta',   bm25_phrase('body', 'alpha beta', 0, true)),
  ('alpha_near_g', bm25_phrase('body', 'alpha gamma', 2, false)),
  ('alpha_not_b',  bm25_boolean(must => ARRAY[bm25_term('body', 'alpha')],
                                must_not => ARRAY[bm25_term('body', 'beta')]));

-- ---------------------------------------------------------------- 1. 65,536 of one term
-- sql/68's H7 shape: a uint16 tf wrapped to 0 here, accepting a document the index could
-- not find after the seal. The counters are uint32 now and the document is accepted; its
-- scores equal the built index's before and after the seal (so the pending tf is right),
-- and the sealed posting carries tf 65,536.
SELECT pg_temp.pending_tbl('h');
INSERT INTO h VALUES (1, trim(repeat('alpha ', 65536))), (2, 'alpha beta'), (3, 'beta gamma alpha');
SELECT pg_temp.build('h_b', 'h');
SELECT pg_temp.snap('h/pending', 'h', '') AS rows,
       pg_temp.snap('h/built', 'h_b', '') = pg_temp.snap('h/pending', 'h', '') AS same_count;
SELECT pg_temp.agree('h/pending', 'h/built') AS pending_eq_built;
SELECT bm25_seal('h_bm');
SELECT pg_temp.snap('h/sealed', 'h', '') > 0 AS answered,
       pg_temp.agree('h/sealed', 'h/built') AS sealed_eq_built,
       pg_temp.segs_eq('h_bm', 'h_b_bm') AS segments_eq_built;
SELECT tf, doclen FROM bm25_debug_postings('h_bm') WHERE term = 'alpha' ORDER BY tf DESC LIMIT 1;

-- ---------------------------------------------------------------- 2. the boundary
-- One term in every token slot, so the boundary is the document ceiling and nothing else.
-- Exactly 1,048,575 tokens is accepted by INSERT and by CREATE INDEX.
SELECT pg_temp.pending_tbl('bd');
INSERT INTO bd VALUES (1, repeat('alpha ', 1048575));
SELECT count(*) AS at_ceiling_found_pending FROM bd WHERE body @@@ 'alpha';
SELECT bm25_seal('bd_bm');
SELECT tf, doclen FROM bm25_debug_postings('bd_bm') WHERE term = 'alpha';
SELECT pg_temp.build('bd_b', 'bd');
SELECT tf, doclen FROM bm25_debug_postings('bd_b_bm') WHERE term = 'alpha';
-- One token more is refused by both, with 54000 and the number in the DETAIL.
INSERT INTO bd VALUES (2, repeat('alpha ', 1048576));
\echo :LAST_ERROR_SQLSTATE
CREATE TABLE bd_over (id int, body text);
INSERT INTO bd_over VALUES (2, repeat('alpha ', 1048576));
CREATE INDEX bd_over_bm ON bd_over USING bm25_native (body);
\echo :LAST_ERROR_SQLSTATE
-- The sum across fields is what is compared: 600,000 + 448,575 is the ceiling and goes
-- in on both paths, 600,000 + 448,576 is one past it and is refused on both, although
-- neither column alone is near the limit.
CREATE TABLE bf (id int, a text, b text) WITH (autovacuum_enabled = off);
CREATE INDEX bf_bm ON bf USING bm25_native (a, b);
INSERT INTO bf VALUES (1, repeat('p ', 600000), repeat('q ', 448575));
\set VERBOSITY terse
INSERT INTO bf VALUES (2, repeat('p ', 600000), repeat('q ', 448576));
\set VERBOSITY default
SELECT array_agg(id) AS two_fields_at_ceiling FROM bf WHERE a @@@ 'b:q';
DROP INDEX bf_bm;
CREATE INDEX bf_bm ON bf USING bm25_native (a, b);
SELECT array_agg(id) AS two_fields_at_ceiling_built FROM bf WHERE a @@@ 'b:q';
INSERT INTO bf VALUES (2, repeat('p ', 600000), repeat('q ', 448576));    -- through the index
DROP INDEX bf_bm;
\set VERBOSITY terse
CREATE INDEX bf_bm ON bf USING bm25_native (a, b);
\set VERBOSITY default
DROP TABLE bf;
DROP TABLE bd_over;

-- ---------------------------------------------------------------- 3. a million tokens
SELECT pg_temp.pending_tbl('m');
INSERT INTO m VALUES (1, repeat('alpha ', 1000000)), (2, 'alpha beta'), (3, 'beta gamma alpha');
SELECT pg_temp.build('m_b', 'm');
SELECT pg_temp.snap('m/pending', 'm', '') AS rows,
       pg_temp.snap('m/built', 'm_b', '') AS rows_built;
SELECT pg_temp.agree('m/pending', 'm/built') AS pending_eq_built;
-- The phrase over the flood matches the flood alone.
SELECT name, array_agg(id ORDER BY id) AS ids FROM ans
 WHERE state = 'm/pending' AND name IN ('alpha_x3', 'alpha_beta', 'alpha_near_g')
 GROUP BY name ORDER BY name;
-- WAND and the exhaustive ranker agree, and so do the two score accessors.
CREATE FUNCTION pg_temp.top2(tbl text) RETURNS TABLE (id int, by_key numeric, by_ctid numeric) AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT id, round(bm25_score_key(id)::numeric, 9), round(bm25_score(ctid)::numeric, 9)
           FROM %I WHERE body @@@ ''alpha'' ORDER BY body &@@ ''alpha'' LIMIT 2', tbl);
END; $$ LANGUAGE plpgsql;
CREATE TEMP TABLE wand AS SELECT * FROM pg_temp.top2('m');
SET bm25_native.wand_top_k = 0;
SELECT NOT EXISTS (SELECT * FROM wand EXCEPT ALL SELECT * FROM pg_temp.top2('m'))
   AND NOT EXISTS (SELECT * FROM pg_temp.top2('m') EXCEPT ALL SELECT * FROM wand)
       AS wand_eq_exhaustive_pending,
       bool_and(by_key = by_ctid) AS score_eq_score_key
  FROM wand;
RESET bm25_native.wand_top_k;
SELECT bm25_seal('m_bm');
SELECT pg_temp.snap('m/sealed', 'm', '') AS rows_sealed,
       pg_temp.agree('m/sealed', 'm/built') AS sealed_eq_built,
       pg_temp.agree('m/sealed', 'm/pending') AS seal_is_neutral,
       pg_temp.segs_eq('m_bm', 'm_b_bm') AS segments_eq_built;
SELECT tf, doclen FROM bm25_debug_postings('m_bm') WHERE term = 'alpha' ORDER BY tf DESC LIMIT 1;
TRUNCATE wand;
INSERT INTO wand SELECT * FROM pg_temp.top2('m');
SET bm25_native.wand_top_k = 0;
SELECT NOT EXISTS (SELECT * FROM wand EXCEPT ALL SELECT * FROM pg_temp.top2('m'))
   AND NOT EXISTS (SELECT * FROM pg_temp.top2('m') EXCEPT ALL SELECT * FROM wand)
       AS wand_eq_exhaustive_sealed,
       bool_and(by_key = by_ctid) AS score_eq_score_key_sealed
  FROM wand;
RESET bm25_native.wand_top_k;
DROP TABLE wand;
DROP TABLE m_b;

-- ---------------------------------------------------------------- 4. positions past 65,535
-- 'quokka wombat' are the last two of 200,000 tokens; 'early' is the sixth. A phrase
-- needs the true positions, which the drain bounds and the segment stores.
SELECT pg_temp.pending_tbl('p');
INSERT INTO p VALUES
  (1, (SELECT string_agg(CASE g WHEN 6 THEN 'early' ELSE 'f' || (g % 5000) END, ' ')
         FROM generate_series(1, 199998) g) || ' quokka wombat'),
  (2, 'wombat quokka early');
SELECT pg_temp.build('p_b', 'p');
CREATE TEMP TABLE pq (name text, q jsonb);
INSERT INTO pq VALUES
  ('quokka_wombat', bm25_phrase('body', 'quokka wombat', 0, true)),       -- doc 1 only
  ('wombat_quokka', bm25_phrase('body', 'wombat quokka', 0, true)),       -- doc 2 only
  ('quokka_wombat_any', bm25_phrase('body', 'quokka wombat', 0, false)),  -- both
  ('early_quokka', bm25_phrase('body', 'early quokka', 3, false));        -- doc 2 only
CREATE FUNCTION pg_temp.phr(tbl text) RETURNS TABLE (name text, ids int[]) AS $$
DECLARE r record;
BEGIN
    FOR r IN SELECT * FROM pq ORDER BY pq.name LOOP
        name := r.name;
        EXECUTE format('SELECT array_agg(id ORDER BY id) FROM %I WHERE body @@@ $1', tbl)
           INTO ids USING r.q;
        RETURN NEXT;
    END LOOP;
END; $$ LANGUAGE plpgsql;
SELECT * FROM pg_temp.phr('p');
SELECT (SELECT array_agg(x ORDER BY x) FROM pg_temp.phr('p') x)
     = (SELECT array_agg(x ORDER BY x) FROM pg_temp.phr('p_b') x) AS pending_eq_built;
SELECT bm25_seal('p_bm');
SELECT (SELECT array_agg(x ORDER BY x) FROM pg_temp.phr('p') x)
     = (SELECT array_agg(x ORDER BY x) FROM pg_temp.phr('p_b') x) AS sealed_eq_built;
SELECT local_docid, pos FROM bm25_debug_seg_positions('p_bm', 'quokka') ORDER BY 1, 2;
SELECT pg_temp.segs_eq('p_bm', 'p_b_bm') AS segments_eq_built;

-- ---------------------------------------------------------------- 5. the floor
-- A built index reads 5. A split document under 65,536 tokens raises 9 and no more; the
-- first document over 65,535 raises 10, and a seal does not lower it. CREATE INDEX over
-- the same rows raises nothing: it writes no pending record.
SELECT pg_temp.pending_tbl('f');
SELECT min_read_version AS floor_fresh FROM bm25_stats('f_bm');
INSERT INTO f VALUES (1, trim(repeat('gamma ', 65535)));
SELECT min_read_version AS floor_split_at_65535 FROM bm25_stats('f_bm');
INSERT INTO f VALUES (2, trim(repeat('gamma ', 65536)));
SELECT min_read_version AS floor_at_65536 FROM bm25_stats('f_bm');
SELECT bm25_seal('f_bm');
SELECT min_read_version AS floor_after_seal FROM bm25_stats('f_bm');
SELECT pg_temp.build('f_b', 'f');
SELECT min_read_version AS floor_built_over_wide FROM bm25_stats('f_b_bm');
-- A wide document of short entries, none of them split, raises 10 as well: the bound is
-- on positions, not on pieces.
SELECT pg_temp.pending_tbl('fw');
INSERT INTO fw SELECT 1, string_agg('d' || g, ' ') FROM generate_series(1, 65536) g;
SELECT min_read_version AS floor_wide_unsplit FROM bm25_stats('fw_bm');
SELECT count(*) AS last_found FROM fw WHERE body @@@ 'd65536';
DROP TABLE fw;
DROP TABLE f_b;
DROP TABLE f;

-- ---------------------------------------------------------------- 6. merge, delete, vacuum
-- Two segments each holding a wide document, and two small ones, so that the four share
-- a size layer and bm25_merge rewrites them into one; then one wide document is deleted
-- and vacuumed, and the next merge drops it. Every answer equals the built index over
-- the same rows.
-- (sql/19's wait, per ADR 0031: VACUUM must find the deleted row dead, not recently dead.)
CREATE FUNCTION pg_temp.wait_for_xmin_horizon() RETURNS void AS $$
DECLARE
  deadline timestamptz := clock_timestamp() + interval '30 seconds';
BEGIN
  LOOP
    PERFORM pg_stat_clear_snapshot();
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
SELECT pg_temp.pending_tbl('g');
INSERT INTO g VALUES (1, repeat('alpha ', 300000) || 'gamma'), (2, 'alpha beta');
SELECT bm25_seal('g_bm');
INSERT INTO g VALUES (3, repeat('beta alpha ', 200000) || 'gamma gamma'), (4, 'beta gamma');
SELECT bm25_seal('g_bm');
INSERT INTO g VALUES (5, 'gamma alpha');
SELECT bm25_seal('g_bm');
INSERT INTO g VALUES (6, 'beta');
SELECT bm25_seal('g_bm');
SELECT nsegs AS segments_before_merge FROM bm25_stats('g_bm');
SELECT pg_temp.build('g_b', 'g');
SELECT pg_temp.snap('g/segs', 'g', '') AS rows,
       pg_temp.snap('g/built', 'g_b', '') AS rows_built;
SELECT pg_temp.agree('g/segs', 'g/built') AS two_segments_eq_built;
SELECT bm25_merge('g_bm');
SELECT nsegs AS segments_after_merge FROM bm25_stats('g_bm');
SELECT pg_temp.snap('g/merged', 'g', '') AS rows_merged,
       pg_temp.agree('g/merged', 'g/built') AS merged_eq_built,
       pg_temp.segs_eq('g_bm', 'g_b_bm') AS segments_eq_built;
-- A second segment, so the tombstoned one is a merge candidate below (a lone segment
-- is never rewritten).
INSERT INTO g VALUES (7, 'gamma beta');
SELECT bm25_seal('g_bm');
DELETE FROM g WHERE id = 1;
SELECT pg_temp.wait_for_xmin_horizon();
VACUUM g;
DROP TABLE g_b;
SELECT pg_temp.build('g_b', 'g');
-- Vacuumed, the wide document is gone from every answer. The scores still count it until
-- a merge rewrites its segment: a segment's statistics are not decremented per tombstone.
CREATE FUNCTION pg_temp.same_rows(a text, b text) RETURNS boolean AS $$
    SELECT NOT EXISTS (SELECT name, id FROM ans WHERE state = a
                       EXCEPT ALL SELECT name, id FROM ans WHERE state = b)
       AND NOT EXISTS (SELECT name, id FROM ans WHERE state = b
                       EXCEPT ALL SELECT name, id FROM ans WHERE state = a);
$$ LANGUAGE sql;
SELECT pg_temp.snap('g/vacuumed', 'g', '') AS rows_vacuumed,
       pg_temp.snap('g/built2', 'g_b', '') AS rows_built,
       pg_temp.same_rows('g/vacuumed', 'g/built2') AS vacuumed_rows_eq_built,
       NOT EXISTS (SELECT 1 FROM ans WHERE state = 'g/vacuumed' AND id = 1) AS deleted_gone;
SELECT bm25_merge('g_bm');
SELECT pg_temp.snap('g/remerged', 'g', '') AS rows_after_remerge,
       pg_temp.agree('g/remerged', 'g/built2') AS remerged_eq_built,
       pg_temp.segs_eq('g_bm', 'g_b_bm') AS segments_eq_built_after_remerge;
DROP TABLE g_b;
DROP TABLE g;

-- ---------------------------------------------------------------- 7. the snippet
-- The snippet analyzes at most 65,535 of a field's tokens per row (#399): a per-call cost
-- bound, which no longer follows the document ceiling. So in row 1, an indexed column of
-- 200,000 tokens, 'early' (its sixth token) is highlighted and 'quokka' (199,999 tokens
-- in) is not -- hit_shown is NULL for row 1, as for a row with no hit, pending, built and
-- after a further insert. sql/156 pins the cap's own boundary. The query cap stays 65,535.
-- (Row 2 is the short control; the snippet reads the ordered scan, hence the ORDER BY.)
SELECT id, bm25_snippet(body, max_num_chars => 24) LIKE '%<mark>early</mark>%' AS early_shown
  FROM p WHERE body @@@ 'early' ORDER BY body &@@ 'early', id;
SELECT id, bm25_snippet(body, max_num_chars => 24) LIKE '%<mark>quokka</mark>%' AS hit_shown
  FROM p WHERE body @@@ 'quokka' ORDER BY body &@@ 'quokka', id;
SELECT id, bm25_snippet(body, max_num_chars => 24) LIKE '%<mark>quokka</mark>%' AS hit_shown_built
  FROM p_b WHERE body @@@ 'quokka' ORDER BY body &@@ 'quokka', id;
INSERT INTO p VALUES (3, (SELECT string_agg('f' || (g % 5000), ' ')
                           FROM generate_series(1, 99999) g) || ' quokka');
SELECT id, bm25_snippet(body, max_num_chars => 24) LIKE '%<mark>quokka</mark>%' AS hit_shown_pending
  FROM p WHERE body @@@ 'quokka' ORDER BY body &@@ 'quokka', id;
SELECT id FROM p WHERE body @@@ repeat('alpha ', 65536);
\echo :LAST_ERROR_SQLSTATE
DROP TABLE p_b;
DROP TABLE p;

-- ---------------------------------------------------------------- 8. analysis memory
-- sql/148 pins analysis at under 100 bytes per word below 65,535 tokens, through a probe
-- that keeps the query cap. The document side is uncapped up to the ceiling, so the slope
-- is re-measured there, through bm25_match's left-hand side (a column value, analyzed as a
-- document): sizes just under 2^19 and 2^20, where the doubling token array is equally
-- full. Measured about 60 bytes per word (PG 18, english stemming of a 5-letter word);
-- the bound is sql/148's. The peak of a maximal insert is recorded in ADR 0133.
CREATE FUNCTION pg_temp.match_bytes(nwords int) RETURNS numeric AS $$
DECLARE b numeric;
BEGIN
    SELECT (SELECT sum(used_bytes) FROM pg_backend_memory_contexts) INTO b
      FROM (SELECT bm25_match(repeat('abcde ', nwords), 'zzz') AS m OFFSET 0) s WHERE NOT m;
    RETURN b;
END $$ LANGUAGE plpgsql;
SELECT (pg_temp.match_bytes(1048575) - pg_temp.match_bytes(524287)) / 524288 < 100
       AS analysis_bytes_per_word_bounded;

-- ---------------------------------------------------------------- 9. cut points, wide
-- sql/160's incomplete-document cases on a document of 73,004 tokens: an ERROR between
-- two of its records leaves the first ones on the chain, and the fragment must be
-- dropped -- not sealed, not counted -- exactly as a narrow one is. Each case has a
-- control index over the same committed rows that never saw the failed insert. The
-- document: shared terms and 'zzq7' first (part 0), 3,000 distinct words (several
-- records), 'gamma' 70,000 times (a split entry, several pieces), then 'tail'.
CREATE FUNCTION pg_temp.frag() RETURNS text LANGUAGE sql IMMUTABLE AS
$$ SELECT 'alpha beta zzq7 ' || string_agg('w' || g, ' ' ORDER BY g) || ' '
          || repeat('gamma ', 70000) || 'tail' FROM generate_series(1, 3000) g $$;
CREATE FUNCTION pg_temp.pair(t text) RETURNS void AS $$
    SELECT pg_temp.pending_tbl(t); SELECT pg_temp.pending_tbl(t || '_c');
$$ LANGUAGE sql;
CREATE FUNCTION pg_temp.put(t text, id int, body text) RETURNS void AS $$
BEGIN
    EXECUTE format('INSERT INTO %I VALUES ($1, $2)', t) USING id, body;
    EXECUTE format('INSERT INTO %I VALUES ($1, $2)', t || '_c') USING id, body;
END; $$ LANGUAGE plpgsql;
CREATE FUNCTION pg_temp.neighbours(t text) RETURNS void AS $$
    SELECT pg_temp.put(t, 1, 'alpha beta gamma');
    SELECT pg_temp.put(t, 2, 'alpha delta zzq1 zzq2 tail');
    SELECT pg_temp.put(t, 3, 'beta gamma gamma zzq3 lead');
$$ LANGUAGE sql;
-- The failed insert: the lever raises just before record n + 1.
CREATE FUNCTION pg_temp.fail_at(t text, n int) RETURNS text AS $$
BEGIN
    PERFORM set_config('bm25_native.debug_fail_append_part', n::text, true);
    EXECUTE format('INSERT INTO %I VALUES (9, pg_temp.frag())', t);
    RETURN 'not refused';
EXCEPTION WHEN OTHERS THEN
    RETURN 'refused';
END; $$ LANGUAGE plpgsql;
CREATE FUNCTION pg_temp.stats_eq(a regclass, b regclass) RETURNS boolean AS $$
    SELECT NOT EXISTS (SELECT * FROM bm25_debug_field_stats(a)
                       EXCEPT SELECT * FROM bm25_debug_field_stats(b))
       AND NOT EXISTS (SELECT * FROM bm25_debug_field_stats(b)
                       EXCEPT SELECT * FROM bm25_debug_field_stats(a))
       AND (SELECT row(ndocs, total_len, nsegs) FROM bm25_stats(a))
           IS NOT DISTINCT FROM (SELECT row(ndocs, total_len, nsegs) FROM bm25_stats(b));
$$ LANGUAGE sql;
CREATE FUNCTION pg_temp.check(t text) RETURNS TABLE (answers_eq_control boolean,
                                                     stats_eq_control boolean) AS $$
BEGIN
    PERFORM pg_temp.snap(t || '/pending', t, '');
    PERFORM pg_temp.snap(t || '_c/pending', t || '_c', '');
    RETURN QUERY SELECT pg_temp.agree(t || '/pending', t || '_c/pending'),
                        pg_temp.stats_eq((t || '_bm')::regclass, (t || '_c_bm')::regclass);
END; $$ LANGUAGE plpgsql;
CREATE FUNCTION pg_temp.seal_check(t text) RETURNS TABLE (answers_eq_control boolean,
        stats_eq_control boolean, segments_eq_control boolean, seal_is_neutral boolean) AS $$
BEGIN
    PERFORM bm25_seal((t || '_bm')::regclass);
    PERFORM bm25_seal((t || '_c_bm')::regclass);
    PERFORM pg_temp.snap(t || '/sealed', t, '');
    PERFORM pg_temp.snap(t || '_c/sealed', t || '_c', '');
    RETURN QUERY SELECT pg_temp.agree(t || '/sealed', t || '_c/sealed'),
                        pg_temp.stats_eq((t || '_bm')::regclass, (t || '_c_bm')::regclass),
                        pg_temp.segs_eq((t || '_bm')::regclass, (t || '_c_bm')::regclass),
                        pg_temp.agree(t || '/sealed', t || '/pending');
END; $$ LANGUAGE plpgsql;
-- The flags word of the record at the head of pending page n (sql/160's reader).
CREATE FUNCTION pg_temp.lay(s text, f text) RETURNS int LANGUAGE sql AS
$$ SELECT off FROM bm25_debug_layout() WHERE struct = s AND field = f $$;
CREATE FUNCTION pg_temp.flags_at(idx regclass, n int) RETURNS int AS $$
DECLARE
    blk bigint := bm25_debug_pending_nth_page(idx, n);
    off int := pg_temp.lay('page', 'contents') + pg_temp.lay('BM25PendingDocHeader', 'flags');
    len int := (SELECT size FROM bm25_debug_layout()
                 WHERE struct = 'BM25PendingDocHeader' AND field = 'flags');
    old bytea;
BEGIN
    old := bm25_debug_poke_page(idx, blk, off, decode(repeat('00', len), 'hex'));
    PERFORM bm25_debug_poke_page(idx, blk, off, old);
    RETURN (SELECT max(get_byte(old, i)) FROM generate_series(0, length(old) - 1) i);
END; $$ LANGUAGE plpgsql;
DELETE FROM qs;
INSERT INTO qs VALUES
  ('alpha',      bm25_term('body', 'alpha')),
  ('beta',       bm25_term('body', 'beta')),
  ('gamma',      bm25_term('body', 'gamma')),
  ('tail',       bm25_term('body', 'tail')),
  ('lead',       bm25_term('body', 'lead')),
  ('w5',         bm25_term('body', 'w5')),
  ('w2990',      bm25_term('body', 'w2990')),
  ('zzq_wild',   bm25_wildcard('body', 'zzq*')),
  ('alpha_beta', bm25_phrase('body', 'alpha beta')),
  ('gamma_x2',   bm25_phrase('body', 'gamma gamma'));

-- How many records the whole document takes (BLCKSZ-dependent, so not printed): a
-- fresh index holds it alone, one record per page.
SELECT pg_temp.pending_tbl('cn');
INSERT INTO cn VALUES (9, pg_temp.frag());
SELECT pg_temp.chain_len('cn_bm') AS nparts \gset
SELECT :nparts > 10 AS many_records,
       min_read_version AS floor_whole FROM bm25_stats('cn_bm');
DROP TABLE cn;

-- (a) After part 0. The floor is already 10: it is raised in the first record, so it is
-- durable before any position past 65,535 is.
SELECT pg_temp.pair('ca');
SELECT pg_temp.neighbours('ca');
SELECT pg_temp.fail_at('ca', 1);
SELECT min_read_version AS floor_after_part0 FROM bm25_stats('ca_bm');
SELECT count(*) AS w5_found FROM ca WHERE body @@@ 'w5';
SELECT * FROM pg_temp.check('ca');
SELECT * FROM pg_temp.seal_check('ca');

-- (b) After a few records, inside the distinct words; then the same row inserted
-- whole: found once, with the control's score once the control holds it too.
SELECT pg_temp.pair('cb');
SELECT pg_temp.neighbours('cb');
SELECT pg_temp.fail_at('cb', 3);
SELECT * FROM pg_temp.check('cb');
SELECT pg_temp.put('cb', 9, pg_temp.frag());
SELECT count(*) AS reinserted_found FROM cb WHERE body @@@ 'tail' AND id = 9;
SELECT * FROM pg_temp.check('cb');
SELECT * FROM pg_temp.seal_check('cb');
SELECT count(*) AS reinserted_found_sealed FROM cb WHERE body @@@ 'tail' AND id = 9;

-- (c) Two records short of the end: inside the split 'gamma' entry, so the last record
-- on disk is a maximal piece that expects another (TERM_CONT and MORE set). Then a
-- second wide fragment cut after part 0 follows it, two in a row.
SELECT pg_temp.pair('cc');
SELECT pg_temp.neighbours('cc');
SELECT pg_temp.fail_at('cc', :nparts - 2);
SELECT pg_temp.flags_at('cc_bm', pg_temp.chain_len('cc_bm') - 1) & 12 AS last_record_more_and_term_cont;
SELECT pg_temp.fail_at('cc', 1);
SELECT * FROM pg_temp.check('cc');
SELECT * FROM pg_temp.seal_check('cc');

DROP TABLE ca, ca_c, cb, cb_c, cc, cc_c;
DROP TABLE bd_b, bd, h_b, h, m;
DROP EXTENSION bm25_native;
