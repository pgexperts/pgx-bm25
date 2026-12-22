-- 159_pending_term_span -- format v9: one pending (field, term) entry too large for a
-- page is written as several same-term PIECES (ADR 0131).
--
-- Before v9 such an entry -- one term repeated past ~8,000 times in one column -- was
-- refused at INSERT ("pending term entry too large for a page") while CREATE INDEX
-- indexed the same row, the asymmetry ADR 0079 forbids. Now the writer cuts the entry
-- into pieces, each an ordinary term entry whose blob restarts at an absolute position;
-- the first piece starts a new record, every piece but the last is alone in its record,
-- and a record opening with a continuation piece is flagged BM25_PENDING_DOC_TERM_CONT.
--
-- What could go wrong, and where this suite looks:
--   * a reader that ASSIGNS a piece's tf instead of adding it scores the document on its
--     last piece alone (bm25_pending_score_term) -- the parity triangle below compares
--     pending, sealed and CREATE-INDEX-built scores for every query;
--   * df counted once per piece instead of once per document -- the scores of OTHER
--     documents sharing the term are compared too, since idf moves them;
--   * positions joined wrongly across a piece boundary -- phrases are run at markers
--     spread through the flood, and the sealed POS chain is compared with the built one;
--   * the floor not raised, or raised for documents that need no split;
--   * a corrupt continuation sealed instead of refused.
--
-- The piece boundaries are BLCKSZ-dependent (capacity is 8144 at the default 8 KB, as in
-- sql/77), so the boundary case in section 2 needs re-deriving on another BLCKSZ.
CREATE EXTENSION bm25_native;
SET enable_seqscan = off;
SET bm25_native.seal_threshold = '1GB';     -- nothing seals unless this suite says so

-- SQLSTATE beside the message, with numbers masked: positions and blocks depend on the
-- layout, the shape of the refusal does not.
CREATE FUNCTION pg_temp.err_of(q text) RETURNS text AS $$
BEGIN
    EXECUTE q;
    RETURN 'NO ERROR RAISED';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ' ' || regexp_replace(SQLERRM, '\m[0-9]+\M', 'N', 'g');
END; $$ LANGUAGE plpgsql;

-- Ranked (id, score) for one query against one table, through the index.
CREATE FUNCTION pg_temp.ranked(tbl text, col text, q jsonb)
RETURNS TABLE (id int, s numeric) AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT id, round(bm25_score_key(id)::numeric, 9) FROM %I
          WHERE %I @@@ $1 ORDER BY %I &@@ $1', tbl, col, col) USING q;
END; $$ LANGUAGE plpgsql;

-- Every query of the suite, by name, and a store of answers per state.
CREATE TEMP TABLE qs (name text PRIMARY KEY, col text, q jsonb);
CREATE TEMP TABLE ans (state text, name text, id int, s numeric);
CREATE FUNCTION pg_temp.snap(state text, tbl text, prefix text) RETURNS void AS $$
    INSERT INTO ans SELECT state, qs.name, r.id, r.s
      FROM qs, LATERAL pg_temp.ranked(tbl, qs.col, qs.q) r
     WHERE qs.name LIKE prefix || '%';
$$ LANGUAGE sql;
-- Per query: rows in each state, and whether two states agree row for row.
CREATE FUNCTION pg_temp.agree(a text, b text, prefix text)
RETURNS TABLE (name text, nrows bigint, same boolean) AS $$
    SELECT qs.name,
           (SELECT count(*) FROM ans WHERE state = a AND ans.name = qs.name),
           NOT EXISTS (SELECT id, s FROM ans WHERE state = a AND ans.name = qs.name
                       EXCEPT ALL
                       SELECT id, s FROM ans WHERE state = b AND ans.name = qs.name)
       AND NOT EXISTS (SELECT id, s FROM ans WHERE state = b AND ans.name = qs.name
                       EXCEPT ALL
                       SELECT id, s FROM ans WHERE state = a AND ans.name = qs.name)
      FROM qs WHERE qs.name LIKE prefix || '%' ORDER BY qs.name;
