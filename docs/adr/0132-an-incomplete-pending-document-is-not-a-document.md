---
id: 0132
title: An incomplete pending document is an ordinary state and is not a document
date: 2026-12-21
status: Accepted
summary: Every pending record but a document's last carries BM25_PENDING_DOC_MORE, and a document whose next record is not its next part is abandoned, so the drain does not seal it and N, avgdl, per-field statistics, df and the wildcard expansion do not count it; the drain's per-field length assertion is kept for documents that close.
---

# 0132. An incomplete pending document is an ordinary state and is not a document

## Context

Since format v7 (ADR 0038) a document too large for one pending page is written as several
consecutive same-TID records, and each is its own Generic WAL record. ADR 0038 accepted that
an ERROR or a crash between two of them leaves the first records on the chain for good, on
the argument that "a partially-written document is indistinguishable from a fully-written
one whose insert rolled back": the TID is dead either way and the seal tombstones it.

That held under v7 and stopped holding under v8 (ADR 0086), which stores the WHOLE
document's per-field lengths in every record. A fragment then carries lengths for tokens
that are not on disk:

- The pending statistics (`pending_global_stats`, `pending_stats_by_field`) charged the
  full stored length, while the seal re-derives the length from the positions it finds, so
  avgdl, and with it every score sharing the corpus, moved at the seal.
- `drain_doc_flush` asserts that the stored and derived lengths agree per (doc, field). Its
  comment called a mismatch a coding error that no user could reach. An interrupted append
  reaches it, and an assert-enabled build trapped in the seal.
- `pending_df`, `pending_df_by_field` and the wildcard expansion counted the fragment's
  terms as a document's.

The paths that leave a fragment are ordinary: an ERROR inside `aminsert` between records
(a full disk at a page allocation, out of memory in `GenericXLogStart`, a cancel), under a
savepoint or not, and a crash. Neither can be prevented in the writer: the pages cannot be
reserved before the metapage lock (PEND-19), and an abort path cannot write WAL.

## Decision

A document's end is marked, and a document without its end is not a document.

- **The marker.** `bm25_pending_append_multi` sets `BM25_PENDING_DOC_MORE` (0x0008) on
  every record after which it will write another record of the same document, decided after
  the greedy take. The last record carries none, so a single-record document never does.
  The flag belongs to v9 and raises no floor: a reader that does not know it ignores it,
  because the decode boundary does not reject unknown flag bits.
- **One rule, in one place.** `BM25PendingDocTrack` (`bm25_pending.c`) classifies each
  record in chain order, invalidated ones included, and is told when the walk ends. A
  document is OPEN while its latest record carries `MORE`, CLOSED once a record of it without
  the flag has been read, and ABANDONED when it is open and the next record is not its next
  part (another TID, not a continuation, an invalidated TID, or the end of the walk).
  Abandoned is final: a later record carrying its TID is skipped like a stranded
  continuation. A continuation that follows a closed document of the same TID belongs to a
  document written before the marker existed and is read exactly as before.
- **The drain.** An abandoned document is discarded, not flushed: no docid, no key, no
  tokens, no statistics. Its pages are recycled with the drained chain. The drop is logged at
  DEBUG1 with its TID and raises no WARNING, for ADR 0069's reason: here the benign and the
  corrupt state look the same, and the checks that do tell them apart already run on the walk.
- **The statistics walkers.** `pending_global_stats` counts a document, with its stored
  length, at the record that closes it. `pending_stats_by_field` does not emit an abandoned
  one. `pending_df` and `pending_df_by_field` hold a credit earned on an open document and
  add it when the document closes, or drop it when it is abandoned. The wildcard expansion
  takes a mark at each document's head and rolls the set back to it when the document is
  abandoned.
- **The assertion stays.** `drain_doc_flush`'s per-field length check is still an `Assert`,
  now reached only for closed documents, and its comment says so: on a closed document a
  mismatch is a coding error; an incomplete document never reaches it.
- **Unchanged.** The scorer, the `@@@` collector, the AND mask, the phrase stash and the key
  backfill emit TIDs, and the heap recheck removes a fragment's as it removes a stranded
  continuation's. VACUUM invalidates a fragment's records by TID like any dead document's.
  `pending_ndocs` counts appended documents, the fragment included, until a seal or VACUUM.
- **A test lever.** `bm25_native.debug_fail_append_part` (int, 0 = off, `PGC_SUSET`) raises
  an ERROR at the top of the append's per-record loop when it is about to start record N + 1,
  so pg_regress reaches the ordinary-ERROR path without a crash (`sql/160`).

Why dropping is right: a committed document's records are consecutive (the append holds the
metapage buffer and the seal ShareLock across all of them) and all present, so it always
closes. A marker-carrying document is abandoned only when its append did not finish (the
inserting transaction or subtransaction aborted, so its heap tuple is dead), when one of its
later records was invalidated (in production only by `bm25_pending_mark_dead`, for a dead
TID), or when the chain is damaged. None of these may be indexed. A query walker that meets
an append still in flight, or a standby part-way through replaying one, treats it as
abandoned at the end of its walk, which is right for a row that has not committed.

## Alternatives considered

- **Seal the fragment with its stored lengths.** Keeps the seal score-neutral with no reader
  change, but writes a dead document into a durable segment with norms that disagree with its
  positions, and needs a length override in the accumulator.
- **Decide from the stored-versus-derived length comparison.** Only the drain can make it,
  so the query-side statistics would still count the fragment, and it cannot see a cut that
  happens to leave the lengths equal.
- **A part count in part 0.** It would have to live in the upper bits of the flags word, and
  buys nothing over one bit: a missing middle record is already caught by the
  invalidated-TID arm.
- **A "written by a marker-aware binary" bit on every record.** Would let the drain tell a
  pre-marker fragment from a single-record document, but ends ADR 0131's byte-identity for
  every document.
- **Build the document as orphan pages and link it with one record** (ADR 0037's scheme).
  Reopens the orphan window #300 closed and puts unbounded buffers in one record.
- **Remove the assertion.** It is the one place the v8 score identity is checked directly.

## Consequences

- On a chain written by a v9 binary a fragment contributes nothing to N, avgdl, per-field N
  and length, df, a wildcard expansion or a segment, before or after a seal, and a seal over
  one is score-neutral on every build. `sql/160` checks this against a control index that
  never saw the failed insert, at each cut point and abort form, and each of the drain drop,
  the marker, the held credits and the wildcard rollback was shown to fail it when reverted.
- A multi-record document's records are no longer byte-identical to v8's: all but the last
  carry one more flag bit. Single-record documents are unchanged.
- A fragment left by a pre-marker binary cannot be recognised. A production build seals it
  as a short dead document, as before; one cut after its first record looks like a
  single-record document, so an assert build sealing it still trips the cross-check. That
  needs a pending list written by an older binary, interrupted mid-append, then sealed by an
  assert build.
- While an open document's terms are provisional in a wildcard expansion they count toward
  `wildcard_max_expansions`, so the cap can be reached before the document is found
  abandoned: ADR 0069's wildcard residue, narrowed to the walk in progress.
- A fragment's pages stay on the chain until the next seal, and `pending_ndocs` counts it
  until then. A complete record set left by an aborted insert is still counted and sealed as
  a dead document, as before. The append is still not atomic across its records.
- Before the seal, a live row whose middle record was invalidated is still returned from its
  part 0 by the TID-emitting walkers, while the statistics already exclude it; the seal then
  drops it, as `sql/92` drops a stranded continuation. Only a damaged chain produces that
  shape, since VACUUM invalidates every record of a TID.
