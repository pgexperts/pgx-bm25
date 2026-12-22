---
id: 0131
title: A pending (field, term) entry too large for a page is written as same-term pieces (format v9)
date: 2026-12-21
status: Accepted
summary: An oversized pending term entry is cut into maximal same-term pieces inside the existing same-TID continuation records, each piece a self-contained entry whose position blob restarts at an absolute position, flagged BM25_PENDING_DOC_TERM_CONT where a record continues the previous record's last entry, with readers summing tf across pieces and a lazily raised floor of 9.
---

# 0131. A pending (field, term) entry too large for a page is written as same-term pieces (format v9)

## Context

ADR 0038 (format v7) let a document span pending pages as consecutive same-TID records,
but kept one limit it could not remove: a single `(field, term)` entry, its term bytes and
its delta-varbyte position blob are contiguous, so one entry plus a document header had to
fit one page. At the default 8 KB page that is about 8,000 occurrences of one term in one
field. CREATE INDEX and REINDEX feed the accumulator directly and have no such limit, so
the same row was indexed by a rebuild and refused at INSERT ("pending term entry too large
for a page"). That is the asymmetry ARCHITECTURE.md's first landmine and ADR 0079 forbid,
and `sql/77` pinned it. The case is real: a court-opinion field holding 15,608 copies of
`nbsp` (HTML entity debris) failed at INSERT and loaded through a rebuild.

## Decision

The writer cuts such an entry into PIECES and places them in the continuation records ADR
0038 already writes.

- **Cutting.** Positions are taken greedily, so every piece but the last is maximal (the
  next position would not fit beside a document header). Each piece is an ordinary
  `BM25PendingTermEntry`: it repeats the term bytes and its blob is re-encoded so its first
  value is ABSOLUTE. A piece therefore decodes alone, and its `tf` and `pos_bytes` stay
  within their on-disk `uint16`s (a page is under 65,535 bytes, asserted statically).
- **Placement.** The first piece of an oversized entry starts a new record; a piece with
  more to follow is alone in its record; a continuation piece is the first entry of its
  record. Maximality plus that placement is what keeps ADR 0038's argument that two
  consecutive parts of a document never share a page.
- **Flag.** A record whose first entry continues the previous record's last entry carries
  `BM25_PENDING_DOC_TERM_CONT` (0x0004) beside `BM25_PENDING_DOC_CONT`. The records stay
  self-describing, and the drain gets a cheap structural check: a flagged record must name
  the same field and term as the previous record's last entry and its first position must
  follow that entry's last; TERM_CONT without DOC_CONT, or on a record with no entries, is
  refused at the decode boundary. All three are `ERRCODE_INDEX_CORRUPTED`.
- **Readers.** The only reader that was wrong for pieces is `bm25_pending_score_term`,
  which assigned `match_tf`; it now adds. `pending_df`'s per-document dedup, which was
  unreachable while each entry appeared once, is now reached. The drain and the phrase stash
  already appended positions; the phrase stash also refuses a continuation that goes
  backwards.
- **Floor.** A document with any split entry raises `min_read_version` to
  `BM25_MIN_READ_PENDING_TERM_SPAN` (9) in the same WAL record as its first part, by
  `Max()`, and the floor stays raised after a seal (sticky, as v7 and v8). A v8 reader
  would read such a document without error and score it on its last piece alone, so the
  gate is what protects it. Documents with no oversized entry write v8 bytes unchanged.

The one refusal left is an entry that cannot hold even one position beside a header, which
needs a page under about 4 KB with many fields and a long term.

## Alternatives considered

- **An overflow chain for the entry.** Needs a page kind (and `BM25_PAGE_ALL_KNOWN`), a
  root for the orphan sweep, recycle and epoch rules, and either a fourth buffer in the
  append record or separate records, which reopens the orphan window #300 closed; readers
  would need a cross-page position cursor. ADR 0038 rejected the same structure for
  documents.
- **Widen `tf`/`pos_bytes` to `uint32` and let an entry run across pages.** Breaks the
  page-local record invariant every walker and ADR 0083's copy-then-unlock rely on, and
  grows a packed struct, which ADR 0009 classes as breaking.
- **Omit the term bytes from continuation pieces.** Saves at most 2,047 bytes per piece but
  makes a piece undecodable alone and fragile under ADR 0069's stranded state.
- **Mark a continuation with a bit in `field_id`.** The query-side readers skip an
  out-of-range `field_id` silently, so one missed mask would lose postings without error.
- **No flag at all.** Works, but the records stop describing themselves and the drain
  loses its structural check.

## Consequences

- INSERT and CREATE INDEX agree on entry size again. `sql/77`'s 20,000-occurrence case
  flipped from a pinned refusal to "accepted and found", and the INSERT hint no longer
  mentions a per-entry limit. `sql/159` covers the layout, the boundary (tf 8,086 is one
  piece, 8,087 two, for a two-byte term in one field), pending == sealed == CREATE INDEX for
  term, boolean, wildcard and phrase queries, WAND against exhaustive, BM25F, rollback,
  delete, a stranded continuation, three forged corruptions and WAL byte determinism.
- An existing index keeps its stamp and floor until it first writes a split entry; after
  that, an older binary is refused by the forward gate and going back means a REINDEX with
  that binary. No `bm25_upgrade` transform: v5 to v8 bytes are valid v9 bytes.
- The first piece starts a new record, wasting at most one partial page per oversized
  entry; pending pages are transient.
- An unflagged duplicate `(field, term)` inside one document (corruption) is still merged
  silently by the accumulator; detecting it would need a per-document hash in the drain.
- The per-document token ceiling (65,535, the on-disk `uint16` `tf`) is unchanged by this
  record. Crash and replica TAP coverage of a split document is separate follow-up work.
- `sql/55` and `sql/88` hardcode "this build + 1" and were edited, not re-blessed (ADR
  0038 records why).

## Addendum (2026-12-21)

Format v9 also carries `BM25_PENDING_DOC_MORE` (0x0008, ADR 0132): every record of a
multi-record document but its last has it, and it raises no floor. "Documents with no
oversized entry write v8 bytes unchanged" is therefore narrowed to single-record documents;
a multi-record document now differs from v8 by that one flag bit on every record but the
last. A v8 reader ignores the bit.

## Addendum (2026-12-21, issue #398)

The phrase stash's piece-boundary check skips an invalidated record before comparing its
TID with the previous record's. It compared first, and `ItemPointerEquals` asserts that
both TIDs are valid, so an invalidated `TERM_CONT` record right after a piece of the same
term stopped a cassert build. On a production build the compare could not match, and the
record was skipped right after it, so no answer changes. A `TERM_CONT` piece after an
invalidated record is stashed without the check, as a stranded continuation is.

Which paths produce that shape:

- **A cancelled VACUUM does not.** The pending sweep goes head to tail and invalidates one
  page per Generic WAL record, so a cancel between pages leaves a TID's earlier records
  invalidated and its later ones intact. The shape needs the reverse: a valid piece before
  an invalidated one.
- **A sweep that overtakes a query walk can.** Nothing serializes the phrase stash's walk
  with the sweep: the stash takes only per-page SHARE locks, on a copy. A walk that copies
  one page, then reads the next chain page after the sweep has invalidated both, sees the first piece
  valid and the next invalidated. A standby replaying the sweep behind a query can do the
  same. The row is dead in both cases, so the heap recheck removes it. No test lever can
  park the stash between pages, so this path is argued, not shown.
- **A damaged chain and the debug invalidation lever do.** `sql/160`'s split-entry case
  uses the lever, and now compares phrases as well.