$$ LANGUAGE sql;

-- ---------------------------------------------------------------- 1. the reported shape
-- A field of entity debris: 'nbsp' 15,608 times among ordinary words. Refused before v9.
CREATE TABLE sp (id int, body text);
CREATE INDEX sp_bm ON sp USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
INSERT INTO sp VALUES (8, 'court opinion ' || trim(repeat('nbsp ', 15608)) || ' holding');
SELECT array_agg(id) AS nbsp_found     FROM sp WHERE body @@@ 'nbsp';
SELECT array_agg(id) AS neighbour_found FROM sp WHERE body @@@ 'holding';
SELECT format_version, min_read_version AS floor_after_split FROM bm25_stats('sp_bm');

-- ---------------------------------------------------------------- 2. the boundary
-- One field, the term 'zq': a header region of 48 bytes and an entry of
-- MAXALIGN(8 + 2 + tf) bytes when every delta is one byte, so tf = 8086 is exactly a
-- page (8144) and is written whole, and tf = 8087 is the first split.
CREATE TABLE bd1 (id int, body text);
CREATE INDEX bd1_bm ON bd1 USING bm25_native (body);
INSERT INTO bd1 VALUES (1, trim(repeat('zq ', 8086)));
CREATE TABLE bd2 (id int, body text);
CREATE INDEX bd2_bm ON bd2 USING bm25_native (body);
INSERT INTO bd2 VALUES (1, trim(repeat('zq ', 8087)));
SELECT (SELECT min_read_version FROM bm25_stats('bd1_bm')) AS floor_one_piece,
       (SELECT bm25_debug_npages('bd1_bm'))                AS pages_one_piece,
       (SELECT min_read_version FROM bm25_stats('bd2_bm')) AS floor_two_pieces,
       (SELECT bm25_debug_npages('bd2_bm'))                AS pages_two_pieces;
-- The sticky floor: a seal drains the pieces but does not lower it.
SELECT bm25_seal('bd2_bm');
SELECT min_read_version AS floor_after_seal, pending_ndocs FROM bm25_stats('bd2_bm');
SELECT count(*) AS zq_found_sealed FROM bd2 WHERE body @@@ 'zq';
DROP TABLE bd1;
DROP TABLE bd2;

-- ---------------------------------------------------------------- 3-8. parity corpus
-- Layouts (entries are written in first-seen order):
--   2  small 'lead', then the oversized 'gamma' with markers mkN every 300 tokens, then
--      'tail delta': the oversized entry in the MIDDLE, and the last piece followed by
--      ordinary entries in its own record (it ends '... gamma tail delta');
--   4  'gamma' alone, 20,000 times: three pieces, oversized FIRST and LAST;
--   5  'omega' then 'gamma', 9,000 each: TWO oversized entries in one document;
--   6  'epsilon' then 'zeta' 9,000 times: oversized LAST;
--   3, 7  ordinary documents sharing 'gamma', inserted between the split ones, so their
--      scores carry the df/idf the split documents contribute.
INSERT INTO sp VALUES (1, 'alpha beta');
INSERT INTO sp SELECT 2, 'lead ' || string_agg(CASE WHEN g % 300 = 0 THEN 'mk' || g
                                                    ELSE 'gamma' END, ' ' ORDER BY g)
                         || ' tail delta'
                 FROM generate_series(1, 9001) g;
INSERT INTO sp VALUES (3, 'gamma delta');
INSERT INTO sp VALUES (4, trim(repeat('gamma ', 20000)));
INSERT INTO sp VALUES (7, 'gamma beta beta');
INSERT INTO sp VALUES (5, trim(repeat('omega ', 9000)) || ' ' || trim(repeat('gamma ', 9000)));
INSERT INTO sp VALUES (6, 'epsilon ' || trim(repeat('zeta ', 9000)));

