-- 153_cjk_match: matching, ranking, phrases, terms and wildcards over a tokenizer = 'cjk'
-- index, and the off-index divergence (design spec 2026-12-17, section 4.2).
--
-- The index is built over rows 1-10 and rows 11-13 are inserted afterwards, so the first
-- pass reads a segment plus the pending list; bm25_seal then moves everything into
-- segments and the second pass must answer identically. Query text is analyzed by the
-- index's own analyzer, so a query is OR over its bigrams (@@@), BM25 over them (&@@),
-- and a quoted phrase is a run of consecutive single-token slots.
--
-- Pinned residuals, deliberately (the design's N1-N3): a one-character query matches
-- only a one-character run, so query 13 misses rows 9 and 13; the phrase of query 9
-- matches row 6, whose two bigrams sit at consecutive positions across a separator,
-- which does not prove adjacency; the unquoted query 8 also returns row 5, which holds
-- only one of its two bigrams; the wildcard of query 15 misses row 13, whose only term is
-- a bigram ending in the character, not beginning with it.
--
-- Wildcards (R28): under 'cjk' the pattern is width-folded before it is globbed, so a
-- halfwidth prefix finds fullwidth terms, and a pattern no one- or two-character CJK term
-- can match (three CJK characters anywhere in it, or CJK beside a word character) is an
-- ERROR rather than an empty result. A term query keeps its one-term rule: two CJK
-- characters are one bigram, four are three. This header stays 7-bit so the skip below
-- works under any client encoding.
SELECT getdatabaseencoding() <> 'UTF8' AS skip_test \gset
\if :skip_test
\quit
\endif
SET client_encoding = 'UTF8';
CREATE EXTENSION bm25_native;
SET enable_seqscan = off;

CREATE TABLE cm (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO cm VALUES
    (1, '全文検索は便利です'), (2, '中文分词很重要'), (3, '한국어 검색 엔진'),
    (4, '東京都に住んでいます'), (5, '京都は古い町です'), (6, '東京、京都、大阪を旅行した'),
    (7, 'PostgreSQLの全文検索'), (8, '猫 と 犬'), (9, '黒猫がいる'),
    (10, 'ＰｏｓｔｇｒｅＳＱＬ入門');
CREATE INDEX cm_bm ON cm USING bm25_native (body) WITH (tokenizer = 'cjk');
INSERT INTO cm VALUES (11, 'ｶﾞｲﾄﾞﾌﾞｯｸ'), (12, 'ガイドブックを読む'), (13, '白猫');

-- The queries run as literals through EXECUTE so each one is planned as an index
-- condition, exactly as the same statement typed at psql would be.
CREATE FUNCTION pg_temp.ids(rhs text) RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE r int[];
BEGIN
    EXECUTE format('SELECT array_agg(id ORDER BY id) FROM cm WHERE body @@@ %s', rhs) INTO r;
    RETURN r;
END $$;
CREATE FUNCTION pg_temp.ranked(rhs text) RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE r int[];
BEGIN
    EXECUTE format('SELECT array_agg(id) FROM (SELECT id FROM cm WHERE body @@@ %s '
                   'ORDER BY body &@@ %s) s', rhs, rhs) INTO r;
    RETURN r;
END $$;
-- The error rows run inside the pass too, so both passes are held to the same
-- outcome. The handler reports the error rather than hiding it: the SQLSTATE and message
-- are the row's output, so a different error, or none, is a diff.
CREATE FUNCTION pg_temp.outcome(rhs text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    PERFORM pg_temp.ids(rhs);
    RETURN 'no error';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ': ' || SQLERRM;
END $$;
CREATE FUNCTION pg_temp.pass()
RETURNS TABLE (n int, query text, ids int[], ranked int[], error text)
LANGUAGE sql AS $$
    SELECT n, q, CASE WHEN NOT e THEN pg_temp.ids(q) END,
           CASE WHEN rk THEN pg_temp.ranked(q) END,
           CASE WHEN e THEN pg_temp.outcome(q) END
    FROM (VALUES
        (1, $q$'検索'$q$, true, false),
        (2, $q$'中文'$q$, false, false),
        (3, $q$'한국'$q$, false, false),
        (4, $q$'postgresql'$q$, false, false),
        (5, $q$'PostgreSQL 検索'$q$, true, false),
        (6, $q$'ガイド'$q$, false, false),
        (7, $q$'ｶﾞｲﾄﾞ'$q$, false, false),
        (8, $q$'東京都'$q$, true, false),
        (9, $q$'"東京都"'$q$, false, false),
        (10, $q$'"全文検索"'$q$, false, false),
        (11, $q$bm25_phrase('body', '全文検索')$q$, false, false),
        (12, $q$'"ガイドブック"'$q$, false, false),
        (13, $q$'猫'$q$, false, false),
        (14, $q$bm25_term('body', '検索')$q$, false, false),
        (15, $q$bm25_wildcard('body', '猫*')$q$, false, false),
        (16, $q$bm25_wildcard('body', '検索*')$q$, false, false),
        (17, $q$bm25_wildcard('body', 'ｶﾞ*')$q$, false, false),
        (18, $q$bm25_term('body', '全文検索')$q$, false, true),
        (19, $q$bm25_wildcard('body', '全文検*')$q$, false, true),
        (20, $q$bm25_wildcard('body', '検a*')$q$, false, true),
        (21, $q$bm25_wildcard('body', 'ＰＯＳＴ*')$q$, false, false),
        (22, $q$bm25_wildcard('body', '猫*犬')$q$, false, false),
        (23, $q$bm25_wildcard('body', '全*文*検')$q$, false, true),
        (24, $q$bm25_wildcard('body', '猫＊')$q$, false, false),
        (25, $q$bm25_boolean(must => ARRAY[bm25_boost(2, bm25_wildcard('body', '猫＊'))])$q$, false, false),
        (26, $q$bm25_wildcard('body', 'ＡＢ＊')$q$, false, true)
    ) v(n, q, rk, e)
    ORDER BY n
$$;

-- Both shapes are index scans, not a seqscan re-analyzing the heap.
EXPLAIN (COSTS OFF) SELECT id FROM cm WHERE body @@@ '検索';
EXPLAIN (COSTS OFF) SELECT id FROM cm WHERE body @@@ '検索' ORDER BY body &@@ '検索';

-- Pass 1: segment + pending list.
CREATE TEMP TABLE pass1 AS SELECT * FROM pg_temp.pass();
SELECT query, ids, ranked, error FROM pass1 ORDER BY n;

-- Pass 2: everything sealed into segments.
SELECT bm25_seal('cm_bm') IS NOT NULL AS sealed;
CREATE TEMP TABLE pass2 AS SELECT * FROM pg_temp.pass();
SELECT query, ids, ranked, error FROM pass2 ORDER BY n;
SELECT NOT EXISTS (SELECT n, query, ids, ranked, error FROM pass1
                   EXCEPT SELECT n, query, ids, ranked, error FROM pass2)
   AND NOT EXISTS (SELECT n, query, ids, ranked, error FROM pass2
                   EXCEPT SELECT n, query, ids, ranked, error FROM pass1)
   AND (SELECT count(*) FROM pass1) = 26 AND (SELECT count(*) FROM pass2) = 26
   AS passes_agree;

-- The impossible-pattern error in full, with its detail and hint.
SELECT id FROM cm WHERE body @@@ bm25_wildcard('body', '全文検*');

-- A fullwidth asterisk folds to '*' and so becomes a wildcard: the star cap counts it. The
-- detail says so, because only one star is visible as ASCII.
SET bm25_native.wildcard_max_stars = 1;
SELECT id FROM cm WHERE body @@@ bm25_wildcard('body', '猫*＊');
RESET bm25_native.wildcard_max_stars;

-- The parse-time checks judge the folded pattern (#377). bm25_debug_query_parse parses and
-- never reaches the expander, so an error here is parse's own: the fullwidth star is the
-- pattern's star and counts against the cap, and the two fullwidth letters are two bytes of
-- prefix, not six. The length cap is the exception: it bounds the pattern as written, so
-- seven bytes that fold to four are refused at five.
SELECT bm25_debug_query_parse('cm_bm', bm25_wildcard('body', '猫＊'));
SELECT bm25_debug_query_parse('cm_bm', bm25_wildcard('body', 'ＡＢ*'));
SET bm25_native.wildcard_max_stars = 1;
SELECT bm25_debug_query_parse('cm_bm', bm25_wildcard('body', '猫*＊'));
SELECT bm25_debug_query_flatten('cm_bm', bm25_wildcard('body', '猫＊＊'));
RESET bm25_native.wildcard_max_stars;
SET bm25_native.wildcard_max_pattern_length = 5;
SELECT bm25_debug_query_parse('cm_bm', bm25_wildcard('body', 'ｶﾞ*'));
RESET bm25_native.wildcard_max_pattern_length;

-- Residual: &@@ with no ranked scan behind it validates the tree with no index, hence no
-- tokenizer, and keeps the raw-byte checks. The index accepts '猫＊' in the same statement's
-- WHERE (the count), but projecting the distance without ORDER BY refuses it; ranking by it
-- works. In the other direction 'ＡＢ*' passes there and projects the off-index distance.
SELECT count(*) FROM cm WHERE body @@@ bm25_wildcard('body', '猫＊');
SELECT id, body &@@ bm25_wildcard('body', '猫＊') AS dist FROM cm
 WHERE body @@@ bm25_wildcard('body', '猫＊');
SELECT count(*) AS ranked_rows, bool_and(dist < 'Infinity') AS all_finite
  FROM (SELECT body &@@ bm25_wildcard('body', '猫＊') AS dist FROM cm
         WHERE body @@@ bm25_wildcard('body', '猫＊')
         ORDER BY body &@@ bm25_wildcard('body', '猫＊') OFFSET 0) s;
SELECT body &@@ bm25_wildcard('body', 'ＡＢ*') AS dist FROM cm WHERE id = 1;

-- The snippet glob takes the same width fold as the expander, so a halfwidth pattern
-- marks the fullwidth-folded bigram it matched, in both spellings of the text.
SELECT id, bm25_snippet(body) FROM cm
 WHERE body @@@ bm25_wildcard('body', 'ｶﾞ*')
 ORDER BY body &@@ bm25_wildcard('body', 'ｶﾞ*');

-- Off the index (R30): with index scans disabled, @@@ is a Filter evaluated by
-- bm25_match(text, text), which analyzes english/standard and compares whole runs, so
-- '検索' matches nothing there although the index path returns rows 1 and 7. A
-- documented, deliberate divergence; this pins it.
SET enable_seqscan = on;
SET enable_indexscan = off;
EXPLAIN (COSTS OFF) SELECT id FROM cm WHERE body @@@ '検索';
SELECT count(*) AS offindex_hits FROM cm WHERE body @@@ '検索';
RESET enable_indexscan;
SET enable_seqscan = off;
SELECT array_agg(id ORDER BY id) AS index_ids FROM cm WHERE body @@@ '検索';

-- Control: the same rows under the default tokenizer index '検索' nowhere, because every
-- unspaced CJK clause is a single term there.
CREATE TABLE cm_std (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO cm_std SELECT id, body FROM cm;
CREATE INDEX cm_std_bm ON cm_std USING bm25_native (body);
SELECT count(*) AS standard_hits FROM cm_std WHERE body @@@ '検索';
-- The impossible-pattern rule is the 'cjk' tokenizer's alone: on a standard index the
-- same pattern is globbed as it always was, and finds row 1, whose whole-run term
-- begins with those three characters.
SELECT array_agg(id ORDER BY id) AS standard_wildcard_ids FROM cm_std
 WHERE body @@@ bm25_wildcard('body', '全文検*');
-- So is the fold before the parse-time checks: on a standard index they read the bytes as
-- written, so a fullwidth star is an ordinary character (no star; not counted against the
-- cap) and fullwidth letters are three bytes of prefix each.
SELECT id FROM cm_std WHERE body @@@ bm25_wildcard('body', '猫＊');
SELECT bm25_debug_query_parse('cm_std_bm', bm25_wildcard('body', 'ＡＢ*'));
SET bm25_native.wildcard_max_stars = 1;
SELECT bm25_debug_query_parse('cm_std_bm', bm25_wildcard('body', '猫*＊'));
SELECT count(*) AS standard_fullwidth_star FROM cm_std
 WHERE body @@@ bm25_wildcard('body', '猫*＊');
RESET bm25_native.wildcard_max_stars;

-- Limits (R16). The long rows cycle through 20,000 distinct ideographs so that no bigram
-- repeats more than a few times. 60,000 characters are 59,999 bigrams, comfortably
-- accepted; 1,100,000 are 1,099,999 bigrams, over the 1,048,575-token document ceiling
-- (ADR 0133), and fail with the two existing messages at INSERT and at CREATE INDEX. So
-- the largest CJK document is 1,048,576 characters of ideographs.
CREATE TABLE cl (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
CREATE INDEX cl_bm ON cl USING bm25_native (body) WITH (tokenizer = 'cjk');
INSERT INTO cl SELECT 1, string_agg(chr(19968 + g % 20000), '' ORDER BY g)
    FROM generate_series(1, 60000) g;
SELECT id FROM cl WHERE body @@@ (chr(19969) || chr(19970));
INSERT INTO cl SELECT 2, string_agg(chr(19968 + g % 20000), '' ORDER BY g)
    FROM generate_series(1, 1100000) g;
CREATE TABLE cl_build (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO cl_build SELECT 1, string_agg(chr(19968 + g % 20000), '' ORDER BY g)
    FROM generate_series(1, 1100000) g;
CREATE INDEX cl_build_bm ON cl_build USING bm25_native (body) WITH (tokenizer = 'cjk');
-- A CJK phrase run is limited to 65 characters: 70 give 69 bigrams, over the 64-term
-- phrase cap, with its existing error.
SELECT id FROM cl WHERE body @@@ ('"' || repeat(chr(19968), 70) || '"');

RESET enable_seqscan;
DROP TABLE cm;
DROP TABLE cm_std;
DROP TABLE cl;
DROP TABLE cl_build;
DROP EXTENSION bm25_native;
