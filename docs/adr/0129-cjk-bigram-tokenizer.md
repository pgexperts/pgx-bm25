---
id: 0129
title: tokenizer = 'cjk' indexes CJK runs as overlapping bigrams, in UTF-8 databases only, fingerprinted without an analyzer revision bump
date: 2026-12-17
status: Accepted
summary: An opt-in tokenizer = 'cjk' splits Han, kana and Hangul runs into overlapping bigrams through the one bm25_analyze, with a hand-written code-point table and a width fold, refused outside UTF-8, and adds a fingerprint component only for a non-standard tokenizer so no existing index needs a REINDEX.
---

# 0129. tokenizer = 'cjk' indexes CJK runs as overlapping bigrams, in UTF-8 databases only, fingerprinted without an analyzer revision bump

## Context

Public issue pgexperts/pgx-bm25#1 asked for CJK support. Under the standard tokenizer a
CJK clause is one term (ADR 0046 classifies every multibyte character as a word
character), CJK punctuation is absorbed into the run, and a long unspaced run is over the
2047-byte term cap (ADR 0014) and indexes to nothing. `body @@@ '検索'` finds only a
document whose whole clause is `検索`.

Three constraints shaped the answer. Every analysis site already funnels through
`bm25_analyze` with the index's own config, so a fix there is symmetric between index and
query by construction. ADR 0081 and ADR 0114 make the analyzer fingerprint the safety
mechanism: anything that changes tokenization must be visible to it. And ADR 0002 and
ADR 0009 forbid an external runtime and a rebuild on a binary upgrade. The reloption
`tokenizer` already existed, was fingerprint component 4, had an on-disk field
(`BM25FieldConfig.tokenizer_type`, always written as 0, read by nobody), and accepted one
value; its value was never consumed.

## Decision

`tokenizer = 'cjk'` is added as an opt-in value, selected at `CREATE INDEX` or
`ALTER INDEX` (REINDEX required, enforced by the fingerprint gate). The design
specification (2026-12-17, kept in the development repository) records these
decisions:

- **D1** The script table is hand-written and block-level, compiled into the new
  `src/bm25_cjk.c`: not generated, not read from the server, no `LC_CTYPE` or ICU.
  Block-level ranges classify ideographs Unicode assigns later without chasing versions;
  the server's tables move with the major, which ADR 0114 already rejected as an
  unrecorded input.
- **D2** One position per emitted CJK token, no gaps; `doclen = max(position) + 1`
  unchanged (ADR 0086). Phrases then need no matcher change. Cost: N2.
- **D3** Bigrams only; an isolated CJK character is a unigram. Documents do not also
  index unigrams. Cost: N1.
- **D4** Hangul is bigrammed like Han and kana, because Korean attaches particles to the word.
- **D5** Width folding is in: fullwidth ASCII to ASCII, halfwidth katakana to fullwidth with
  voiced-mark composition (28 pairs). Nothing else is normalized.
- **D6** Bigrams bypass the dictionary, the stoplist and the case fold, so CJK terms do not
  depend on the database collation.
- **D7** No `BM25_ANALYZER_REVISION` bump and no format-version move. `tokenizer_type = 1`
  moves component 4, and a new component 8 (`bm25_cjk_probe(BM25_CJK_REVISION)`) is appended
  only when the tokenizer is not `standard`.
- **D8** UTF-8 only: `cjk` is refused at DDL time (0A000) in any other database encoding, and
  `bm25_analyze` repeats the check.