-- The same rows through CREATE INDEX, which never had an entry limit.
CREATE TABLE sb AS SELECT * FROM sp ORDER BY id;
CREATE INDEX sb_bm ON sb USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');

INSERT INTO qs VALUES
  ('t_alpha',   'body', bm25_term('body', 'alpha')),
  ('t_beta',    'body', bm25_term('body', 'beta')),
  ('t_delta',   'body', bm25_term('body', 'delta')),
  ('t_epsilon', 'body', bm25_term('body', 'epsilon')),
  ('t_gamma',   'body', bm25_term('body', 'gamma')),
  ('t_holding', 'body', bm25_term('body', 'holding')),
  ('t_lead',    'body', bm25_term('body', 'lead')),
  ('t_mk300',   'body', bm25_term('body', 'mk300')),
  ('t_mk8100',  'body', bm25_term('body', 'mk8100')),
  ('t_nbsp',    'body', bm25_term('body', 'nbsp')),
  ('t_omega',   'body', bm25_term('body', 'omega')),
  ('t_tail',    'body', bm25_term('body', 'tail')),
  ('t_zeta',    'body', bm25_term('body', 'zeta')),
  ('b_must_not', 'body', bm25_boolean(must => ARRAY[bm25_term('body', 'gamma')],
                                      must_not => ARRAY[bm25_term('body', 'delta')])),
  ('b_should',  'body', bm25_boolean(must => ARRAY[bm25_term('body', 'gamma')],
                                     should => ARRAY[bm25_term('body', 'omega')])),
  ('w_gam',     'body', bm25_wildcard('body', 'gam*')),
  ('w_ome',     'body', bm25_wildcard('body', 'ome*')),
  ('p_lead_gamma', 'body', bm25_phrase('body', 'lead gamma')),
  ('p_gamma_tail', 'body', bm25_phrase('body', 'gamma tail')),
  ('p_gamma_gamma', 'body', bm25_phrase('body', 'gamma gamma')),
  ('p_omega_gamma', 'body', bm25_phrase('body', 'omega gamma')),
  ('p_zeta_zeta_ordered', 'body', bm25_phrase('body', 'zeta zeta', 0, true));
-- 5. Phrases at every marker, so some sit beside the piece boundary: exact on both
-- sides, a slop unordered one, and a control that must match nothing.
INSERT INTO qs SELECT 'm' || lpad(g::text, 4, '0') || '_' || v.k, 'body',
                      CASE v.k WHEN 'a' THEN bm25_phrase('body', 'gamma mk' || g)
                               WHEN 'b' THEN bm25_phrase('body', 'mk' || g || ' gamma')
                               WHEN 'c' THEN bm25_phrase('body', 'mk' || g || ' lead', 9000, false)
                               ELSE bm25_phrase('body', 'mk' || g || ' tail') END
                 FROM generate_series(300, 8700, 300) g,
                      (VALUES ('a'), ('b'), ('c'), ('d')) v(k);

SELECT pg_temp.snap('pending', 'sp', '');
SELECT pg_temp.snap('built',   'sb', '');

-- 3. pending == built, query by query, for the term, boolean, wildcard and phrase rows.
SELECT name, nrows, same AS pending_eq_built
  FROM pg_temp.agree('pending', 'built', '') WHERE name NOT LIKE 'm%';
-- 5. The marker phrases, summarised: every one agrees, and the controls match nothing.
SELECT count(*) AS marker_queries,
       bool_and(same) AS all_pending_eq_built,
       sum(nrows) FILTER (WHERE name LIKE '%\_a' OR name LIKE '%\_b') AS exact_hits,
       sum(nrows) FILTER (WHERE name LIKE '%\_c') AS slop_hits,
       sum(nrows) FILTER (WHERE name LIKE '%\_d') AS control_hits
  FROM pg_temp.agree('pending', 'built', 'm');

