-- 156_token_limit_early_stop: analysis stops at the token ceiling (#374, TEXT-03(b)).
--
-- A document over the token ceiling used to be analyzed in full and refused afterwards,
-- and query text and the debug probes had no ceiling at all. The document ceiling is
-- 1,048,575 tokens since v10 (ADR 0133); query text and the probes keep 65,535. Under
-- tokenizer = 'cjk', where every character is a token, that let a large unspaced value
-- take 13 to 21 times its own size in backend memory before the error.
--
-- HOW AN EARLY STOP IS SEEN FROM SQL. The analysis memory is released by the same error
-- that ends the statement, so no later query can read its peak. What can be seen is
-- whether the text AFTER the ceiling was analyzed: a word over the term-length cap
-- raises a NOTICE when the analyzer reaches it, so each over-ceiling value below ends
-- with one (the "canary"). Analysis that stops at the ceiling prints the ERROR alone;
-- analysis of the whole value prints the NOTICE first. A stop at the ceiling is also the
-- memory bound, since what analysis holds is its tokens.
CREATE EXTENSION bm25_native;
SET enable_seqscan = off;
\set VERBOSITY terse
\set canary 'repeat(''z'', 3000)'

-- ------------------------------------------------------------ ingest, 'standard'
CREATE TABLE es (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX es_bm ON es USING bm25_native (body);
-- The canary works: reached, it prints, and the row is still accepted.
INSERT INTO es SELECT 1, 'x ' || :canary;
INSERT INTO es SELECT 2, repeat('x ', 1048576) || :canary;
\echo :LAST_ERROR_SQLSTATE
DROP INDEX es_bm;
TRUNCATE es;            -- row 1's canary would print here too
INSERT INTO es SELECT 2, repeat('x ', 1048576) || :canary;
CREATE INDEX es_bm ON es USING bm25_native (body);
\echo :LAST_ERROR_SQLSTATE

-- The budget is the DOCUMENT's, carried across fields on both paths: the second field
-- stops at what the first left over, not at a ceiling of its own.
CREATE TABLE em (id int, a text, b text) WITH (autovacuum_enabled = off);
CREATE INDEX em_bm ON em USING bm25_native (a, b);
INSERT INTO em SELECT 1, repeat('x ', 600000), repeat('y ', 448576) || :canary;
-- Exactly at the ceiling is accepted, one token past it is not. One repeated word per
-- field is enough since v9 wrote an oversized entry as pieces (ADR 0131); before that it
-- met the separate one-entry-per-page limit, and these rows used distinct words. An
-- over-long word is dropped, so it is not counted: the canary here prints and the row
-- goes in.
INSERT INTO em SELECT 2, repeat('p ', 600000), repeat('q ', 448575) || :canary;
INSERT INTO em SELECT 3, repeat('p ', 600000), repeat('q ', 448576);
SELECT id FROM em WHERE a @@@ 'b:q' ORDER BY id;
DROP INDEX em_bm;
TRUNCATE em;
INSERT INTO em SELECT 1, repeat('x ', 600000), repeat('y ', 448576) || :canary;
CREATE INDEX em_bm ON em USING bm25_native (a, b);
TRUNCATE em;
INSERT INTO em SELECT 2, repeat('p ', 600000), repeat('q ', 448575);
CREATE INDEX em_bm ON em USING bm25_native (a, b);
SELECT id FROM em WHERE a @@@ 'b:q' ORDER BY id;

-- ------------------------------------------------------- query text, 'standard'
-- Every route from query text to the analyzer has the same cap and the same error.
DROP TABLE es;
CREATE TABLE es (id int, body text) WITH (autovacuum_enabled = off);
INSERT INTO es VALUES (1, 'alpha beta'), (2, 'gamma');
CREATE INDEX es_bm ON es USING bm25_native (body);
SELECT repeat('alpha ', 65536) || :canary AS over \gset
\set VERBOSITY default
SELECT id FROM es WHERE body @@@ :'over';
\echo :LAST_ERROR_SQLSTATE
\set VERBOSITY terse
-- The ranked scan: through WAND, through the exhaustive builder, and with a different
-- WHERE query, which is ranked by the exhaustive builder under its filter.
SELECT id FROM es WHERE body @@@ :'over' ORDER BY body &@@ :'over' LIMIT 1;
SET bm25_native.wand_top_k = 0;
SELECT id FROM es WHERE body @@@ :'over' ORDER BY body &@@ :'over' LIMIT 1;
RESET bm25_native.wand_top_k;
SELECT id FROM es WHERE body @@@ 'alpha' ORDER BY body &@@ :'over' LIMIT 1;
SELECT id FROM es WHERE body @@@ bm25_match_terms('body', :'over');
SELECT id FROM es WHERE body @@@ bm25_term('body', :'over');
SELECT id FROM es WHERE body @@@ bm25_boolean(must => ARRAY[
    bm25_term('body', 'alpha'), bm25_match_terms('body', :'over')]);
-- Off the index, bm25_match(text, text) caps its query side only: its left-hand side is
-- a column value, which need not be in any bm25 index.
SELECT bm25_match('alpha', :'over');
SELECT bm25_match(repeat('alpha ', 65537), 'alpha') AS long_document_still_matches;
-- At the cap a query is still answered.
SELECT id FROM es WHERE body @@@ repeat('alpha ', 65535);

-- ------------------------------------------------------------ the debug functions
SELECT count(*) FROM bm25_debug_rank('es_bm', :'over');
SELECT count(*) FROM bm25_debug_wand_rank('es_bm', :'over', 5);
SELECT docs_scored FROM bm25_wand_stats('es_bm', :'over', 5);
SELECT cardinality(bm25_debug_tokenize(:'over'));
SELECT cardinality(bm25_debug_tokenize(:'over', 'standard', 'default', 'english'));
SELECT cardinality(bm25_debug_analyze_positions(:'over', 'standard', 'default', 'english'));
-- stopwords = none keeps a stoplist word through an emit site of its own.
SELECT cardinality(bm25_debug_tokenize(repeat('the ', 65536) || :canary,
                                       'standard', 'none', 'english'));
SELECT cardinality(bm25_debug_tokenize(repeat('alpha ', 65535))) AS at_cap,
       cardinality(bm25_debug_tokenize(repeat('the ', 65535), 'standard', 'none', 'english'))
           AS at_cap_stopwords_none;

-- ------------------------------------------------------------- the snippet's field text
-- bm25_snippet's first argument is any text expression, not only a stored column, so the
-- ingest ceiling does not bound it. Over the limit it is not refused: it is highlighted
-- from its first 65,535 tokens (BM25_SNIPPET_FIELD_TOKEN_LIMIT, #399). That is a per-row
-- cost bound and not the document ceiling: a stored column may hold more, and a hit past
-- the limit is then not shown (sql/162 covers a stored one). A hit before the limit
-- shows, and no NOTICE does.
-- (LIKE, because a non-UTF8 database renders the ellipsis differently.)
SELECT bm25_snippet('alpha ' || repeat('x ', 65535) || :canary)
       LIKE '<mark>alpha</mark> x %' AS hit_before_limit
  FROM es WHERE body @@@ 'alpha' ORDER BY body &@@ 'alpha' LIMIT 1;
-- A hit only past the limit is no hit: NULL.
SELECT bm25_snippet(repeat('x ', 65535) || 'alpha ' || :canary) IS NULL AS hit_past_limit
  FROM es WHERE body @@@ 'alpha' ORDER BY body &@@ 'alpha' LIMIT 1;
-- Exactly at the limit nothing is cut: the last token is a hit, and the NOTICE shows that
-- analysis went on to the end of the value.
SELECT bm25_snippet(repeat('x ', 65534) || 'alpha ' || :canary)
       LIKE '% x <mark>alpha</mark> %' AS hit_in_last_token
  FROM es WHERE body @@@ 'alpha' ORDER BY body &@@ 'alpha' LIMIT 1;
-- The last token inside the limit still counts when there are more. The excerpt's context
-- is cut from the whole value, so an occurrence past the limit can appear in it unmarked.
SELECT bm25_snippet(repeat('x ', 65534) || 'alpha alpha ' || :canary, max_num_chars => 16)
       LIKE '% <mark>alpha</mark> alpha%' AS only_first_marked
  FROM es WHERE body @@@ 'alpha' ORDER BY body &@@ 'alpha' LIMIT 1;

-- ------------------------------------------------------------- a query tree's leaves
-- The leaves of a jsonb tree share one limit: with one each, 64 leaves could hold 64
-- times as much (#382). pg_temp.tree(n) is 40,000 tokens, a phrase of 2, the leaf of n
-- that ends in the canary, and a must_not term of 1, so n = 25532 is exactly the limit.
-- The wildcard is expanded rather than analyzed and is not charged. The last leaf is a
-- stopword: it emits nothing, so it is accepted with nothing left. The big leaves name no
-- field and the index has two: a leaf is analyzed once, not once per field.
CREATE TABLE et (id int, a text, b text) WITH (autovacuum_enabled = off);
INSERT INTO et VALUES (1, 'alpha beta', 'x'), (2, 'gamma', 'alpha'), (3, 'alpha delta', 'x'),
                      (4, 'epsilon', 'x');
CREATE INDEX et_bm ON et USING bm25_native (a, b) WITH (store_positions = true);
CREATE FUNCTION pg_temp.tree(n int) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT bm25_boolean(
        should => ARRAY[
            jsonb_build_object('match', jsonb_build_object('terms', repeat('alpha ', 40000))),
            bm25_boost(2, bm25_phrase('a', 'alpha beta')),
            bm25_wildcard('a', 'gam*'),
            jsonb_build_object('match', jsonb_build_object('terms',
                repeat('beta ', n) || repeat('z', 3000)))],
        must_not => ARRAY[bm25_term('a', 'delta'), bm25_match_terms('a', 'the')]) $$;
SELECT id FROM et WHERE a @@@ pg_temp.tree(25532) ORDER BY id;
-- One token more is refused, at the must_not term: the canary's leaf is already done.
SELECT id FROM et WHERE a @@@ pg_temp.tree(25533) ORDER BY id;
\echo :LAST_ERROR_SQLSTATE
-- Over the limit inside the canary's own leaf, analysis stops there: no NOTICE.
SELECT id FROM et WHERE a @@@ pg_temp.tree(25534) ORDER BY id;
SELECT id FROM et WHERE a @@@ pg_temp.tree(25534) ORDER BY a &@@ pg_temp.tree(25534);
-- The snippet analyzes the leaves again, must_not ones excepted, under the same limit, so
-- it works on any tree the scan accepted.
SELECT id, bm25_snippet(a) FROM et WHERE a @@@ pg_temp.tree(25532)
 ORDER BY a &@@ pg_temp.tree(25532) LIMIT 1;
-- The limit is per analysis of a tree: rescans do not add up.
SELECT g, x.id FROM generate_series(0, 2) g,
    LATERAL (SELECT id FROM et WHERE a @@@ pg_temp.tree(25532 - g)
              ORDER BY a &@@ pg_temp.tree(25532 - g) LIMIT 1) x;
-- A tree of one leaf has the whole limit, as plain text does.
SELECT count(*) FROM et WHERE a @@@ bm25_match_terms('a', repeat('alpha ', 65535));
SELECT count(*) FROM et WHERE a @@@ bm25_boost(2, bm25_match_terms('a', repeat('alpha ', 65535)));
DROP TABLE et;

DROP TABLE em;
DROP TABLE es;

-- ------------------------------------------------------------------------- 'cjk'
-- Needs a UTF8 database; elsewhere the suite ends here (the alternative expected file).
SELECT getdatabaseencoding() <> 'UTF8' AS skip_test \gset
\if :skip_test
DROP EXTENSION bm25_native;
\quit
\endif
SET client_encoding = 'UTF8';
-- A run of n characters is n - 1 bigrams, so 65,536 characters are exactly the query cap
-- and 65,537 are one token past it; 1,048,577 are one past the document ceiling. The stop
-- falls inside a single run: no run or word boundary is needed for it.
SELECT repeat('中', 65537) || ' ' || :canary AS over \gset
SELECT repeat('中', 1048577) || ' ' || :canary AS over_doc \gset
CREATE TABLE ec (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX ec_bm ON ec USING bm25_native (body) WITH (tokenizer = 'cjk');
INSERT INTO ec SELECT 1, '猫 ' || :canary;
INSERT INTO ec SELECT 2, :'over_doc';
\echo :LAST_ERROR_SQLSTATE
SELECT id FROM ec WHERE body @@@ :'over';
\echo :LAST_ERROR_SQLSTATE
SELECT id FROM ec WHERE body @@@ :'over' ORDER BY body &@@ :'over' LIMIT 1;
SELECT id FROM ec WHERE body @@@ bm25_match_terms('body', :'over');
SELECT cardinality(bm25_debug_tokenize(:'over', 'cjk', 'default', 'english'));
SELECT cardinality(bm25_debug_analyze_positions(:'over', 'cjk', 'default', 'english'));
SELECT cardinality(bm25_debug_tokenize(repeat('中', 65536), 'cjk', 'default', 'english'))
       AS at_cap;
-- The other two ways a 'cjk' token is emitted, a lone character and a word, stop too.
SELECT cardinality(bm25_debug_tokenize(repeat('中 ', 65536) || :canary,
                                       'cjk', 'default', 'english'));
SELECT cardinality(bm25_debug_tokenize(repeat('alpha ', 65536) || :canary,
                                       'cjk', 'default', 'english'));
-- The snippet's field text: before the limit, past it, and as the last token within it.
SELECT bm25_snippet('猫 ' || repeat('中', 65536) || ' ' || :canary, max_num_chars => 5)
  FROM ec WHERE body @@@ '猫' ORDER BY body &@@ '猫' LIMIT 1;
SELECT bm25_snippet(repeat('中', 65536) || ' 猫 ' || :canary) IS NULL AS hit_past_limit
  FROM ec WHERE body @@@ '猫' ORDER BY body &@@ '猫' LIMIT 1;
SELECT bm25_snippet(repeat('中', 65535) || ' 猫 ' || :canary, max_num_chars => 5)
  FROM ec WHERE body @@@ '猫' ORDER BY body &@@ '猫' LIMIT 1;
DROP INDEX ec_bm;
TRUNCATE ec;
INSERT INTO ec SELECT 2, :'over_doc';
CREATE INDEX ec_bm ON ec USING bm25_native (body) WITH (tokenizer = 'cjk');
\echo :LAST_ERROR_SQLSTATE

\set VERBOSITY default
DROP TABLE ec;
DROP EXTENSION bm25_native;
