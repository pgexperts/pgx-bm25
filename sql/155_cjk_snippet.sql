-- 155_cjk_snippet: bm25_snippet over a tokenizer = 'cjk' index (design spec 2026-12-17,
-- section 4.7; requirement R31).
--
-- Two behaviours are specific to 'cjk'. (a) Adjacent bigrams overlap by one character.
-- The excerpt window is chosen over the UNMERGED hits, and hits inside it whose source
-- spans overlap or abut are then wrapped as one marked span: a phrase or a three-character
-- run is wrapped once, not as a string of overlapping fragments, and a long run of hits
-- still fits max_num_chars. Hits separated by a separator stay separate. (b) An
-- excerpt edge may fall between any two units that are not both WORD class, so unspaced
-- CJK text gets context around the hit; under 'standard' such text is one word and the
-- excerpt would be the hit alone. Inside a WORD run (ASCII here) the edge still snaps to
-- the word boundary, and a composed halfwidth pair (a katakana letter and its voiced
-- mark) is never split. max_num_chars still counts ORIGINAL characters, so a composed
-- pair spends two.
--
-- 'standard' snippets are pinned unchanged by 39_snippet, 84_snippet_escaping_and_char_budget
-- and 146_snippet_query_trees. Every ranked query pairs WHERE @@@ with ORDER BY &@@ on the
-- same literal and nothing else (the 39_snippet idiom), so a scored index scan is what
-- bm25_snippet reads; the outer query sorts by id behind an OFFSET 0 fence. This header
-- stays 7-bit so the skip below works under any client encoding.
SELECT getdatabaseencoding() <> 'UTF8' AS skip_test \gset
\if :skip_test
\quit
\endif
SET client_encoding = 'UTF8';
CREATE EXTENSION bm25_native;
SET enable_seqscan = off;