-- 3. bm25_score(ctid) agrees with bm25_score_key(id) on the pending split documents.
SELECT bool_and(abs(sc - sk) < 1e-12) AS score_ctid_eq_key, count(*) AS n
  FROM (SELECT bm25_score(ctid) AS sc, bm25_score_key(id) AS sk
          FROM sp WHERE body @@@ 'gamma' ORDER BY body &@@ 'gamma') s;

-- 3. exhaustive == WAND, pending.
SET bm25_native.wand_top_k = 2;
SELECT array_agg(id) AS ids FROM (SELECT id FROM sp WHERE body @@@ 'gamma'
                                   ORDER BY body &@@ 'gamma' LIMIT 3) s \gset wand_
SET bm25_native.wand_top_k = 0;
SELECT (array_agg(id) = :'wand_ids'::int[]) AS wand_eq_exhaustive_pending
  FROM (SELECT id FROM sp WHERE body @@@ 'gamma' ORDER BY body &@@ 'gamma' LIMIT 3) s;
RESET bm25_native.wand_top_k;

-- Seal, and compare again: pending == sealed == built.
SELECT bm25_seal('sp_bm');
SELECT pending_ndocs, nsegs, min_read_version AS floor_after_seal FROM bm25_stats('sp_bm');
SELECT pg_temp.snap('sealed', 'sp', '');
SELECT count(*) AS queries, bool_and(same) AS all_sealed_eq_built
  FROM pg_temp.agree('sealed', 'built', '');
SELECT count(*) AS queries, bool_and(same) AS all_sealed_eq_pending
  FROM pg_temp.agree('sealed', 'pending', '');

-- 4. The sealed POS chain is the one CREATE INDEX writes for the same rows, and the
-- split documents' tf is their occurrence count. A seal numbers documents in chain
-- order and a build in heap order, so each document's position list is compared as a
-- whole (tf and a digest), not by local docid.
CREATE FUNCTION pg_temp.poslists(idx regclass) RETURNS TABLE (tf bigint, digest text) AS $$
    SELECT count(*), md5(string_agg(field_id || ':' || pos, ',' ORDER BY field_id, pos))
      FROM bm25_debug_seg_positions(idx, 'gamma') GROUP BY local_docid;
$$ LANGUAGE sql;
SELECT (SELECT count(*) FROM (SELECT * FROM pg_temp.poslists('sp_bm')
                              EXCEPT ALL SELECT * FROM pg_temp.poslists('sb_bm')) x)
         AS sealed_minus_built,
       (SELECT count(*) FROM (SELECT * FROM pg_temp.poslists('sb_bm')
                              EXCEPT ALL SELECT * FROM pg_temp.poslists('sp_bm')) x)
         AS built_minus_sealed;
SELECT tf FROM pg_temp.poslists('sp_bm') ORDER BY tf;

-- ---------------------------------------------------------------- 6. BM25F
-- 'gamma' oversized in field a, ordinary in field b; per-field df and field-scoped
-- queries must agree pending, sealed and built.
CREATE TABLE fp (id int, a text, b text);
CREATE INDEX fp_bm ON fp USING bm25_native (a, b) INCLUDE (id) WITH (key_field = 'id');
INSERT INTO fp VALUES (1, trim(repeat('gamma ', 12000)) || ' rho', 'gamma sigma');
INSERT INTO fp VALUES (2, 'gamma rho', 'tau');
INSERT INTO fp VALUES (3, 'sigma', trim(repeat('gamma ', 9000)));
CREATE TABLE fb AS SELECT * FROM fp ORDER BY id;
CREATE INDEX fb_bm ON fb USING bm25_native (a, b) INCLUDE (id) WITH (key_field = 'id');
INSERT INTO qs VALUES
  ('f_a_gamma', 'a', bm25_term('a', 'gamma')),
  ('f_b_gamma', 'a', bm25_term('b', 'gamma')),
  ('f_both',    'a', bm25_boolean(should => ARRAY[bm25_term('a', 'gamma'),
                                                 bm25_term('b', 'gamma')])),
  ('f_a_phrase', 'a', bm25_phrase('a', 'gamma rho')),
  ('f_b_phrase', 'a', bm25_phrase('b', 'gamma gamma'));
