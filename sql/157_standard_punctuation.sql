-- 157_standard_punctuation: which non-ASCII characters separate words under
-- tokenizer = 'standard' in a UTF8 database (#375, analyzer revision 7, ADR 0130).
--
-- Before revision 7 every multibyte character was a word character, so a curly quote or a
-- dash was stored inside the term beside it and a query for the bare word missed the row.
-- Now a character separates when the 'cjk' classifier's table calls it a separator; in
-- U+0080-U+00FF that is every character but a letter. Everything else still joins: letters
-- and marks of every script, CJK characters, the zero-width joiners, fullwidth letters and
-- digits (stored as written; only 'cjk' folds width).
--
-- Other encodings keep the old rule; t/026 and t/039 cover them. In any encoding but UTF8
-- this suite skips (the alternative expected file). The test data folds the same under C
-- and C.UTF-8, so the folding-collation CI job shares the expected output.
SELECT getdatabaseencoding() <> 'UTF8' AS skip_test \gset
\if :skip_test
\quit
\endif
SET client_encoding = 'UTF8';
CREATE EXTENSION bm25_native;

-- stopwords = 'none', so that a short fragment (the t of don't) stays visible.
CREATE FUNCTION pg_temp.t(x text, tok text DEFAULT 'standard') RETURNS text[]
    LANGUAGE sql AS $$ SELECT bm25_debug_tokenize(x, tok, 'none', 'english') $$;
CREATE FUNCTION pg_temp.p(x text) RETURNS int[]
    LANGUAGE sql AS $$ SELECT bm25_debug_analyze_positions(x, 'standard', 'none', 'english') $$;

-- ------------------------------------------------------------------ separators
-- A separator leaves no gap in the positions, exactly as an ASCII one does not.
SELECT what, pg_temp.t(x) AS tokens, pg_temp.p(x) AS positions
FROM (VALUES
    (1, 'curly double quotes', '“quoted” word'),
    (2, 'curly apostrophe', 'John’s hat'),
    (3, 'em dash, en dash', 'word—dash–end'),
    (4, 'ellipsis', 'wait…what'),
    (5, 'CJK punctuation', '東京、京都。「大阪」'),
    (6, 'ideographic space', 'one' || U&'\3000' || 'two'),
    (7, 'fullwidth punctuation', 'one，two！three'),
    (8, 'no-break space', 'one' || U&'\00A0' || 'two'),
    (9, 'guillemets', '«one»two'),
    (10, 'middle dot', 'one·two'),
    (11, 'inverted marks', '¿one? ¡two!'),
    (12, 'zero width space', 'one' || U&'\200B' || 'two')
) v(n, what, x) ORDER BY n;

-- Text that is only punctuation yields no term.
SELECT pg_temp.t('— “…” 、。') AS nothing;

-- A curly apostrophe now analyzes exactly as the ASCII one always has.
SELECT pg_temp.t('don’t') = pg_temp.t('don''t') AS same_terms,
       pg_temp.p('don’t') = pg_temp.p('don''t') AS same_positions;

-- ------------------------------------------------------------- word characters
-- Each is one term, the same bytes the text holds. ZWJ and ZWNJ sit inside Indic and
-- Persian words and emoji sequences; fullwidth letters and digits are not width-folded.
SELECT what, pg_temp.t(x) = ARRAY[x] AS one_whole_term
FROM (VALUES
    (1, 'accented Latin', 'café'),
    (2, 'sharp s', 'straße'),
    (3, 'Cyrillic', 'москва'),
    (4, 'Han clause', '全文検索'),
    (5, 'ZWJ', 'ab' || U&'\200D' || 'cd'),
    (6, 'ZWNJ', 'ab' || U&'\200C' || 'cd'),
    (7, 'fullwidth letters', 'ａｂｃ'),
    (8, 'fullwidth digits', '１２３'),
    (9, 'ordinal indicators', '1ª2º'),
    (10, 'decomposed accent', 'cafe' || U&'\0301')
) v(n, what, x) ORDER BY n;

-- --------------------------------------------------------------- whole ranges
-- The U+0080-U+00FF characters that separate, spelled out: every control, sign and
-- punctuation mark, and no letter. t/026 compares the same range, under both tokenizers,
-- with a LATIN1 database.
SELECT to_hex(min(cp)) AS lo, to_hex(max(cp)) AS hi
FROM (SELECT cp, cp - row_number() OVER (ORDER BY cp) AS grp
      FROM generate_series(128, 255) cp
      WHERE cardinality(pg_temp.t('x' || chr(cp) || 'y')) = 2) s
GROUP BY grp ORDER BY min(cp);

-- The two tokenizers share one separator table, so they must split at the same
-- characters. Between x and y a separator gives two terms under 'cjk', a word
-- character one, and a CJK character three; 'standard' must give two where 'cjk' does and
-- one everywhere else. All of the BMP above ASCII but the surrogates. The separator count
-- is pinned because moving a separator range changes 'standard' terms, which is a
-- BM25_ANALYZER_REVISION bump as well as a BM25_CJK_REVISION one.
SELECT count(*) FILTER (WHERE std = 2) AS separators,
       count(*) FILTER (WHERE (std = 2) IS DISTINCT FROM (cjk = 2)
                           OR std NOT IN (1, 2)) AS disagreements
FROM (SELECT cp, cardinality(pg_temp.t('x' || chr(cp) || 'y')) AS std,
             cardinality(pg_temp.t('x' || chr(cp) || 'y', 'cjk')) AS cjk
      FROM generate_series(128, 65535) cp
      WHERE cp NOT BETWEEN 55296 AND 57343 OFFSET 0) s;

-- ---------------------------------------------------------------- the index path
CREATE TABLE sp (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO sp VALUES
    (1, 'a “quoted” remark'),
    (2, 'that is John’s hat'),
    (3, 'a word—dash pair'),
    (4, 'a word well before a dash'),
    (5, 'unrelated café row'),
    (6, 'ab' || U&'\200D' || 'cd joined');
CREATE INDEX sp_bm ON sp USING bm25_native (body);
SET enable_seqscan = off;
SET enable_bitmapscan = off;

-- The stored dictionary, so this is what the index holds and not what a filter recomputes.
SELECT array_agg(term ORDER BY term COLLATE "C") AS terms
FROM bm25_debug_terms('sp_bm'::regclass)
WHERE term ~ '(quot|john|dash|word|—|“)';

SELECT 'quoted' AS query, array_agg(id ORDER BY id) AS ids FROM sp WHERE body @@@ 'quoted'
UNION ALL
SELECT '“quoted”', array_agg(id ORDER BY id) FROM sp WHERE body @@@ '“quoted”'
UNION ALL
SELECT 'john', array_agg(id ORDER BY id) FROM sp WHERE body @@@ 'john'
UNION ALL
SELECT 'café', array_agg(id ORDER BY id) FROM sp WHERE body @@@ 'café'
UNION ALL
SELECT 'ab (half of a ZWJ word)', array_agg(id ORDER BY id) FROM sp WHERE body @@@ 'ab';

-- A phrase spans the dash; row 4 has both words, but not adjacent.
SELECT array_agg(id ORDER BY id) AS phrase_across_dash FROM sp WHERE body @@@ '"word dash"';
SELECT array_agg(id ORDER BY id) AS dash_in_the_phrase FROM sp WHERE body @@@ '"word—dash"';

-- Ranked path, and a row added after the build.
INSERT INTO sp VALUES (7, '“quoted” again');
SELECT array_agg(id ORDER BY id) AS ranked
FROM (SELECT id FROM sp WHERE body @@@ 'quoted' ORDER BY body &@@ 'quoted' LIMIT 10) s;

-- The query forms that change with the terms. A single-term builder refuses text that is
-- now two words; a wildcard is matched against stored terms, none of which starts with a
-- quote any more.
SELECT count(*) FROM sp WHERE body @@@ bm25_term('body', 'word—dash');
SELECT array_agg(id ORDER BY id) AS term_with_quotes
FROM sp WHERE body @@@ bm25_term('body', '“quoted”');
SELECT count(*) AS quote_prefix FROM sp WHERE body @@@ bm25_wildcard('body', '“quot*');
SELECT count(*) AS bare_prefix FROM sp WHERE body @@@ bm25_wildcard('body', 'quot*');

-- The highlight covers the word and not its quotes.
SELECT id, bm25_snippet(body, '[', ']', 60) AS snippet
FROM sp WHERE body @@@ 'quoted' ORDER BY body &@@ 'quoted', id;

-- The same Latin-1 separators under 'cjk': a word or a CJK run ends at one.
DROP INDEX sp_bm;
TRUNCATE sp;
INSERT INTO sp VALUES
    (1, '«全文検索» one·two'),
    (2, '東京' || U&'\00A0' || '京都'),
    (3, 'aaaa«bbbb 大阪 cccc»dddd');
CREATE INDEX sp_bm ON sp USING bm25_native (body) WITH (tokenizer = 'cjk');
SELECT array_agg(term ORDER BY term COLLATE "C") AS cjk_terms
FROM bm25_debug_terms('sp_bm'::regclass);
SELECT array_agg(id ORDER BY id) AS beside_guillemet FROM sp WHERE body @@@ '検索';
SELECT array_agg(id ORDER BY id) AS beside_middle_dot FROM sp WHERE body @@@ 'two';
-- A separator in a wildcard pattern is not a literal that makes it impossible: the pattern
-- matches nothing, as one with an ASCII or CJK separator does, and is not an error.
SELECT count(*) AS latin1_separator FROM sp WHERE body @@@ bm25_wildcard('body', '検«*');
SELECT count(*) AS cjk_separator FROM sp WHERE body @@@ bm25_wildcard('body', '検、*');
-- An excerpt edge may fall beside one, so context that ends there is kept.
SELECT bm25_snippet(body, '[', ']', 12) AS edge_at_guillemet
FROM sp WHERE body @@@ '大阪' ORDER BY body &@@ '大阪' LIMIT 1;

DROP TABLE sp;
DROP EXTENSION bm25_native;