-- The section 4.2 corpus.
CREATE TABLE cs (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO cs VALUES
    (1, '全文検索は便利です'), (2, '中文分词很重要'), (3, '한국어 검색 엔진'),
    (4, '東京都に住んでいます'), (5, '京都は古い町です'), (6, '東京、京都、大阪を旅行した'),
    (7, 'PostgreSQLの全文検索'), (8, '猫 と 犬'), (9, '黒猫がいる'),
    (10, 'ＰｏｓｔｇｒｅＳＱＬ入門'), (11, 'ｶﾞｲﾄﾞﾌﾞｯｸ'), (12, 'ガイドブックを読む'),
    (13, '白猫');
CREATE INDEX cs_bm ON cs USING bm25_native (body) WITH (tokenizer = 'cjk');

-- R31(a): the phrase's three bigrams overlap and become one span (row 1; row 7 likewise).
SELECT id, snip FROM (
    SELECT id, bm25_snippet(body) AS snip
      FROM cs WHERE body @@@ '"全文検索"' ORDER BY body &@@ '"全文検索"' OFFSET 0) s
 ORDER BY id;

-- A single bigram hit: the control for the merge.
SELECT id, snip FROM (
    SELECT id, bm25_snippet(body) AS snip
      FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' OFFSET 0) s
 ORDER BY id;

-- Row 4: the bigrams of 東京都 overlap and merge. Row 6: the same two bigrams sit on either
-- side of a separator and stay two spans. Row 5 holds only one of them.
SELECT id, snip FROM (
    SELECT id, bm25_snippet(body) AS snip
      FROM cs WHERE body @@@ '東京都' ORDER BY body &@@ '東京都' OFFSET 0) s
 ORDER BY id;

-- A wildcard marks the bigram it globbed: 猫が in row 9, the unigram in row 8.
SELECT id, snip FROM (
    SELECT id, bm25_snippet(body) AS snip
      FROM cs WHERE body @@@ bm25_wildcard('body', '猫*')
     ORDER BY body &@@ bm25_wildcard('body', '猫*') OFFSET 0) s
 ORDER BY id;

-- R31(a), abutting: a WORD hit and a CJK hit with no byte between them are one span.
-- ('postgresql' is there only so the scan returns a corpus row.)
SELECT bm25_snippet('PostgreSQL18は速い') AS abut
  FROM cs WHERE body @@@ 'postgresql postgresql18 は速'
 ORDER BY body &@@ 'postgresql postgresql18 は速' LIMIT 1;

-- R31(b): two characters of context on each side of the hit, cut between CJK characters.
-- The literal is matched against the scan's query terms (the field need not be indexed).
SELECT bm25_snippet('これは全文検索エンジンの説明文です', max_num_chars => 6) AS cjk_context
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- R31(b), WORD runs: both budget edges land inside an ASCII word, which is not cut, so
-- the excerpt keeps no context (as 'standard' would for the same ASCII words).
SELECT bm25_snippet('abcdefgh検索ijklmnop', max_num_chars => 6) AS word_edges
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- R31(b) beside a separator: the budget edges fall inside "hello" and "world", and
-- each moves inward to the space beside the hit, as it would under 'standard'.
SELECT bm25_snippet('xyzは hello 検索 world', max_num_chars => 10) AS sep_edges
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- R31(b) at a run boundary: the left budget edge falls inside "abcdef" and moves inward
-- to the WORD/CJK boundary, keeping the two CJK characters before the hit.
SELECT bm25_snippet('abcdef日本検索', max_num_chars => 6) AS run_boundary
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- R31(b)/(c), composition: the budget leaves two characters of left context, which would
-- start on the halfwidth voiced mark; the edge moves inward past the composed pair
-- ｶﾞ, which is one unit but two characters of budget.
SELECT bm25_snippet('ｶﾞｷ検索', max_num_chars => 4) AS composed_edge
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- R31(b), marks (#377): a combining voiced mark continues the unit before it, and a
-- variation selector after a CJK character is part of that unit (#375), so an edge never
-- falls between the two and the whole pair is dropped when only its second or first half
-- fits. Marks are spelled out in the output, since a stranded one
-- is easy to miss in a diff. With one character of context: the left edge would start on the
-- mark, the right edge would end on the mark's base. With two, the pair fits whole.
CREATE FUNCTION pg_temp.vis(s text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT replace(replace(replace(replace(s, U&'\3099', '[3099]'), U&'\309A', '[309A]'),
                           U&'\FE00', '[FE00]'), U&'\+0E0100', '[E0100]')
$$;
\x on
SELECT pg_temp.vis(bm25_snippet('xか' || U&'\3099' || '検索', max_num_chars => 3)) AS left_voiced_1,
       pg_temp.vis(bm25_snippet('xか' || U&'\3099' || '検索', max_num_chars => 4)) AS left_voiced_2,
       pg_temp.vis(bm25_snippet('検索は' || U&'\309A' || 'x', max_num_chars => 3)) AS right_semivoiced_1,
       pg_temp.vis(bm25_snippet('検索は' || U&'\309A' || 'x', max_num_chars => 4)) AS right_semivoiced_2,
       pg_temp.vis(bm25_snippet('x葛' || U&'\+0E0100' || '検索', max_num_chars => 3)) AS left_ivs_1,
       pg_temp.vis(bm25_snippet('x葛' || U&'\+0E0100' || '検索', max_num_chars => 4)) AS left_ivs_2,
       pg_temp.vis(bm25_snippet('検索神' || U&'\FE00' || 'は', max_num_chars => 3)) AS right_vs_1,
       pg_temp.vis(bm25_snippet('検索神' || U&'\FE00' || 'は', max_num_chars => 4)) AS right_vs_2,
       bm25_snippet('xｱﾞ検索', max_num_chars => 3) AS left_halfwidth_mark
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;
-- What the rule does not move: the ends of the field stay edges even beside a mark, and the
-- hit's own edges are the floor, so a mark directly after the hit shows when the budget
-- holds it and is cut off, as max_num_chars requires, when it does not.
SELECT pg_temp.vis(bm25_snippet(U&'\3099' || '検索', max_num_chars => 3)) AS field_starts_on_mark,
       pg_temp.vis(bm25_snippet('検索' || U&'\3099' || 'あ', max_num_chars => 3)) AS mark_after_hit_fits,
       pg_temp.vis(bm25_snippet('検索' || U&'\3099' || 'あ', max_num_chars => 2)) AS mark_after_hit_cut
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;
\x off

-- R31(a)/(c): 1000 abutting hits. The window counts them unmerged, so it holds five
-- (10 characters) and only those five are merged into one span; merging before choosing
-- the window would have made one 2000-character hit and printed it whole. orig_chars counts
-- the original characters emitted, with the tags and the ellipsis removed.
SELECT s AS long_run,
       char_length(replace(replace(replace(s, '<mark>', ''), '</mark>', ''), '…', '')) AS orig_chars
  FROM (SELECT bm25_snippet(repeat('検索', 1000), max_num_chars => 10) AS s
          FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1) q;

-- R31(b): one unit short. With nine characters the window holds four hits (eight
-- characters); the ninth is context, and an edge may fall between the units of the
-- fifth hit, so its first character shows unmarked.
SELECT bm25_snippet(repeat('検索', 1000), max_num_chars => 9) AS one_unit_short
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- R31(c): a one-hit window longer than the budget is a single analyzer token (a bigram
-- here) and is emitted whole, with no context, as under 'standard'.
SELECT bm25_snippet('これは全文検索エンジン', max_num_chars => 1) AS single_token_whole
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- R31(a), scattered fragments. The unquoted query is OR over 全文, 文検 and 検索. The field's
-- first run 全文検索 holds all three (three overlapping hits in four characters); the
-- second holds 検索 and 全文 separately (two hits in five). The window takes the most
-- UNMERGED hits that fit eight characters, so the whole first run wins, is wrapped as one
-- span, and the remaining four characters of budget go to the right, cut between CJK
-- units. (Merging first would have counted the first run as one hit and chosen the two
-- fragments of the second.)
SELECT bm25_snippet('全文検索。あああああ検索い全文', max_num_chars => 8) AS scattered
  FROM cs WHERE body @@@ '全文検索' ORDER BY body &@@ '全文検索' LIMIT 1;

-- Escaping is unchanged: ASCII punctuation is a separator under 'cjk', and the context
-- around a CJK hit is escaped like any other field text.
SELECT bm25_snippet('a<b>検索&c') AS escaped
  FROM cs WHERE body @@@ '検索' ORDER BY body &@@ '検索' LIMIT 1;

-- pg_regress shares ONE database across suites; leave no extension behind.
DROP TABLE cs;
DROP EXTENSION bm25_native;