SELECT pg_temp.snap('fpending', 'fp', 'f_');
SELECT pg_temp.snap('fbuilt',   'fb', 'f_');
SELECT bm25_seal('fp_bm');
SELECT pg_temp.snap('fsealed',  'fp', 'f_');
SELECT p.name, p.nrows, p.same AS pending_eq_built, s.same AS sealed_eq_built
  FROM pg_temp.agree('fpending', 'fbuilt', 'f_') p
  JOIN pg_temp.agree('fsealed', 'fbuilt', 'f_') s USING (name);
DROP TABLE fp;
DROP TABLE fb;

-- ---------------------------------------------------------------- 9. rollback
CREATE TABLE rb (id int, body text);
CREATE INDEX rb_bm ON rb USING bm25_native (body);
INSERT INTO rb VALUES (1, 'gamma alpha');
BEGIN;
INSERT INTO rb VALUES (2, trim(repeat('gamma ', 20000)));
ROLLBACK;
SELECT array_agg(id) AS after_rollback FROM rb WHERE body @@@ 'gamma';
SELECT bm25_seal('rb_bm');
VACUUM rb;
SELECT array_agg(id) AS after_seal_and_vacuum FROM rb WHERE body @@@ 'gamma';
DROP TABLE rb;

-- ---------------------------------------------------------------- 10. delete, and stranded
CREATE TABLE dv (id int, body text);
CREATE INDEX dv_bm ON dv USING bm25_native (body);
INSERT INTO dv VALUES (1, trim(repeat('gamma ', 20000)) || ' tail');
INSERT INTO dv VALUES (2, 'gamma delta');
DELETE FROM dv WHERE id = 1;
VACUUM dv;
SELECT bm25_seal('dv_bm');
SELECT array_agg(id) AS after_delete_vacuum_seal FROM dv WHERE body @@@ 'gamma';
DROP TABLE dv;

