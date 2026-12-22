---
id: 0133
title: The per-document token ceiling is 1,048,575 on both ingest paths, a memory and lock bound rather than a field width (format v10)
date: 2026-12-21
status: Accepted
supersedes: 0079
summary: Since format v9 a pending term entry is written as page-sized pieces, so the uint16 on-disk tf no longer bounds a document; the shared per-document ceiling becomes BM25_DOC_TOKEN_LIMIT = 2^20 - 1 on INSERT and CREATE INDEX alike, a pending document over 65,535 tokens raises min_read_version to 10, the snippet's field cap follows the document ceiling, and the query cap stays 65,535.
---

# 0133. The per-document token ceiling is 1,048,575 on both ingest paths, a memory and lock bound rather than a field width (format v10)

## Context

ADR 0079 gave both ingest paths one per-document ceiling of 65,535 tokens. Its reason
was the width of `BM25PendingTermEntry.tf` (`uint16`): one term occurring more than
65,535 times in a pending record would wrap to zero. It rejected widening the field
because documents that long were "a case no corpus has".

Both premises have gone. Format v9 (ADR 0131) writes an oversized (field, term) entry as
same-term pieces, each fitting a page, so a piece's `tf` and `pos_bytes` are bounded by
page capacity (under 8,192) and the on-disk width limits nothing. And the corpus that
motivated term pieces does have such documents: legal briefs of up to about 139,000 words,
bodies approaching 2,000,000 characters. At 65,535 tokens those were refused on both paths
once the entry limit was gone, because the ceiling was checked before it.

What still bounded a document after v9 was policy (ADR 0079), two in-memory types in the
append (`e_tf` was `uint16`, so the H7/#47 wrap was unreachable only because the ceiling
happened to equal its width), and the drain's corruption bound on a pending position.

## Decision

One constant, `BM25_DOC_TOKEN_LIMIT` = 1,048,575 (2^20 - 1), replaces `PG_UINT16_MAX` at
every document-side site:

- Both ingest paths keep ADR 0079's decision: one ceiling, summed across a row's fields,
  checked during analysis with the early stop (#374), raising
  `ERRCODE_PROGRAM_LIMIT_EXCEEDED` with the existing messages. The DETAIL names
  1,048,575, and the builder's says that `INSERT` applies the same limit.
- `e_tf` and the blob totals in the append are `uint32`/`Size`, so the wrap is
  unreachable by type. Where a whole entry is written as one piece, an assertion checks
  that its `tf` fits the on-disk `uint16`.
- The drain's bound on a pending position is the new ceiling.
- **Format v10.** A record of a pending document with more than 65,535 tokens raises
  `min_read_version` to `BM25_MIN_READ_PENDING_WIDE_DOC` (10) by `Max()` in the same
  Generic WAL record, starting with part 0, as v7, v8 and v9 do. A v9 binary bounds a
  pending position at 65,535 and would report a legitimate later one as
  `INDEX_CORRUPTED` at seal; the floor refuses it at open instead. A document of short,
  unsplit entries raises the floor too, because the bound is on positions, not on piece
  sizes. `CREATE INDEX` writes no pending records and raises nothing: segments have
  stored `tf`, positions and doclen as `uint32` since before #158 (ADR 0079 verified the
  read-back).
- **The query cap is separate and stays at 65,535** (`BM25_MAX_QUERY_TOKENS`). ADR 0079's
  2026-12-17 addenda justified it as "the document ceiling"; it is kept as a limit of its
  own. A query is not a document, a query tree's leaves already share one budget, and
  raising it would multiply what one statement may make a backend analyze for no search
  anyone writes. Its DETAIL now says it is lower than a document's limit.
- **`bm25_snippet`'s field cap follows the document ceiling**, so the stated contract of
  that addendum (a stored column of an indexed document is covered whole) still holds. Past
  the cap the no-error, NULL-result semantics are unchanged.

## Alternatives considered

- **Keep 65,535.** Refuses the largest documents of the corpus that motivated v9, on both
  paths, for a reason (the field width) that v9 removed.