- **D9** The standard tokenizer is not changed; Unicode punctuation stays a word character there.
- **D10** `bm25_match(text,text)` off the index stays english/standard: a documented,
  test-pinned divergence (ADR 0078's reasoning, unchanged).
- **D11** Under `cjk` a wildcard pattern that cannot match any term is an ERROR (22023), not zero rows.
- **D12** Snippets merge overlapping hit spans, and under `cjk` may cut context between any
  two CJK characters.

**Accepted residuals.** N1: a one-character CJK run matches only one-character runs, so
`'猫'` finds `猫 と 犬` and not `黒猫がいる`; the route is `bm25_wildcard('猫*')`. N2:
consecutive positions do not prove adjacency across a separator, so `"東京都"` matches
`東京、京都`. Also stated, and not repeated here: bigram false positives (N3), no variant
unification (N6), no normalization beyond the width fold (N7), no CJK stoplist or per-field
tokenizer (N10), and the 65,535-token document ceiling now reachable at about 65,000 CJK
characters (N12).

**R31 revised during implementation.** As first written, overlapping and abutting snippet hits
were merged before the excerpt window was chosen. A run of repeated bigram hits then became one
span of unbounded length, which the rule that a lone hit is emitted whole printed in full,
ignoring `max_num_chars`. The shipped rule: the window is chosen over the UNMERGED hits, exactly
as under `standard`; hits inside the chosen window that overlap or abut are merged into one
marked span only when the excerpt is emitted; and the over-budget exception covers a single
analyzer token, which the term cap bounds. Under `standard` the merge never fires.

## Alternatives considered

- **Dictionary segmenters (jieba, MeCab, lindera, kuromoji).** ADR 0002 builds on stock
  PostgreSQL and its own text-search dictionaries with no external runtime. A segmenter's
  dictionary and model lie outside the inputs the fingerprint is computed from (ADR 0080, 0114):
  an update would change tokenization with nothing for the ADR 0081 gate to see, the silent miss
  ADR 0114 closed, and ADR 0009's promise that an index survives a binary upgrade would rest on a
  third-party data file.
- **Unigram co-indexing** (a unigram at every CJK character, alongside the bigrams). It would fix
  N1, but doubles CJK postings, and because `@@@` is OR over query tokens it makes `'東京'` match
  every document containing 東 or 京. Suppressing unigrams on the query side needs an index/query
  mode on all twelve `bm25_analyze` call sites, and a run then occupies one position per
  character, which needs slot offsets in the phrase matcher. Adopting it later is a
  `BM25_CJK_REVISION` bump, so a REINDEX of `cjk` indexes only.
- **Per-character positions** (a position gap after each CJK run, so a slop-0 phrase is an exact
  substring test). It would fix N2, but departs from ADR 0087's no-gap rule and changes the phrase
  recheck, the code whose silent breakage ADR 0077 records. Same later cost as the previous item.
- **Refusing versus supporting EUC databases.** The table is keyed on code points. Converting
  through the server resolves through `pg_conversion`, which `CREATE DEFAULT CONVERSION` can
  redirect (ADR 0114's objection to unrecorded inputs); a pinned EUC-to-Unicode table per encoding
  is separate, larger work, and SQL_ASCII bytes are unvalidated. Refusing at DDL time was chosen.
  `EUC_JP` and `EUC_KR` are where legacy CJK data lives, so this is the largest known gap.
- **Bumping `BM25_ANALYZER_REVISION`** to carry component 8. Rejected: it moves every standard
  index's fingerprint and costs every user a REINDEX for an option they do not use.
- **Reading classification from the server** (`iswalpha`, ICU, the Unicode tables). Rejected under D1.
- **Changing the standard tokenizer's treatment of Unicode punctuation** (D9). Same reason as the
  revision bump; left as a follow-up.

## Consequences

- A `cjk` index is larger than a standard index over the same text, from the extra bigram terms:
  1.6x in the 2,000-document smoke run of `bench/cjk_build_query.sh` (report-only, not a baseline).
- No existing index moves: `t/038_standard_fingerprint_pin.pl` pins the literal standard
  fingerprints per major, and no existing `expected/*.out` changed beyond the two files that carried
  the old validator message.
- A later change to what `cjk` emits bumps `BM25_CJK_REVISION` and costs only `cjk` indexes a
  REINDEX; the selftest pins the probe literal.
- An older binary opening a `cjk` index resolves `standard`, computes a different fingerprint and is
  refused by the existing gate; no format version moved (ADR 0009).
- N1 and N2 are permanent until a `BM25_CJK_REVISION` bump adopts one of the rejected layouts.
- Under `cjk`, a parse-time wildcard check still reads raw bytes (the star count and the prefix
  floor are bytes of the caller's pattern), so `猫＊` is rejected at parse and `猫*＊` is accepted
  with the fullwidth star acting as a wildcard after the fold; the expander re-counts on the folded
  pattern. `ＡＢ*` passes parse and can fail the minimum-prefix check once folded.
- Tokenizing a very large unspaced CJK value costs roughly 40 bytes per character before the
  token ceiling rejects the document.
- The off-index filter path over a `cjk` column returns a subset of the index path's rows, silently
  (D10); it is pinned by `sql/153_cjk_match`.
- Tests: `sql/152_cjk_tokenize`, `153_cjk_match`, `154_cjk_fingerprint`, `155_cjk_snippet`;
  `t/038`, `t/039_cjk_encodings.pl`, `t/040_cjk_oracle.pl`; the classifier selftest in CI.

## Addendum (2026-12-17)

- **The memory figure is corrected, and the cost is now bounded** (#374). "Roughly 40 bytes per
  character" was an estimate from struct sizes, and is the minimum. Measured in the scan's scratch
  context on an assert-enabled PostgreSQL 18, analysis held 63.9 bytes per character at 20,000
  distinct ideographs, 63.7 at 40,000 and 50.5 at 60,000. The model that fits all three is one
  24-byte allocation per term (of two 3-byte characters) plus 24 bytes per slot of a token array
  that doubles, so 48 to 72 bytes. Without assertions the term's chunk header is 8 bytes smaller,
  which gives **40 to 64 bytes per character**, 13 to 21 times the text (by calculation; no such
  build was measured).
- Analysis now stops at the 65,535-token ceiling instead of running to the end of the value, and
  query text has the same ceiling, so the tokens no longer grow with the input: about 3 MB at
  most, beyond the value itself. ADR 0079's addendum of the same date records the mechanism.
- **Wildcard checks at parse now judge the folded pattern** (#377), so the Consequences bullet on
  raw bytes no longer holds for an index. `bm25_query_parse` takes the index's analyzer config and,
  under `cjk`, folds the pattern with `bm25_wildcard_fold_pattern` before checking its star, its
  minimum prefix and its star count: `猫＊` is accepted, the `＊` of `猫*＊` is counted at parse, and
  `ＡＢ*` is refused at parse. At parse the length cap still reads the pattern as written, which
  bounds the fold; the expander applies it to the folded form too, and keeps all its other checks.
  Residual: `bm25_query_validate`, which checks the tree of a `&@@` projected with no ranked scan,
  has no index and so no tokenizer, and keeps the raw-byte checks; it still refuses `猫＊` and
  accepts `ＡＢ*`. Every check is unchanged under `standard`; only error precedence moves, because the
  config is now resolved before the parse: a malformed query on an index whose dictionary cannot be
  resolved reports the dictionary error (42704) first.
- **A snippet edge no longer separates a mark from its base** (#377). Under `cjk` R31(b)'s edge may
  not fall before U+3099, U+309A or a variation selector (U+FE00 to U+FE0F, U+E0100 to U+E01EF).
  Both edges still only move inward, so `max_num_chars` holds; a hit's own edges and the ends of the
  field are unaffected. Terms are unchanged, so `BM25_CJK_REVISION` does not move.

## Addendum (2026-12-17, #375)

- **D9 no longer holds.** Under `standard` in a UTF-8 database, Unicode punctuation now
  separates words, through this record's separator table (U+0080-U+00FF through the LATIN1
  word table instead), at `BM25_ANALYZER_REVISION` 7 and with a REINDEX of every index
  (ADR 0130). The last alternative above, changing the standard tokenizer's treatment of
  Unicode punctuation, was taken. D7 stands: it concerned adding component 8, and that still
  moves no fingerprint on its own.
- **The table is shared**, so the Consequences bullet that a later change to what `cjk` emits
  costs only `cjk` indexes a REINDEX does not hold for a separator range: moving one bumps
  both revisions.
- **Variation selectors, correcting the 2026-12-17 addendum on #377.** A selector after a CJK
  or separator character is now part of that character's unit and is left out of the term, at
  most four per character, so `snap_cjk` needs no rule for it and `cjk_unit_continues` covers
  only U+3099 and U+309A. And terms do change for text with selectors, so
  `BM25_CJK_REVISION` is 2. For the combining voiced marks the addendum stands as written.

## Addendum (2026-12-17, Latin-1 separators)

- The #375 addendum's "U+0080-U+00FF through the LATIN1 word table instead" no longer holds:
  this record's table now has separator ranges there, `cjk` and `standard` both use them, and
  `BM25_CJK_REVISION` is 3 (ADR 0130's addendum).