-- Stranded (ADR 0069, sql/92's lever): part 0 of a split document invalidated, as a
-- cancelled VACUUM leaves it, and its later pieces untouched. The fragment must count
-- toward neither N nor df, and the seal must drop it. The reference is the same index
-- without that document.
CREATE TABLE sr (id int, body text);
CREATE INDEX sr_bm ON sr USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
INSERT INTO sr VALUES (1, trim(repeat('gamma ', 20000)) || ' tail');
INSERT INTO sr VALUES (2, 'gamma delta'), (3, 'alpha delta');
CREATE TABLE sref (id int, body text);
CREATE INDEX sref_bm ON sref USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
INSERT INTO sref VALUES (2, 'gamma delta'), (3, 'alpha delta');
SELECT bm25_debug_pending_invalidate_page('sr_bm', bm25_debug_pending_head('sr_bm')::int) > 0
         AS part0_invalidated;
INSERT INTO qs VALUES ('s_gamma', 'body', bm25_term('body', 'gamma')),
                      ('s_delta', 'body', bm25_term('body', 'delta')),
                      ('s_tail',  'body', bm25_term('body', 'tail'));
SELECT pg_temp.snap('stranded', 'sr', 's_');
SELECT pg_temp.snap('sref', 'sref', 's_');
SELECT name, nrows, same AS stranded_eq_reference FROM pg_temp.agree('stranded', 'sref', 's_');
SELECT bm25_seal('sr_bm');
SELECT bm25_seal('sref_bm');
SELECT pg_temp.snap('strsealed', 'sr', 's_');
SELECT pg_temp.snap('srefsealed', 'sref', 's_');
SELECT name, nrows, same AS sealed_eq_reference FROM pg_temp.agree('strsealed', 'srefsealed', 's_');
DROP TABLE sr;
DROP TABLE sref;

-- ---------------------------------------------------------------- 11. corruption
-- One document of two pieces in a fresh index: chain page 0 holds part 0 (the first
-- piece, alone), page 1 holds part 1, which opens with the continuation piece and so
-- carries TERM_CONT. Each forgery below is made with the raw page lever, aimed through
-- bm25_debug_layout, and undone afterwards.
CREATE TABLE cx (id int, body text);
CREATE INDEX cx_bm ON cx USING bm25_native (body);
INSERT INTO cx VALUES (1, trim(repeat('gamma ', 9000)) || ' tail');
CREATE FUNCTION pg_temp.lay(s text, f text) RETURNS int AS $$
    SELECT off FROM bm25_debug_layout() WHERE struct = s AND field = f;
$$ LANGUAGE sql;
CREATE TEMP TABLE cxp AS
SELECT bm25_debug_pending_nth_page('cx_bm', 1) AS blk,
       pg_temp.lay('page', 'contents') AS rec,
       pg_temp.lay('page', 'contents') + pg_temp.lay('BM25PendingDocHeader', 'flags') AS flags_off,
       -- header region: the 40-byte header and one uint32 doclen, MAXALIGN'd
       pg_temp.lay('page', 'contents') + 48 AS entry_off;
-- Read bytes by writing zeros and writing the returned bytes back.
CREATE FUNCTION pg_temp.peek(blk bigint, off int, len int) RETURNS bytea AS $$
DECLARE
    old bytea;
BEGIN
    old := bm25_debug_poke_page('cx_bm', blk, off, decode(repeat('00', len), 'hex'));
    PERFORM bm25_debug_poke_page('cx_bm', blk, off, old);
    RETURN old;
END; $$ LANGUAGE plpgsql;
-- The flags word carries FIELDLENS|DOC_CONT|TERM_CONT = 7 in one of its bytes.
SELECT position('\x07'::bytea IN pg_temp.peek(blk, flags_off, 4)) > 0 AS part1_flags_are_7
  FROM cxp;

-- (a) TERM_CONT on a record whose first entry does not continue: the continuation's
-- term bytes changed from 'gamma' to 'hamma'.
SELECT length(bm25_debug_poke_page('cx_bm', blk, entry_off + 8, '\x68'::bytea)) AS forged
  FROM cxp;
SELECT pg_temp.err_of($q$SELECT bm25_seal('cx_bm')$q$) AS seal_refuses_wrong_term;
SELECT length(bm25_debug_poke_page('cx_bm', blk, entry_off + 8, '\x67'::bytea)) AS restored
  FROM cxp;

-- (b) a continuation whose first position (two varbyte bytes after the 5 term bytes)
-- is 128, far below its predecessor's last. Refused by the phrase stash and the seal.
CREATE TEMP TABLE cxpos AS
SELECT pg_temp.peek(blk, entry_off + 8 + 5, 2) AS old FROM cxp;
SELECT length(bm25_debug_poke_page('cx_bm', blk, entry_off + 8 + 5, '\x8001'::bytea)) AS forged
  FROM cxp;
SELECT pg_temp.err_of($q$SELECT count(*) FROM cx WHERE body @@@ '"gamma gamma"'$q$)
         AS phrase_refuses_backward_piece;
SELECT pg_temp.err_of($q$SELECT bm25_seal('cx_bm')$q$) AS seal_refuses_backward_piece;
SELECT length(bm25_debug_poke_page('cx_bm', blk, entry_off + 8 + 5, old)) AS restored
  FROM cxp, cxpos;

-- (c) TERM_CONT without DOC_CONT (7 -> 6): refused by the decode boundary, so by any
-- walker, the plain @@@ collector included.
CREATE TEMP TABLE cxflags AS SELECT pg_temp.peek(blk, flags_off, 4) AS old FROM cxp;
SELECT length(bm25_debug_poke_page('cx_bm', blk, flags_off,
         set_byte(old, position('\x07'::bytea IN old) - 1, 6))) AS forged
  FROM cxp, cxflags;
SELECT pg_temp.err_of($q$SELECT count(*) FROM cx WHERE body @@@ 'tail'$q$)
         AS collector_refuses_bad_flags;
SELECT pg_temp.err_of($q$SELECT bm25_seal('cx_bm')$q$) AS seal_refuses_bad_flags;
SELECT length(bm25_debug_poke_page('cx_bm', blk, flags_off, old)) AS restored
  FROM cxp, cxflags;

-- Restored, the index answers and seals.
SELECT count(*) AS phrase_after_restore FROM cx WHERE body @@@ '"gamma tail"';
SELECT bm25_seal('cx_bm');
SELECT count(*) AS found_after_seal FROM cx WHERE body @@@ '"gamma gamma"';
DROP TABLE cx;

-- ---------------------------------------------------------------- 12. WAL determinism
-- sql/96's property for pages holding pieces: two indexes given the same rows hold the
-- same bytes in every content byte of every pending page, the MAXALIGN slack after each
-- piece included. Only [contents, pd_lower) is compared: Generic WAL zeroes the hole
-- above pd_lower itself, and the page header and special space carry LSNs and chain
-- epochs, which legitimately differ. pd_lower is found by the lever's own refusal to
-- touch the hole, so nothing writes to the header.
CREATE TABLE w1 (id int, body text);
CREATE INDEX w1_bm ON w1 USING bm25_native (body);
CREATE TABLE w2 (id int, body text);
CREATE INDEX w2_bm ON w2 USING bm25_native (body);
INSERT INTO w1 VALUES (1, 'alpha'), (2, 'lead ' || trim(repeat('gamma ', 20001)) || ' tail');
INSERT INTO w2 VALUES (1, 'alpha'), (2, 'lead ' || trim(repeat('gamma ', 20001)) || ' tail');
CREATE FUNCTION pg_temp.content_md5(idx regclass, n int) RETURNS text AS $$
DECLARE
    blk bigint := bm25_debug_pending_nth_page(idx, n);
    c0 int := (SELECT l.off FROM bm25_debug_layout() l WHERE l.struct = 'page' AND l.field = 'contents');
    lo int := c0;
    hi int := c0 + (SELECT l.size FROM bm25_debug_layout() l WHERE l.struct = 'page' AND l.field = 'contents');
    mid int;
    old bytea;
BEGIN
    -- largest end such that [c0, end) is outside the hole: that end is pd_lower
    WHILE lo < hi LOOP
        mid := (lo + hi + 1) / 2;
        BEGIN
            old := bm25_debug_poke_page(idx, blk, mid - 1, '\x00'::bytea);
            PERFORM bm25_debug_poke_page(idx, blk, mid - 1, old);
            lo := mid;
        EXCEPTION WHEN OTHERS THEN
            hi := mid - 1;
        END;
    END LOOP;
    IF lo = c0 THEN
        RETURN 'empty';
    END IF;
    old := bm25_debug_poke_page(idx, blk, c0, decode(repeat('00', lo - c0), 'hex'));
    PERFORM bm25_debug_poke_page(idx, blk, c0, old);
    RETURN (lo - c0) || ':' || md5(old);
END; $$ LANGUAGE plpgsql;
-- Chain pages, in chain order (a NULL past the end).
SELECT n, split_part(pg_temp.content_md5('w1_bm', n), ':', 1) AS content_bytes,
       pg_temp.content_md5('w1_bm', n) = pg_temp.content_md5('w2_bm', n) AS same_bytes
  FROM generate_series(0, 9) n
 WHERE bm25_debug_pending_nth_page('w1_bm', n) IS NOT NULL ORDER BY n;
SELECT bm25_debug_pending_nth_page('w2_bm', 3) IS NOT NULL
       AND bm25_debug_pending_nth_page('w2_bm', 4) IS NULL AS w2_chain_same_length;
DROP TABLE w1;
DROP TABLE w2;

RESET bm25_native.seal_threshold;
RESET enable_seqscan;
DROP TABLE sp;
DROP TABLE sb;
DROP EXTENSION bm25_native;
