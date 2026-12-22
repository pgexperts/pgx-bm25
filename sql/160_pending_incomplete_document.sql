-- 160_pending_incomplete_document -- format v9: a pending document whose append stopped
-- between two of its records is detected and dropped, not sealed or counted (ADR 0132).
--
-- The append writes a document too large for one page as several records, each its own
-- Generic WAL record, so an ERROR between two of them (a full disk at a page allocation,
-- out of memory in GenericXLogStart, under a savepoint or not) leaves the first records on
-- the chain for good. Since v8 every record carries the WHOLE document's stored lengths,
-- so the pending statistics charged the full length for a document of which only part was
-- on disk, the seal derived a shorter one, avgdl moved at the seal, and an assert build
-- trapped in the drain. Now every record but a document's last carries
-- BM25_PENDING_DOC_MORE, and a document whose next record is not its next part is
-- ABANDONED: the drain does not seal it, and N, avgdl, per-field N and length, df and the
-- wildcard expansion do not count it.
--
-- The fragments are made with bm25_native.debug_fail_append_part = N, which raises the
-- ERROR just before a document's record N + 1, after N records are durable -- the
-- ordinary-ERROR path, reachable without a crash (t/041 takes the crash path).
--
-- Every case has a CONTROL: an index over the same committed rows that never saw the
-- failed insert. "Equal to the control" is checked three ways: the ranked (id, score)
-- answer of every query, where the scores of the committed neighbours sharing a term with
-- the fragment carry N, df and avgdl; the corpus statistics, per field (bm25_debug_field_stats,
-- pending included) and sealed (bm25_stats); and, after a seal, the segment's terms and
-- postings with their doclens. A seal must also leave every answer as it was before it
-- (score-neutral).
--
-- The record boundaries are BLCKSZ-dependent: a 1,500-term document is three records and
-- a 4,000-term one eight at the default 8 KB.
CREATE EXTENSION bm25_native;
SET enable_seqscan = off;
SET bm25_native.seal_threshold = '1GB';     -- nothing seals unless this suite says so

-- n distinct non-stopword words, each one term.
CREATE FUNCTION pg_temp.words(prefix text, n int) RETURNS text LANGUAGE sql IMMUTABLE AS
$$ SELECT string_agg(prefix || g, ' ' ORDER BY g) FROM generate_series(1, n) g $$;
-- The document the failed inserts carry: shared terms and two 'zzq' terms first, so they
-- are in part 0, then n words 'w<i>', then 'tail', which is in the last part.
CREATE FUNCTION pg_temp.frag(n int) RETURNS text LANGUAGE sql IMMUTABLE AS
$$ SELECT 'alpha beta zzq7 zzq8 ' || pg_temp.words('w', n) || ' tail' $$;

