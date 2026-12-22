-- 152_cjk_tokenize: what tokenizer = 'cjk' emits (design spec 2026-12-17, section 4.1).
--
-- Under 'cjk' the folded text is cut into runs of one class. Separators (ASCII
-- punctuation, General and CJK punctuation, the fullwidth leftovers) are dropped; a WORD
-- run goes through the 'standard' pipeline (dictionary, stoplist, case fold); a CJK run
-- of n characters emits its n - 1 overlapping bigrams, or the one character when n = 1,
-- each at its own position. Fullwidth ASCII folds to ASCII and halfwidth katakana to
-- fullwidth (composing a following voiced mark) before classification.
--
-- T(x) is bm25_debug_tokenize(x, 'cjk', 'default', 'english') and P(x) the matching
-- bm25_debug_analyze_positions. Every expected value here was derived from the design,
-- not recorded from the code. The test data is chosen so that its case fold is the same
-- under C and C.UTF-8, which is what lets the folding-collation CI job share this file.
--
-- The 'cjk' tokenizer needs a UTF8 database; in any other encoding the suite skips (the
-- alternative expected file), and t/039_cjk_encodings.pl covers the refusal.
SELECT getdatabaseencoding() <> 'UTF8' AS skip_test \gset
\if :skip_test
\quit
\endif
SET client_encoding = 'UTF8';
CREATE EXTENSION bm25_native;

CREATE FUNCTION pg_temp.t(x text, sw text DEFAULT 'default') RETURNS text[]
    LANGUAGE sql AS $$ SELECT bm25_debug_tokenize(x, 'cjk', sw, 'english') $$;
CREATE FUNCTION pg_temp.p(x text, sw text DEFAULT 'default') RETURNS int[]
    LANGUAGE sql AS $$ SELECT bm25_debug_analyze_positions(x, 'cjk', sw, 'english') $$;

-- Runs, bigrams and positions. One position per emitted token with no gaps, across
-- CJK and WORD runs alike (R11, R13); separators are dropped (R8); a lone CJK character
-- is a unigram; a class change is a run boundary.
SELECT x AS input, pg_temp.t(x) AS tokens, pg_temp.p(x) AS positions
FROM (VALUES
    (1, '全文検索は便利です 中文分词 한국어 검색 hello world'),
    (2, '你好，世界。'),
    (3, '東京、京都'),
    (4, '東京・大阪'),
    (5, 'hello' || U&'\3000' || 'world'),
    (6, '猫 と 犬'),
    (7, '第3回'),
    (8, 'PostgreSQL18は速い'),
    (9, 'ラーメン'),
    (10, '人々'),
    (11, '한국어를 배웁니다')
) v(n, x) ORDER BY n;

-- The width fold (R4, R5, R6). Fullwidth letters reach the dictionary as ASCII and are
-- stemmed and folded there; the fullwidth yen sign is not folded and separates; halfwidth
-- katakana folds and composes, so both spellings give the same bigrams; the halfwidth
-- ideographic full stop (FF61) folds to U+3002 and separates.
SELECT x AS input, pg_temp.t(x) AS tokens
FROM (VALUES
    (1, 'ＰｏｓｔｇｒｅＳＱＬは便利'),
    (2, '１２３ ￥1000'),
    (3, 'ｶﾞｲﾄﾞ'),
    (4, 'ガイド'),
    (5, 'ｱｲｳ｡ｴｵ')
) v(n, x) ORDER BY n;

-- Composition makes one character of two: three halfwidth source characters give the
-- same single bigram as the two precomposed ones (R5).
SELECT pg_temp.t('ｶﾞｲ') = pg_temp.t('ガイ') AS composed_matches_precomposed;

-- General punctuation separates under 'cjk' (N8), and since #375 (analyzer revision 7)
-- under 'standard' too, from the same table; sql/157 covers the 'standard' side.
SELECT pg_temp.t('“quoted” word—dash') AS cjk,
       bm25_debug_tokenize('“quoted” word—dash', 'standard', 'default', 'english')
           AS standard;

-- CJK terms bypass the stoplist (D6): 'the' is an English stopword and goes, unless
-- stopwords = 'none' keeps its surface form; the CJK unigram stays either way.
SELECT pg_temp.t('the 猫') AS default_stopwords, pg_temp.t('the 猫', 'none') AS no_stopwords;

-- Supplementary planes: two plane-2 ideographs are one 8-byte bigram.
SELECT array_length(pg_temp.t(U&'\+020000\+020001'), 1) AS tokens,
       octet_length((pg_temp.t(U&'\+020000\+020001'))[1]) AS bytes;

-- R15: a CJK run is never dropped for length. 800 characters (2400 bytes, over the
-- 2047-byte term cap) give 799 bigrams with no NOTICE; under 'standard' the same text
-- is one over-long run and is dropped with the NOTICE.
SELECT array_length(pg_temp.t(repeat('中文', 400)), 1) AS tokens,
       (SELECT array_agg(DISTINCT u ORDER BY u) FROM unnest(pg_temp.t(repeat('中文', 400))) u)
           AS distinct_terms,
       (SELECT max(u) FROM unnest(pg_temp.p(repeat('中文', 400))) u) AS max_position;
SELECT bm25_debug_tokenize(repeat('中文', 400), 'standard', 'default', 'english')
    AS standard_drops_it;

-- R15's WORD half: the cap applies to the FOLDED bytes. 700 fullwidth letters are 2100
-- source bytes but 700 folded ones, so 'cjk' keeps the run that 'standard' drops; 2100
-- ASCII letters are over the cap either way and draw the existing NOTICE.
SELECT octet_length((pg_temp.t(repeat('ｘ', 700), 'none'))[1]) AS folded_bytes_kept;
SELECT pg_temp.t(repeat('x', 2100)) AS over_cap_word;

-- R14 neutrality: text with no character the fold or the CJK ranges name and no variation
-- selector analyzes identically under both tokenizers -- terms and positions, with either
-- stopword policy.
SELECT x AS input,
       pg_temp.t(x) = bm25_debug_tokenize(x, 'standard', 'default', 'english') AS same_terms,
       pg_temp.p(x) = bm25_debug_analyze_positions(x, 'standard', 'default', 'english')
           AS same_positions,
       pg_temp.t(x, 'none') = bm25_debug_tokenize(x, 'standard', 'none', 'english')
           AS same_terms_none,
       pg_temp.p(x, 'none') = bm25_debug_analyze_positions(x, 'standard', 'none', 'english')
           AS same_positions_none
FROM (VALUES
    (1, 'The quick brown foxes'),
    (2, 'café Ärger naïve'),
    (3, 'Москва столица'),
    (4, 'x86 abc123 2024'),
    (5, 'a-b_c.d'),
    (6, '«one»two·three ½')
) v(n, x) ORDER BY n;

-- A trailing sequence cut short raises core's report, as on the 'standard' path
-- (sql/146), rather than being decoded past the value's end (R19).
SELECT bm25_debug_tokenize(bm25_debug_bounded_name_bytes('\x6a75646765e6'::bytea, 6),
                           'cjk', 'default', 'english');

-- R1: the shared validator names both accepted values, on both debug probes.
SELECT bm25_debug_tokenize('x', 'bigram', 'default', 'english');
SELECT bm25_debug_analyze_positions('x', 'bigram', 'default', 'english');

DROP EXTENSION bm25_native;
