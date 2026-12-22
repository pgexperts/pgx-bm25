---
id: 0130
title: The standard tokenizer separates words at Unicode punctuation in UTF-8 databases, through the cjk classifier's separator table
date: 2026-12-17
status: Accepted
summary: In a UTF-8 database 'standard' ends a word at a non-ASCII character the cjk classifier's shared separator table calls a separator, or in U+0080-U+00FF at any character the LATIN1 word table does not call a letter (BM25_ANALYZER_REVISION 7, REINDEX of every index), and 'cjk' drops a variation selector after a CJK or separator character (BM25_CJK_REVISION 2).
---

# 0130. The standard tokenizer separates words at Unicode punctuation in UTF-8 databases, through the cjk classifier's separator table

## Context

Issue #375. Since ADR 0046 `bm25_next_char` calls every multibyte character a word
character, and ADR 0046 accepted that cost ("Non-ASCII punctuation now joins adjacent
words") and predicted that a change "changes in `bm25_is_word_byte` alone". In a UTF-8
database that stores `“quoted”` with its quotes, `word—dash` as one term and `你好，世界。`
as one term, so a query for `quoted` misses a curly-quoted word. The text is ordinary
English from word processors and the web, and the rows go missing silently.

ADR 0129 added the `cjk` tokenizer and its code-point classifier (`src/bm25_cjk.c`), whose
separator ranges already cover general, supplemental and CJK punctuation and the fullwidth
forms. ADR 0129 D9 left `standard` unchanged, and listed changing it as a follow-up,
because a change to what `standard` stores costs every user a REINDEX. The issue proposed
reusing that table under `standard`, and a REINDEX with its own ADR and an upgrade note.

A supplement to the issue added a second defect, in `cjk` only: variation selectors
(U+FE00-U+FE0F, U+E0100-U+E01EF) were WORD characters, so they ended a CJK run.
`葛` + U+E0100 + `飾` never formed the bigram `葛飾`, and the selector was stored as a
term of its own. Ideographic variation sequences occur in Japanese personal and place
names.

## Decision

**`standard`, UTF-8 databases only.** `bm25_next_char` now classifies a non-ASCII
character (`utf8_char_is_word`):

- U+0080-U+00FF follows the LATIN1 word table that single-byte databases already use
  (`bm25_sb_wordclass(PG_LATIN1)`). A character there is a word character only if it is a
  letter (the ordinal indicators and micro sign among them; not `×`, `÷`, the controls, the
  no-break space, the soft hyphen, `²`, `½`, guillemets or the middle dot).
- Every other character separates exactly when `bm25_cjk_classify` calls it a separator,
  from the same table the `cjk` tokenizer uses, so the two cannot disagree about what
  punctuation is. Only that answer is used: CJK characters still join a word. A character
  neither table names joins, as before; the zero-width joiners U+200C and U+200D are among
  those, because they occur inside words.

Other encodings are unchanged: single-byte encodings keep ADR 0114's per-encoding table,
and in `EUC_*` and `MULE_INTERNAL` every multibyte character is still a word character, since
a code point there needs `pg_conversion`, which a user can redirect.
`bm25_is_word_byte` is unchanged: it sees one byte, and in a multibyte encoding that byte
still answers "word". The rule changed in `bm25_next_char`, which has the character.

Stored terms change, so `BM25_ANALYZER_REVISION` goes from 6 to 7. The revision is in every
fingerprint, so every index is refused until it is rebuilt, whatever its tokenizer or
encoding. The README has the upgrade note.

**`cjk`: a variation selector after a CJK or separator character is dropped from the term.**
It joins that character's unit, in the unit's source span and not in its folded bytes, so
text and queries match with or without one and the snippet still shows the original text. At
most four are absorbed after a character (`BM25_CJK_MAX_SELECTORS`; a halfwidth letter and
its composed mark take four each), which keeps a unit, and with it a snippet's highlighted
hit, short whatever the text holds. Further ones are WORD units. After a WORD character, emoji included, or
with nothing before it, a selector stays a WORD unit, as before. The terms of a text with
selectors change, so `BM25_CJK_REVISION` goes from 1 to 2; no release has shipped the
`cjk` tokenizer.

The issue's second point, that a long unspaced CJK run under `standard` is one term and is
dropped past 2047 bytes (ADR 0014), is not changed: `tokenizer = 'cjk'` is the answer.

## Alternatives considered

- **The issue's classes only, without the Latin-1 range.** Rejected: the no-break space,
  guillemets, the middle dot and the like would still join words in a UTF-8 database, and
  adding them later would force a second REINDEX of every index. Single-byte databases
  already separate them, so a text now splits the same way in a LATIN1 and a UTF-8
  database.
- **A separate separator table for `standard`.** Rejected: the two tokenizers could come
  to disagree about what punctuation is. Above U+00FF `sql/157` checks that they agree at
  every BMP code point.
- **Keep the selector in the term.** Rejected: a plain query for `葛飾` still misses the row
  that spells it with a selector.
- **Leave `standard` alone, as ADR 0129 D9 did.** Rejected here: the REINDEX that D9
  avoided is accepted, because the rows it hides are ordinary English text.

## Consequences

- **Every index needs a REINDEX**, `cjk` and non-UTF-8 ones included, because the revision
  is in the fingerprint. `require_analyzer_match = false` is not a safe workaround,
  although the mismatch error names it: the index keeps the old terms, so queries silently
  miss rows, and rows written meanwhile are stored under the new rule beside them. Only
  an index whose text holds nothing the new rules touch keeps the same terms, and there
  the REINDEX only restamps.
- **One table serves both tokenizers**, so moving a separator range bumps
  `BM25_ANALYZER_REVISION` and `BM25_CJK_REVISION`. `sql/157` pins the separator count.
- Queries change with the terms: `don’t` is two words, as `don't` is; a phrase can cross
  the punctuation (`"word dash"` matches `word—dash`); `bm25_term` of text with punctuation
  inside it raises "analyzes to 2 terms"; a wildcard matches stored terms, none of which
  starts with a quote now.
- Some separators may surprise. `m²` is indexed as `m`, and `½` separates. U+2060 and the
  bidirectional controls split words. The fullwidth signs at U+FFDD-U+FFEF split a word (the
  fullwidth yen sign does) while symbols outside the table, such as the euro sign and
  arrows, still join.
- **Snippet edges still use the byte test**, `bm25_is_word_byte`, which in UTF-8 calls every
  non-ASCII byte a word byte. An excerpt edge therefore cannot fall at non-ASCII
  punctuation inside a run of such bytes: it can lose context (an edge inside
  `word—dash` drops both words, and unspaced CJK text collapses to the hit), but it never
  cuts a word. Under `cjk` the edge follows analyzer units, and a selector after a CJK
  character is part of that character's unit, so `cjk_unit_continues` now covers only the
  combining voiced marks.
- **`cjk` and `standard` now differ in U+0080-U+00FF**: `cjk` keeps Latin-1 punctuation
  inside words, and its output is versioned on its own. The two tokenizers no longer give
  the same terms for text with such a character, or with a selector after a separator.
- **Amends** ADR 0046 (its accepted cost, and where a change would be made) and ADR 0129 D9
  (`standard` was unchanged); both carry an addendum.
- Tests: `sql/157_standard_punctuation` and `sql/158_cjk_variation_selectors`; `t/026`
  compares U+0080-U+00FF with a LATIN1 database; `t/039` pins `EUC_JP`; `t/040` has a third
  oracle corpus; the `bm25_cjk` selftest pins probe revision 2; `t/038` is re-pinned.

## Addendum (2026-12-17)

- **`cjk` now separates at Latin-1 punctuation too**, so the Consequences bullet on
  U+0080-U+00FF no longer holds. The 63 code points there that the LATIN1 word table does not
  mark as word characters (U+0080-U+00A9, U+00AB-U+00B4, U+00B6-U+00B9, U+00BB-U+00BF, U+00D7,
  U+00F7) are separator ranges in `cjk_ranges[]`. Why: the two tokenizers disagreed about the
  no-break space, guillemets and the middle dot for no reason a user could see, and no release
  has shipped `cjk`, so the change costs no released index a REINDEX. The tokenizers now give
  the same terms for text with no CJK character, no width form and no variation selector.
- **`standard` is unchanged**, and `BM25_ANALYZER_REVISION` stays 7. `bm25_next_char` takes
  the whole answer from the shared table instead of asking the LATIN1 table for that range; its
  output is identical at every BMP code point. `bm25_cjk.c` cannot call the LATIN1 table, so it
  restates it, and `t/026` compares the two. `sql/157` compares the tokenizers from U+0080.
- A variation selector after one of these characters is now dropped, as after any separator:
  the copyright sign with U+FE0F gives no term. A wildcard pattern with one beside a CJK
  character (`検«*`) matches nothing instead of raising 22023.
- **The fingerprint probe covers the selector cap.** It held no two selectors in a row, so a
  changed `BM25_CJK_MAX_SELECTORS` did not move it. It now has runs of eight, a literal rather
  than a length derived from the cap.
- `BM25_CJK_REVISION` goes from 2 to 3 for both.