-- A test table and its control, same shape, keyed so bm25_score_key works.
CREATE FUNCTION pg_temp.pair(t text) RETURNS void AS $$
BEGIN
    EXECUTE format('CREATE TABLE %I (id int, body text) WITH (autovacuum_enabled = off)', t);
    EXECUTE format('CREATE TABLE %I (id int, body text) WITH (autovacuum_enabled = off)', t || '_c');
    EXECUTE format('CREATE INDEX %I ON %I USING bm25_native (body) INCLUDE (id)
                    WITH (key_field = ''id'')', t || '_bm', t);
    EXECUTE format('CREATE INDEX %I ON %I USING bm25_native (body) INCLUDE (id)
                    WITH (key_field = ''id'')', t || '_c_bm', t || '_c');
END; $$ LANGUAGE plpgsql;
-- A committed row, into both.
CREATE FUNCTION pg_temp.put(t text, id int, body text) RETURNS void AS $$
BEGIN
    EXECUTE format('INSERT INTO %I VALUES ($1, $2)', t) USING id, body;
    EXECUTE format('INSERT INTO %I VALUES ($1, $2)', t || '_c') USING id, body;
END; $$ LANGUAGE plpgsql;
-- The neighbours every single-field case shares, split so a case can put some before
-- the fragment and some after it.
CREATE FUNCTION pg_temp.before(t text) RETURNS void AS $$
    SELECT pg_temp.put(t, 1, 'alpha beta gamma');
    SELECT pg_temp.put(t, 4, 'epsilon alpha alpha');
$$ LANGUAGE sql;
CREATE FUNCTION pg_temp.after(t text) RETURNS void AS $$
    SELECT pg_temp.put(t, 2, 'alpha delta zzq1 zzq2 tail');
    SELECT pg_temp.put(t, 3, 'beta gamma gamma zzq3 lead');
$$ LANGUAGE sql;

-- Pending chain length in pages.
CREATE FUNCTION pg_temp.chain_len(idx regclass) RETURNS bigint LANGUAGE sql AS
$$ SELECT count(*) FROM generate_series(0, 200) n
    WHERE bm25_debug_pending_nth_page(idx, n) IS NOT NULL $$;

-- Ranked (id, score) for one query against one table, through the index.
CREATE FUNCTION pg_temp.ranked(tbl text, col text, q jsonb)
RETURNS TABLE (id int, s numeric) AS $$
BEGIN
    RETURN QUERY EXECUTE format(
        'SELECT id, round(bm25_score_key(id)::numeric, 9) FROM %I
          WHERE %I @@@ $1 ORDER BY %I &@@ $1', tbl, col, col) USING q;
END; $$ LANGUAGE plpgsql;

CREATE TEMP TABLE qs (name text PRIMARY KEY, col text, q jsonb);
CREATE TEMP TABLE ans (state text, name text, id int, s numeric);
CREATE FUNCTION pg_temp.snap(state text, tbl text, pat text) RETURNS void AS $$
    DELETE FROM ans WHERE ans.state = snap.state;
    INSERT INTO ans SELECT state, qs.name, r.id, r.s
      FROM qs, LATERAL pg_temp.ranked(tbl, qs.col, qs.q) r
     WHERE qs.name ~ pat;
$$ LANGUAGE sql;
-- Whether two answer states agree, row for row, on every query whose name matches pat;
-- rows with id = skip are left out of both sides.
CREATE FUNCTION pg_temp.agree(a text, b text, pat text, skip int)
RETURNS boolean AS $$
    SELECT NOT EXISTS (SELECT name, id, s FROM ans WHERE state = a AND name ~ pat
                          AND id IS DISTINCT FROM skip
                       EXCEPT ALL
                       SELECT name, id, s FROM ans WHERE state = b AND name ~ pat
                          AND id IS DISTINCT FROM skip)
       AND NOT EXISTS (SELECT name, id, s FROM ans WHERE state = b AND name ~ pat
                          AND id IS DISTINCT FROM skip
                       EXCEPT ALL
                       SELECT name, id, s FROM ans WHERE state = a AND name ~ pat
                          AND id IS DISTINCT FROM skip);
$$ LANGUAGE sql;
-- The corpus statistics: per field with pending folded in, and the sealed totals.
CREATE FUNCTION pg_temp.stats_eq(a regclass, b regclass) RETURNS boolean AS $$
    SELECT NOT EXISTS (SELECT * FROM bm25_debug_field_stats(a)
                       EXCEPT SELECT * FROM bm25_debug_field_stats(b))
       AND NOT EXISTS (SELECT * FROM bm25_debug_field_stats(b)
                       EXCEPT SELECT * FROM bm25_debug_field_stats(a))
       AND (SELECT row(ndocs, total_len, nsegs) FROM bm25_stats(a))
           IS NOT DISTINCT FROM (SELECT row(ndocs, total_len, nsegs) FROM bm25_stats(b));
$$ LANGUAGE sql;
-- The segments hold the same terms (with df) and postings (with tf and doclen).
CREATE FUNCTION pg_temp.segs_eq(a regclass, b regclass) RETURNS boolean AS $$
    SELECT NOT EXISTS (SELECT * FROM bm25_debug_terms(a) EXCEPT ALL SELECT * FROM bm25_debug_terms(b))
       AND NOT EXISTS (SELECT * FROM bm25_debug_terms(b) EXCEPT ALL SELECT * FROM bm25_debug_terms(a))
       AND NOT EXISTS (SELECT * FROM bm25_debug_postings(a) EXCEPT ALL SELECT * FROM bm25_debug_postings(b))
       AND NOT EXISTS (SELECT * FROM bm25_debug_postings(b) EXCEPT ALL SELECT * FROM bm25_debug_postings(a));
$$ LANGUAGE sql;

-- The pending check: every answer and the statistics equal the control's. The test
-- table's answers are kept as '<t>/pending' for the seal check.
CREATE FUNCTION pg_temp.check(t text, pat text DEFAULT '^[bp]_', skip int DEFAULT NULL)
RETURNS TABLE (queries bigint, rows bigint, answers_eq_control boolean,
               stats_eq_control boolean) AS $$
BEGIN
    PERFORM pg_temp.snap(t || '/pending', t, pat);
    PERFORM pg_temp.snap(t || '_c/pending', t || '_c', pat);
    RETURN QUERY SELECT
        (SELECT count(*) FROM qs WHERE name ~ pat),
        (SELECT count(*) FROM ans WHERE state = t || '_c/pending'),
        pg_temp.agree(t || '/pending', t || '_c/pending', pat, skip),
        pg_temp.stats_eq((t || '_bm')::regclass, (t || '_c_bm')::regclass);
END; $$ LANGUAGE plpgsql;
-- Seal both, then: answers, statistics and segments equal the control's, and the test
-- table answers as it did before the seal.
CREATE FUNCTION pg_temp.seal_check(t text, pat text DEFAULT '^[bp]_', skip int DEFAULT NULL)
RETURNS TABLE (answers_eq_control boolean, stats_eq_control boolean,
               segments_eq_control boolean, seal_is_neutral boolean) AS $$
BEGIN
    PERFORM bm25_seal((t || '_bm')::regclass);
    PERFORM bm25_seal((t || '_c_bm')::regclass);
    PERFORM pg_temp.snap(t || '/sealed', t, pat);
    PERFORM pg_temp.snap(t || '_c/sealed', t || '_c', pat);
    RETURN QUERY SELECT
        pg_temp.agree(t || '/sealed', t || '_c/sealed', pat, NULL),
        pg_temp.stats_eq((t || '_bm')::regclass, (t || '_c_bm')::regclass),
        pg_temp.segs_eq((t || '_bm')::regclass, (t || '_c_bm')::regclass),
        pg_temp.agree(t || '/sealed', t || '/pending', pat, skip);
END; $$ LANGUAGE plpgsql;

-- The single-field queries: b_ for terms, wildcards and booleans, p_ for phrases.
INSERT INTO qs VALUES
  ('b_alpha',     'body', bm25_term('body', 'alpha')),
  ('b_beta',      'body', bm25_term('body', 'beta')),
  ('b_gamma',     'body', bm25_term('body', 'gamma')),
  ('b_delta',     'body', bm25_term('body', 'delta')),
  ('b_lead',      'body', bm25_term('body', 'lead')),
  ('b_tail',      'body', bm25_term('body', 'tail')),
  ('b_w5',        'body', bm25_term('body', 'w5')),       -- part 0 of a fragment only
  ('b_w1490',     'body', bm25_term('body', 'w1490')),    -- a later part only
  ('b_wild_zzq',  'body', bm25_wildcard('body', 'zzq*')),
  ('b_wild_w14',  'body', bm25_wildcard('body', 'w14*')), -- a fragment's terms only
  ('b_not_delta', 'body', bm25_boolean(must => ARRAY[bm25_term('body', 'alpha')],
                                       must_not => ARRAY[bm25_term('body', 'delta')])),
  ('b_or_tail',   'body', bm25_boolean(should => ARRAY[bm25_term('body', 'tail'),
                                                       bm25_term('body', 'gamma')])),
  ('p_alpha_beta',  'body', bm25_phrase('body', 'alpha beta')),
  ('p_gamma_gamma', 'body', bm25_phrase('body', 'gamma gamma'));

-- ---------------------------------------------------------------- 1. the marker bytes
-- A three-record document first in a fresh index has part n alone at the head of chain
-- page n, so each part's flags sit at the same offset of its page. The flags are read by
-- writing zeros and writing the returned bytes back; every value fits the low byte, so
-- the nonzero byte is the value, whatever the byte order.
CREATE FUNCTION pg_temp.lay(s text, f text) RETURNS int LANGUAGE sql AS
$$ SELECT off FROM bm25_debug_layout() WHERE struct = s AND field = f $$;
CREATE FUNCTION pg_temp.flags_at(idx regclass, n int) RETURNS bytea AS $$
DECLARE
    blk bigint := bm25_debug_pending_nth_page(idx, n);
    off int := pg_temp.lay('page', 'contents') + pg_temp.lay('BM25PendingDocHeader', 'flags');
    len int := (SELECT size FROM bm25_debug_layout()
                 WHERE struct = 'BM25PendingDocHeader' AND field = 'flags');
    old bytea;
BEGIN
    old := bm25_debug_poke_page(idx, blk, off, decode(repeat('00', len), 'hex'));
    PERFORM bm25_debug_poke_page(idx, blk, off, old);
    RETURN old;
END; $$ LANGUAGE plpgsql;
CREATE FUNCTION pg_temp.flagval(b bytea) RETURNS int LANGUAGE sql IMMUTABLE AS
$$ SELECT max(get_byte(b, i)) FROM generate_series(0, length(b) - 1) i $$;
-- Rewrite the flags of part n with the MORE bit (0x08) cleared.
CREATE FUNCTION pg_temp.clear_more(idx regclass, n int) RETURNS int AS $$
DECLARE
    old bytea := pg_temp.flags_at(idx, n);
    i int;
BEGIN
    FOR i IN 0 .. length(old) - 1 LOOP
        IF get_byte(old, i) <> 0 THEN
            old := set_byte(old, i, get_byte(old, i) & ~8);
        END IF;
    END LOOP;
    PERFORM bm25_debug_poke_page(idx, bm25_debug_pending_nth_page(idx, n),
        pg_temp.lay('page', 'contents') + pg_temp.lay('BM25PendingDocHeader', 'flags'), old);
    RETURN pg_temp.flagval(old);
END; $$ LANGUAGE plpgsql;

SELECT pg_temp.pair('mk');
SELECT pg_temp.put('mk', 9, pg_temp.frag(1500));
-- FIELDLENS = 2, DOC_CONT = 1, MORE = 8: parts 0 and 1 carry MORE, the last does not.
SELECT n AS part, pg_temp.flagval(pg_temp.flags_at('mk_bm', n)) AS flags
  FROM generate_series(0, 2) n ORDER BY n;
SELECT pg_temp.chain_len('mk_bm') AS pages, min_read_version AS floor_no_split
  FROM bm25_stats('mk_bm');
-- A single-record document carries none.
CREATE TABLE mk1 (id int, body text);
CREATE INDEX mk1_bm ON mk1 USING bm25_native (body);
INSERT INTO mk1 VALUES (1, 'alpha beta');
SELECT pg_temp.flagval(pg_temp.flags_at('mk1_bm', 0)) AS single_record_flags;
DROP TABLE mk1;

-- ---------------------------------------------------------------- 9. the pre-marker shape
-- A document written before the marker existed has no MORE on any record, and must read
-- as one whole document, as it always did (T2): clear the bit on parts 0 and 1 of mk's
-- document, add the neighbours, and compare with the control, which keeps its markers.
SELECT pg_temp.clear_more('mk_bm', 0) AS part0_flags_now,
       pg_temp.clear_more('mk_bm', 1) AS part1_flags_now;
SELECT pg_temp.before('mk');
SELECT pg_temp.after('mk');
SELECT * FROM pg_temp.check('mk');
SELECT * FROM pg_temp.seal_check('mk');
SELECT count(*) AS premarker_doc_found_sealed FROM mk WHERE body @@@ 'w1490';

-- ---------------------------------------------------------------- 2, 3. the ERROR path
-- Part 0 of a 1,500-term document is written and the append stops before part 1. The
-- fragment is a full page; the neighbours inserted after it start a new one. Two zzq
-- terms ride in the fragment's part 0 and three in neighbours after it.
SELECT pg_temp.pair('ea');
SELECT pg_temp.before('ea');
SELECT pg_temp.chain_len('ea_bm') AS pages_before;
SET bm25_native.debug_fail_append_part = 1;
INSERT INTO ea VALUES (9, pg_temp.frag(1500));
RESET bm25_native.debug_fail_append_part;
SELECT pg_temp.chain_len('ea_bm') AS pages_after_one_record;
SELECT pg_temp.after('ea');
-- Its terms find nothing and raise nothing, wherever they are.
SELECT count(*) AS w5_found FROM ea WHERE body @@@ 'w5';
SELECT count(*) AS w1490_found FROM ea WHERE body @@@ 'w1490';
SELECT count(*) AS w14_wild_found FROM ea WHERE body @@@ bm25_wildcard('body', 'w14*');
SELECT * FROM pg_temp.check('ea');
-- The fragment's two zzq terms are taken back out of the expansion when it is found
-- abandoned, so the neighbours' three fit a cap of 4, as they do in the control.
SET bm25_native.wildcard_max_expansions = 4;
SELECT array_agg(id ORDER BY id) AS zzq_under_cap FROM ea WHERE body @@@ bm25_wildcard('body', 'zzq*');
SELECT array_agg(id ORDER BY id) AS zzq_under_cap_control FROM ea_c WHERE body @@@ bm25_wildcard('body', 'zzq*');
RESET bm25_native.wildcard_max_expansions;
-- The seal succeeds (an assert build trapped here) and is score-neutral.
SELECT * FROM pg_temp.seal_check('ea');
SELECT pending_ndocs, nsegs FROM bm25_stats('ea_bm');

-- ---------------------------------------------------------------- 4. cut points
-- (a) After part 0 where part 0 shares its page with earlier documents: a document whose
-- first entries are small and whose next entry is too large for a page writes those small
-- entries alone as part 0, onto the tail page. A neighbour inserted after it lands on the
-- same page, so the fragment is followed by a committed document on its own last page.
SELECT pg_temp.pair('cp');
SELECT pg_temp.before('cp');
SELECT pg_temp.chain_len('cp_bm') AS pages_before;
SET bm25_native.debug_fail_append_part = 1;
INSERT INTO cp VALUES (9, 'alpha lead ' || trim(repeat('gamma ', 9000)) || ' tail');
RESET bm25_native.debug_fail_append_part;
SELECT pg_temp.after('cp');
SELECT pg_temp.chain_len('cp_bm') AS pages_after_shared_part0_and_neighbours;
SELECT * FROM pg_temp.check('cp');
SELECT * FROM pg_temp.seal_check('cp');

-- (b) After two records of three; nothing follows, so the walk ends on the open document.
-- Then the same row inserted again, without the lever: found once, with the control's
-- score once the control holds it too (7).
SELECT pg_temp.pair('c2');
SELECT pg_temp.before('c2');
SELECT pg_temp.after('c2');
SET bm25_native.debug_fail_append_part = 2;
INSERT INTO c2 VALUES (9, pg_temp.frag(1500));
RESET bm25_native.debug_fail_append_part;
SELECT * FROM pg_temp.check('c2');
SELECT pg_temp.put('c2', 9, pg_temp.frag(1500));
SELECT count(*) AS reinserted_found_pending FROM c2 WHERE body @@@ 'w1490';
SELECT * FROM pg_temp.check('c2');
SELECT * FROM pg_temp.seal_check('c2');
SELECT count(*) AS reinserted_found_sealed FROM c2 WHERE body @@@ 'w1490';

-- (c) After six records of eight, followed at once by a second fragment (5: two in a
-- row), then the neighbours.
SELECT pg_temp.pair('cm');
SELECT pg_temp.before('cm');
SET bm25_native.debug_fail_append_part = 6;
INSERT INTO cm VALUES (9, pg_temp.frag(4000));
SET bm25_native.debug_fail_append_part = 1;
INSERT INTO cm VALUES (10, pg_temp.frag(1500));
RESET bm25_native.debug_fail_append_part;
SELECT pg_temp.after('cm');
SELECT pg_temp.chain_len('cm_bm') AS pages;
SELECT * FROM pg_temp.check('cm');
SELECT * FROM pg_temp.seal_check('cm');

-- (d) A split entry cut between two pieces: 'gamma' 30,000 times is four pieces, each
-- alone in its record. Stopped before record 3, the last record on disk is a maximal
-- piece that opened with a continuation (TERM_CONT) and expects another. Last on the
-- chain at the seal, so the drain meets it at the end of its walk.
SELECT pg_temp.pair('cs');
SELECT pg_temp.before('cs');
SELECT pg_temp.after('cs');
SET bm25_native.debug_fail_append_part = 2;
INSERT INTO cs VALUES (9, trim(repeat('gamma ', 30000)) || ' tail');
RESET bm25_native.debug_fail_append_part;
SELECT min_read_version AS floor_after_split_fragment FROM bm25_stats('cs_bm');
SELECT pg_temp.flagval(pg_temp.flags_at('cs_bm', pg_temp.chain_len('cs_bm')::int - 1))
         AS last_record_flags;
SELECT * FROM pg_temp.check('cs');
SELECT * FROM pg_temp.seal_check('cs');

-- (e) Two fields, cut where field b's entries are wholly in the missing part. Per-field N
-- and length (bm25_debug_field_stats) and field-scoped scores must equal the control.
CREATE TABLE cf (id int, a text, b text) WITH (autovacuum_enabled = off);
CREATE TABLE cf_c (id int, a text, b text) WITH (autovacuum_enabled = off);
CREATE INDEX cf_bm ON cf USING bm25_native (a, b) INCLUDE (id) WITH (key_field = 'id');
CREATE INDEX cf_c_bm ON cf_c USING bm25_native (a, b) INCLUDE (id) WITH (key_field = 'id');
INSERT INTO cf VALUES (1, 'alpha rho', 'beta zeta'), (2, 'sigma', 'beta beta tau');
INSERT INTO cf_c VALUES (1, 'alpha rho', 'beta zeta'), (2, 'sigma', 'beta beta tau');
SET bm25_native.debug_fail_append_part = 1;
INSERT INTO cf VALUES (9, 'alpha ' || pg_temp.words('wa', 1500), 'beta zeta');
RESET bm25_native.debug_fail_append_part;
INSERT INTO cf VALUES (3, 'alpha alpha', 'zeta');
INSERT INTO cf_c VALUES (3, 'alpha alpha', 'zeta');
INSERT INTO qs VALUES
  ('f_a_alpha', 'a', bm25_term('a', 'alpha')),
  ('f_b_beta',  'a', bm25_term('b', 'beta')),
  ('f_b_zeta',  'a', bm25_term('b', 'zeta')),
  ('f_both',    'a', bm25_boolean(should => ARRAY[bm25_term('a', 'alpha'),
                                                 bm25_term('b', 'zeta')]));
SELECT field_id, ndocs_field, total_len_field FROM bm25_debug_field_stats('cf_bm') ORDER BY field_id;
SELECT * FROM pg_temp.check('cf', '^f_');
SELECT * FROM pg_temp.seal_check('cf', '^f_');

-- ---------------------------------------------------------------- 5. an invalidated part
-- A COMMITTED three-record document whose middle part's page alone is invalidated (no
-- ordinary path does that -- VACUUM invalidates every record of a TID -- so this stands
-- for a damaged chain): part 0 is open, and the next record has an invalidated TID, so
-- the document is abandoned, its last part is never decoded, and the seal drops it as
-- sql/92 drops a stranded continuation. Before the seal the row is still
-- returned from its part 0 (the scorer and the collector emit TIDs, and this one is live),
-- so the pending answers are compared without it; the statistics already exclude it.
SELECT pg_temp.pair('iv');
SELECT pg_temp.before('iv');
INSERT INTO iv VALUES (9, pg_temp.frag(1500));
SELECT pg_temp.after('iv');
SELECT bm25_debug_pending_invalidate_page('iv_bm', bm25_debug_pending_nth_page('iv_bm', 2)::int)
         AS middle_part_invalidated;
SELECT * FROM pg_temp.check('iv', '^[bp]_', 9);
SELECT * FROM pg_temp.seal_check('iv', '^[bp]_', 9);
-- The same for a split entry: invalidating the second piece leaves the third, which opens
-- with TERM_CONT, after an abandoned document. It is not decoded, so its continuation is
-- never checked against the first piece, and the seal raises nothing. Phrases are in the
-- comparison (issue #398): the phrase stash meets the invalidated second piece right
-- after the first, a piece of the same term, and compared the two records' TIDs before
-- testing the second one's validity, which tripped ItemPointerEquals' assertion on an
-- assert build. It now skips an invalidated record before comparing anything, so the
-- third piece is stashed as a stranded continuation, unchecked, and the fourth is checked
-- against the third. Before the seal the live row is still found by a phrase across its
-- last two pieces, which follow the gap: a broader form of ADR 0132's residual, which
-- names only part 0, since the TID-emitting walkers also read the parts after an
-- invalidated one. The seal drops the row.
SELECT pg_temp.pair('it');
SELECT pg_temp.before('it');
INSERT INTO it VALUES (9, trim(repeat('gamma ', 30000)) || ' tail');
SELECT pg_temp.after('it');
SELECT bm25_debug_pending_invalidate_page('it_bm', bm25_debug_pending_nth_page('it_bm', 2)::int)
         AS second_piece_invalidated;
SELECT * FROM pg_temp.check('it', '^[bp]_', 9);
SELECT count(*) AS gamma_tail_found_pending
  FROM pg_temp.ranked('it', 'body', bm25_phrase('body', 'gamma tail')) r WHERE r.id = 9;
SELECT * FROM pg_temp.seal_check('it', '^[bp]_', 9);
SELECT count(*) AS gamma_tail_found_sealed
  FROM pg_temp.ranked('it', 'body', bm25_phrase('body', 'gamma tail')) r WHERE r.id = 9;

-- ---------------------------------------------------------------- 6. a savepoint
-- The failed insert inside a savepoint whose transaction then commits other rows: those
-- rows are found and counted, the fragment is not.
SELECT pg_temp.pair('sv');
SELECT pg_temp.before('sv');
BEGIN;
INSERT INTO sv VALUES (2, 'alpha delta zzq1 zzq2 tail');
SAVEPOINT s1;
SET LOCAL bm25_native.debug_fail_append_part = 1;
INSERT INTO sv VALUES (9, pg_temp.frag(1500));
ROLLBACK TO SAVEPOINT s1;
RESET bm25_native.debug_fail_append_part;
INSERT INTO sv VALUES (3, 'beta gamma gamma zzq3 lead');
COMMIT;
INSERT INTO sv_c VALUES (2, 'alpha delta zzq1 zzq2 tail'), (3, 'beta gamma gamma zzq3 lead');
SELECT array_agg(id ORDER BY id) AS committed_rows_found
  FROM sv WHERE body @@@ bm25_wildcard('body', 'zzq*');
SELECT * FROM pg_temp.check('sv');
SELECT * FROM pg_temp.seal_check('sv');

-- ---------------------------------------------------------------- 8. VACUUM before the seal
-- The failed insert's heap tuple is dead, so VACUUM invalidates the fragment's records
-- like any dead document's; the statistics still equal the control, and the seal succeeds.
SELECT pg_temp.pair('vc');
SELECT pg_temp.before('vc');
SET bm25_native.debug_fail_append_part = 2;
INSERT INTO vc VALUES (9, pg_temp.frag(1500));
RESET bm25_native.debug_fail_append_part;
SELECT pg_temp.after('vc');
VACUUM vc;
VACUUM vc_c;
SELECT * FROM pg_temp.check('vc');
SELECT * FROM pg_temp.seal_check('vc');

-- ---------------------------------------------------------------- the lever itself
-- PGC_SUSET, and inert at 0: a role that is not a superuser cannot set it.
CREATE ROLE bm25_160_user NOLOGIN;
SET ROLE bm25_160_user;
SET bm25_native.debug_fail_append_part = 1;
RESET ROLE;
DROP ROLE bm25_160_user;
SHOW bm25_native.debug_fail_append_part;

RESET bm25_native.seal_threshold;
RESET enable_seqscan;
DROP TABLE mk, mk_c, ea, ea_c, cp, cp_c, c2, c2_c, cm, cm_c, cs, cs_c, cf, cf_c,
           iv, iv_c, it, it_c, sv, sv_c, vc, vc_c;
DROP EXTENSION bm25_native;