- **No ceiling, or one at the tokenizer's array guard.** The ceiling is now the only
  bound on what one INSERT allocates and on how long the append holds the index's
  metapage lock (EXCLUSIVE and uncancellable for the whole multi-part write, PEND-19), so
  removing it leaves both unbounded. 2^20 - 1 admits every 2,000,000-character document
  under a one-lexeme-per-run analyzer whatever its repetition: such a document has at most
  1,000,000 tokens.
- **Raise the query cap with the document cap.** Rejected above; it was tied to the
  document number by an argument about documents, and the snippet, which really is about
  stored columns, is the only one of the two that needed to follow.
- **No floor raise, relying on v9's floor for split documents.** A wide document need not
  contain a split entry (70,000 distinct words, say), so a v9 reader would open the index
  and fail later, at seal, with a corruption error. The floor is the format's existing
  mechanism for exactly this.
- **Widen the on-disk `tf` and `pos_bytes` to `uint32`.** ADR 0079's rejected
  alternative, now unnecessary: pieces already keep each on-page value below page
  capacity, and widening a packed multi-record struct is a breaking change (ADR 0009).

## Consequences

- A document of up to 1,048,575 tokens is accepted by `INSERT` and `CREATE INDEX` alike,
  and scored the same pending, sealed and built (`sql/161`). Under `tokenizer = 'cjk'`
  that is about 1.05 million CJK characters.
- An index that takes a pending document over 65,535 tokens can no longer be opened by a
  v9 or older binary; going back means `REINDEX` with that binary. Indexes that never take
  one keep their floor. pg_upgrade copies the relation unchanged; there is no upgrade
  transform.
- **Measured cost of a maximal (1,048,575-token) INSERT**, local PG 18.6 cassert build,
  `seal_threshold` = 1 GB so the append is measured alone:

  | Document | Time | Peak RSS | Pending pages |
  |---|---|---|---|
  | one term repeated | 0.24 s | ~139 MB | 132 |
  | prose (a 5,000-term cycle) | 0.25 s | ~157 MB | 280 |
  | near-distinct terms | 0.50 s | ~290 MB | 3,098 |

  At the default `seal_threshold` the near-distinct insert also triggered an
  opportunistic seal: 1.7 s and ~677 MB peak RSS. Analysis memory per word, measured
  through `bm25_match`, falls from about 72 bytes at 16,000-32,000 words to about 60 bytes
  at 0.5-1 million (about 70 MB live at 1,048,000 words; `sql/161` checks it stays
  bounded). A seal of a million-token flood took 69 ms.
- **Lock hold.** A concurrent single-row insert into the same index waited at most 2.4 ms
  behind a maximal flood, 6.4 ms behind prose and 133 ms behind the near-distinct
  document, against a median of 0.008 ms (`bench/max_doc_append.sh`, report-only). Most of
  an append is analysis, done before the lock is taken; the write of its records is what
  holds other writers, and it grows with the number of distinct entries.
- `bm25_snippet` over a field at the new cap analyzes up to 16 times as many tokens as
  before (tens of MB per row in the worst case, with interrupt checks). Accepted: the
  field cap exists so an indexed column is highlighted whole.
- The spec's estimate of 100-150 MB for a maximal document was right for the flood and
  low for the near-distinct shape. No GUC was added; `statement_timeout` and the ceiling
  bound it.
- Suites that pinned 65,535 as the document limit (`68`, `77`, `100`, `153`, the
  document and snippet halves of `156`) now pin 1,048,575; the "this build + 1" stamps in
  `55`, `88`, `t/013` and `t/014` moved with the format number; `t/041` and `t/042`
  carry a wide document of hundreds of records through crash recovery and replication.
- What ADR 0079 recorded about its upgrade consequences reverses: a row it made
  `REINDEX` or `pg_restore` refuse (over 65,535 tokens) is accepted again, up to the new
  ceiling.

## Addendum (2026-12-21)

Two statements above are revised by `docs/adr/0134` (issue #399). The snippet's field cap
no longer follows the document ceiling: `bm25_snippet` searches at most 65,535 tokens of
each field value (`BM25_SNIPPET_FIELD_TOKEN_LIMIT`), a per-call cost bound. And the append
memory measured here fell: a near-distinct maximal document now peaks at about 237 MB on a
plain build (290 MB before 0134), and its opportunistic seal at about 457 MB (697 MB).
