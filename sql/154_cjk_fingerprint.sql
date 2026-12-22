-- 154_cjk_fingerprint: the analyzer fingerprint and its gates under tokenizer = 'cjk'
-- (design spec 2026-12-17, section 4.3).
--
-- 'cjk' moves fingerprint component 4 (tokenizer_type = 1) and appends component 8, a
-- hash of the 'cjk' path's own revision and of what its character layer does. A
-- 'standard' index's fingerprint is untouched by any of this (t/038 pins it to
-- literals), so switching an index between tokenizers with ALTER INDEX must trip the
-- existing gates on scan and on insert until REINDEX, in both directions.
--
-- The mismatch messages carry fingerprint values, which differ between server majors
-- (component 7 hashes the Snowball dictionary's output, and PostgreSQL 18 updated
-- Snowball). err_of masks the numbers, and the one uncatchable WARNING is shown at
-- VERBOSITY sqlstate, which prints its level and SQLSTATE and nothing else. The insert
-- WARNING's primary line is integer-free by design (sql/102), so it is shown in full.
SELECT getdatabaseencoding() <> 'UTF8' AS skip_test \gset
\if :skip_test
\quit
\endif
SET client_encoding = 'UTF8';
CREATE EXTENSION bm25_native;
SET enable_seqscan = off;

CREATE FUNCTION pg_temp.err_of(q text) RETURNS text AS $$
BEGIN
    EXECUTE q;
    RETURN 'NO ERROR RAISED';
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ' ' || regexp_replace(SQLERRM, '\m\d+\M', 'N', 'g');
END; $$ LANGUAGE plpgsql;

-- cf carries a 'cjk' index and cf_twin a default one over the same rows (spec 4.2's).
CREATE TABLE cf (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO cf VALUES
    (1, '全文検索は便利です'), (2, '中文分词很重要'), (3, '한국어 검색 엔진'),
    (4, '東京都に住んでいます'), (5, '京都は古い町です'), (6, '東京、京都、大阪を旅行した'),
    (7, 'PostgreSQLの全文検索'), (8, '猫 と 犬'), (9, '黒猫がいる'),
    (10, 'ＰｏｓｔｇｒｅＳＱＬ入門'),
    (11, 'ｶﾞｲﾄﾞﾌﾞｯｸ'), (12, 'ガイドブックを読む'), (13, '白猫');
CREATE TABLE cf_twin (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO cf_twin SELECT id, body FROM cf;
CREATE INDEX cf_bm ON cf USING bm25_native (body) WITH (tokenizer = 'cjk');
CREATE INDEX cf_twin_bm ON cf_twin USING bm25_native (body);

-- (1) The stored fingerprint is the one the gates recompute, and it is not the default
-- twin's.
SELECT bm25_debug_analyzer_fingerprint('cf_bm') = (bm25_stats('cf_bm')).analyzer_fingerprint
           AS cjk_stored_equals_recomputed,
       (bm25_stats('cf_bm')).analyzer_fingerprint
           <> (bm25_stats('cf_twin_bm')).analyzer_fingerprint AS differs_from_default;

-- (2) Switching the reloption does not re-tokenize anything, so the index is refused on
-- scan and on insert until REINDEX (ADR 0081).
ALTER INDEX cf_bm SET (tokenizer = 'standard');
SELECT pg_temp.err_of($$SELECT id FROM cf WHERE body @@@ '検索'$$) AS scan;
SELECT pg_temp.err_of($$INSERT INTO cf VALUES (14, '新しい行')$$) AS insert;

-- (5) require_analyzer_match = false turns both errors into the existing WARNING. The
-- results are wrong by definition and are not shown; the insert is rolled back so the
-- table still holds exactly the spec's rows for step 3.
ALTER INDEX cf_bm SET (require_analyzer_match = false);
\set VERBOSITY sqlstate
SELECT count(*) >= 0 AS scanned FROM cf WHERE body @@@ '検索';
\set VERBOSITY terse
BEGIN;
INSERT INTO cf VALUES (14, '新しい行');
ROLLBACK;
\set VERBOSITY default
ALTER INDEX cf_bm RESET (require_analyzer_match);

-- (3) REINDEX re-analyzes under 'standard': the stamp now equals the default twin's, and
-- unspaced CJK text is whole-run terms again.
REINDEX INDEX cf_bm;
SELECT (bm25_stats('cf_bm')).analyzer_fingerprint
           = (bm25_stats('cf_twin_bm')).analyzer_fingerprint AS equals_default_twin;
SELECT count(*) AS bigram_hits FROM cf WHERE body @@@ '検索';
SELECT id FROM cf WHERE body @@@ '全文検索は便利です';

-- (4) The reverse: a default index switched to 'cjk' is refused the same way until
-- REINDEX, after which it answers bigram queries.
ALTER INDEX cf_twin_bm SET (tokenizer = 'cjk');
SELECT pg_temp.err_of($$SELECT id FROM cf_twin WHERE body @@@ '検索'$$) AS scan;
SELECT pg_temp.err_of($$INSERT INTO cf_twin VALUES (14, '新しい行')$$) AS insert;
REINDEX INDEX cf_twin_bm;
SELECT bm25_debug_analyzer_fingerprint('cf_twin_bm')
           = (bm25_stats('cf_twin_bm')).analyzer_fingerprint AS stored_equals_recomputed;
SELECT array_agg(id ORDER BY id) AS ids FROM cf_twin WHERE body @@@ '検索';

-- (6) An unknown tokenizer is refused by the shared validator, at CREATE and at ALTER,
-- and nothing is created or stored.
CREATE INDEX cf_bad ON cf USING bm25_native (body) WITH (tokenizer = 'bigram');
ALTER INDEX cf_bm SET (tokenizer = 'bigram');
SELECT count(*) AS bad_index_created FROM pg_class WHERE relname = 'cf_bad';
SELECT reloptions FROM pg_class WHERE relname = 'cf_bm';

RESET enable_seqscan;
DROP TABLE cf;
DROP TABLE cf_twin;
DROP EXTENSION bm25_native;
