-- 158_cjk_variation_selectors: tokenizer = 'cjk' drops a variation selector that follows a
-- CJK character or a separator (#375, BM25_CJK_REVISION 2, ADR 0130).
--
-- A selector (U+FE00-U+FE0F, and U+E0100-U+E01EF for ideographs) picks a glyph for the
-- character before it. As a unit of its own it ended the CJK run, so a name written with one
-- never formed its bigram, and the selector was stored as a junk term. Now it belongs to the
-- character before it: it reaches no term, query and text match with or without it, and the
-- snippet, which shows original text, keeps it. After a word character (letters, most emoji)
-- it stays in the word, as under 'standard'.
--
-- Selectors are invisible, so data and output spell them {V} and {v} (raw() and vis()
-- below). This header stays 7-bit so the skip below works under any client encoding.
SELECT getdatabaseencoding() <> 'UTF8' AS skip_test \gset
\if :skip_test
\quit
\endif
SET client_encoding = 'UTF8';
CREATE EXTENSION bm25_native;

-- x with {V} for an ideographic selector and {v} for a U+FE0x one, and back.
CREATE FUNCTION pg_temp.raw(x text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT replace(replace(x, '{V}', U&'\+0E0100'), '{v}', U&'\FE00')
$$;
CREATE FUNCTION pg_temp.vis(x text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT replace(replace(x, U&'\+0E0100', '{V}'), U&'\FE00', '{v}')
$$;
CREATE FUNCTION pg_temp.t(x text, tok text DEFAULT 'cjk') RETURNS text LANGUAGE sql AS $$
    SELECT pg_temp.vis(bm25_debug_tokenize(pg_temp.raw(x), tok, 'none', 'english')::text)
$$;

-- --------------------------------------------------------------------- tokens
-- same: the text gives the same terms at the same positions as without its selectors.
SELECT what, pg_temp.t(x) AS tokens,
       pg_temp.t(x) = pg_temp.t(pg_temp.vis(plain))
       AND bm25_debug_analyze_positions(pg_temp.raw(x), 'cjk', 'none', 'english')
           = bm25_debug_analyze_positions(plain, 'cjk', 'none', 'english') AS same
FROM (SELECT n, what, x, replace(replace(x, '{V}', ''), '{v}', '') AS plain
      FROM (VALUES
    (1, 'ideographic selector', '葛{V}飾区'),
    (2, 'U+FE0x selector', '葛{v}飾区'),
    (3, 'at the end of the run', '葛飾{V}'),
    (4, 'lone character', '葛{V}'),
    (5, 'several in a row', '葛{V}{v}{V}飾'),
    (6, 'after CJK punctuation', '東京、{v}京都。{v}'),
    (7, 'after an ideographic space', '東京　{v}京都'),
    (8, 'after folded punctuation', '東京！{v}京都'),
    (9, 'after ASCII punctuation', 'one. {v}two'),
    (10, 'kana, selector, voiced mark', 'ｶ{v}ﾞ{V}ｲﾄ'),
    (11, 'kana the mark does not compose with', 'ｱ{v}ﾞｲ'),
    (12, 'run boundaries', 'abc葛{V}飾def'),
    (13, 'after Latin-1 punctuation', '東京«{v}京都'),
    (14, 'copyright and registered signs', 'one ©{v} two®{v}')
) v(n, what, x)) s ORDER BY n;

-- Kept, because the character before it is a word character or there is none: the same
-- terms as 'standard', on text that has no CJK character.
SELECT what, pg_temp.t(x) AS tokens, pg_temp.t(x) = pg_temp.t(x, 'standard') AS as_standard
FROM (VALUES
    (1, 'letter', 'ab{v}cd'),
    (2, 'start of text', '{v}ab'),
    (3, 'only a selector', '{v}')
) v(n, what, x) ORDER BY n;
-- An emoji and its presentation selector, U+263A U+FE0F, are one word as before.
SELECT bm25_debug_tokenize(U&'\263A\FE0F ok', 'cjk', 'none', 'english')
           = ARRAY[U&'\263A\FE0F', 'ok'] AS emoji_unchanged;

-- Both ranges, end to end: every selector is dropped, and its neighbours, which are other
-- characters, are not.
SELECT count(*) FILTER (WHERE sel AND dropped) AS dropped,
       count(*) FILTER (WHERE sel AND NOT dropped) AS selectors_kept,
       count(*) FILTER (WHERE NOT sel AND dropped) AS others_dropped
FROM (SELECT cp BETWEEN 65024 AND 65039 OR cp BETWEEN 917760 AND 917999 AS sel,
             bm25_debug_tokenize('葛' || chr(cp) || '飾', 'cjk', 'none', 'english')
                 = ARRAY['葛飾'] AS dropped
      FROM (SELECT generate_series(65020, 65043) UNION ALL
            SELECT generate_series(917756, 918003)) g(cp) OFFSET 0) s;

-- At most four in a row are dropped, far more than text needs: the fifth starts a word of
-- its own, which bounds how much text one CJK character can cover.
SELECT n, pg_temp.t('葛' || repeat('{v}', n) || '飾') AS tokens
FROM generate_series(4, 5) n ORDER BY n;

-- ------------------------------------------------------------- the index path
CREATE TABLE vs (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off);
INSERT INTO vs SELECT id, pg_temp.raw(x) FROM (VALUES
    (1, '葛飾区'), (2, '葛{V}飾区'), (3, '葛{v}飾区'), (4, '東京都'),
    (5, '東京、{v}京都')) v(id, x);
CREATE INDEX vs_bm ON vs USING bm25_native (body) WITH (tokenizer = 'cjk');
INSERT INTO vs SELECT id, pg_temp.raw(x) FROM (VALUES
    (6, '東京の葛飾{V}'), (7, '葛 と 飾'), (8, '葛{V} と 飾')) v(id, x);
SET enable_seqscan = off;
SET enable_bitmapscan = off;

-- The queries run as literals so each is planned as an index condition.
CREATE FUNCTION pg_temp.ids(rhs text) RETURNS int[] LANGUAGE plpgsql AS $$
DECLARE r int[];
BEGIN
    EXECUTE format('SELECT array_agg(id ORDER BY id) FROM vs WHERE body @@@ %s',
                   pg_temp.raw(rhs)) INTO r;
    RETURN r;
END $$;
CREATE FUNCTION pg_temp.outcome(rhs text) RETURNS text LANGUAGE plpgsql AS $$
BEGIN
    RETURN pg_temp.ids(rhs)::text;
EXCEPTION WHEN OTHERS THEN
    RETURN SQLSTATE || ': ' || pg_temp.vis(SQLERRM);
END $$;
CREATE FUNCTION pg_temp.pass() RETURNS TABLE (n int, query text, result text)
LANGUAGE sql AS $$
    SELECT n, q, pg_temp.outcome(q) FROM (VALUES
        (1, $q$'葛飾'$q$),
        (2, $q$'葛{V}飾'$q$),
        (3, $q$'葛飾{v}'$q$),
        (4, $q$'"葛飾区"'$q$),
        (5, $q$'"葛{V}飾{v}区"'$q$),
        (6, $q$bm25_phrase('body', '葛{V}飾区')$q$),
        (7, $q$bm25_term('body', '葛{V}飾')$q$),
        (8, $q$'葛{V}'$q$),
        (9, $q$bm25_wildcard('body', '葛*')$q$),
        (10, $q$bm25_wildcard('body', '葛{V}*')$q$),
        (11, $q$bm25_wildcard('body', '葛{V}飾{v}*')$q$),
        (12, $q$bm25_wildcard('body', '葛*{v}')$q$),
        (13, $q$bm25_wildcard('body', '葛{V}飾区*')$q$),
        (14, $q$'京都'$q$)
    ) v(n, q) ORDER BY n
$$;
-- A segment plus the pending list, then segments only: the answers must not change.
CREATE TEMP TABLE first_pass AS SELECT * FROM pg_temp.pass();
SELECT * FROM first_pass ORDER BY n;
SELECT bm25_seal('vs_bm') IS NOT NULL AS sealed;
SELECT count(*) AS changed_by_seal
FROM pg_temp.pass() p JOIN first_pass f USING (n) WHERE p.result IS DISTINCT FROM f.result;

-- No stored term holds a selector.
SELECT count(*) AS terms, count(*) FILTER (WHERE term <> pg_temp.vis(term)) AS with_selector
FROM bm25_debug_terms('vs_bm'::regclass);

-- ------------------------------------------------------------------- snippets
-- The highlight covers the selector, inside the hit and at its end, whichever side of the
-- match carries one; a wildcard marks the same span.
SELECT id, pg_temp.vis(snip) AS snippet
FROM (SELECT id, bm25_snippet(body, '[', ']') AS snip
      FROM vs WHERE body @@@ '葛飾' ORDER BY body &@@ '葛飾' OFFSET 0) s ORDER BY id;
SELECT id, pg_temp.vis(snip) AS wildcard_snippet
FROM (SELECT id, bm25_snippet(body, '[', ']') AS snip
      FROM vs WHERE body @@@ bm25_wildcard('body', U&'\845B\+0E0100*')
      ORDER BY body &@@ bm25_wildcard('body', U&'\845B\+0E0100*') OFFSET 0) s ORDER BY id;
-- A selector still spends a character of max_num_chars, and an edge never separates one
-- from its base: with one character of context left, the pair is dropped whole.
SELECT pg_temp.vis(bm25_snippet(pg_temp.raw('神{v}葛{V}飾'), '[', ']', 4)) AS budget_4,
       pg_temp.vis(bm25_snippet(pg_temp.raw('神{v}葛{V}飾'), '[', ']', 5)) AS budget_5
FROM vs WHERE body @@@ '葛飾' ORDER BY body &@@ '葛飾' LIMIT 1;
-- A long run of selectors does not stretch a hit past the budget: 300 of them after the
-- hit's last character, then 300 between its two (where 葛 alone is the hit, the run having
-- split the bigram). Lengths are of the original text shown, without tags or ellipsis.
SELECT what, char_length(translate(snip, '[]…', '')) AS shown,
       char_length(substring(snip FROM '\[(.*)\]')) AS highlighted
FROM (SELECT bm25_snippet('葛飾' || repeat(U&'\+0E0100', 300) || '区', '[', ']', 10) AS a,
             bm25_snippet('葛' || repeat(U&'\+0E0100', 300) || '飾区', '[', ']', 10) AS b
      FROM vs WHERE body @@@ '葛 葛飾' ORDER BY body &@@ '葛 葛飾' LIMIT 1) s,
     LATERAL (VALUES (1, 'after', a), (2, 'between', b)) v(n, what, snip) ORDER BY n;

DROP TABLE vs;
DROP EXTENSION bm25_native;
