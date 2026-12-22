---
id: 0134
title: The document ceiling's costs are cut or bounded where they fall, and the tombstone merge rule applies to a lone segment
date: 2026-12-21
status: Accepted
summary: For issue #399 the accumulator and the pending append keep short position lists inline and a term starts with one posting slot (a near-distinct maximal document's seal peak fell from about 697 MB to 457 MB), bm25_snippet analyzes at most 65,535 tokens per field value instead of following the 1,048,575 document ceiling, bm25_merge_select fires its tombstone rule on a one-segment catalog, and the snippet's NULL outside a scoring scan is kept and documented.
---

# 0134. The document ceiling's costs are cut or bounded where they fall, and the tombstone merge rule applies to a lone segment

## Context

ADR 0133 raised the per-document token ceiling from 65,535 to 1,048,575 and measured what
one maximal document costs to append. The pre-release review of v10 (issue #399) found four
costs it had not settled:

1. **Memory beyond the estimate.** A near-distinct maximal document (every token a different
   term) cost about 290 MB to append, and when the same `INSERT` crossed `seal_threshold`
   its opportunistic seal peaked at about 677 MB, against a 4 MB budget. The budget is not the
   whole peak because a document cannot be split across accumulator chunks (the exhaustive
   scorer sums per TID across segments without dedup, so a split document scores twice):
   the chunk being built when the budget is crossed takes the whole current document. So the
   peak is the budget plus one document's accumulator share, and that share was several
   hundred bytes per distinct term. Measured with `MemoryContextMemAllocated` on a cassert
   build: analysis about 77 MB, the append's de-duplication about 238 MB, the seal's final
   flush about 505 MB. The causes were allocation shape, not data: every accumulator term
   started with room for 8 postings, every posting had its own palloc'd position list (one
   position, in a 32-byte chunk), and the append made one position array and one encoded
   blob allocation per entry.
2. **The snippet's field cap followed the ceiling.** ADR 0133 set `bm25_snippet`'s per-field
   token cap to the document ceiling so a stored column is highlighted whole. But a snippet
   re-analyzes the value for every row it is called on, so that let one call analyze 16 times
   as many tokens as before, per row.
3. **A lone tombstoned segment was never rewritten.** `bm25_merge_select` returned at once
   for fewer than two segments, so an index of one segment kept its deleted documents in N and
   their lengths in avgdl until a second segment appeared, skewing every score (review R5).
   The tombstone rule needs only one segment; the other two rules (size ladder, target count)
   need several.
4. **`bm25_snippet` is NULL unless a scoring scan runs.** Only an ordered `col &@@ q` scan
   registers its query (`bm25_gettuple` sets `qcfg_valid`); a bare `@@@` filter does not,
   whether it runs as an index, bitmap or sequential scan. The review asked whether that is
   deliberate.

## Decision

1. **Cut the per-term and per-entry footprint; document the overshoot; do not cap it.**
   An accumulator term's postings array starts at one slot, and a posting keeps up to two
   positions inline (`ACCUM_INLINE_POS`, a union with the heap pointer). The pending append
   keeps an entry's first two positions inline (`BM25PendPos`) and encodes all entries'
   blobs into one slab. The README gains a sizing rule: a build or seal can hold its budget
   plus about 250 bytes per distinct term of the largest document, and the seal adds the
   pending list's buffered copy of that document.
2. **The snippet searches at most 65,535 tokens of each field value**
   (`BM25_SNIPPET_FIELD_TOKEN_LIMIT`), a per-call cost bound independent of the document
   ceiling. A hit past it returns NULL, as no hit does. This supersedes the part of ADR 0133
   that tied the snippet's cap to the ceiling; the rest of 0133 stands.
3. **The tombstone rule fires on a lone segment.** `bm25_merge_select` returns early only
   for an empty catalog. A one-segment index at or past 15% tombstoned is rewritten without its
   dead documents by the next merge, which `VACUUM` attempts after it tombstones, and a
   rewrite of a fully dead lone segment leaves no segment. The threshold is unchanged
   (`BM25_MERGE_TOMBSTONE_FRAC`). The rewrite is whole even when the segment is larger than
   the maintenance memory budget: the budget trim keeps a lone tombstoned segment on purpose
   (dropping it would leave its dead documents in place for good), so the merge overshoots,
   with a WARNING once its accumulator passes twice the budget. Inserts into the index wait
   for the whole merge, which holds the seal/merge lock that every append needs in share mode.
4. **Keep the snippet's NULL outside a scoring scan, and document it** (README, ARCHITECTURE,
   `docs/grammar-mapping.md`, the `bm25_snippet.c` header). `sql/162` pins it with a
   plan guard so it cannot drift.

## Measurements

Peak RSS of the inserting backend (MB = 2^20 bytes), plain (non-cassert) PostgreSQL 18.6,
macOS, maximal 1,048,575-token document, before -> after. RSS was sampled with `ps -o rss`
every 5 ms for the backend's pid while a single `INSERT` ran (autovacuum off on the table),
and the largest sample is reported:

| Shape | `INSERT` only | `INSERT` with `seal_threshold = 4MB` |
|---|---|---|
| near-distinct | 290 MB -> 237 MB | 697 MB -> 457 MB (seals) |
| one term (flood) | 90 MB -> 86 MB | 90 MB -> 94 MB (does not seal) |

On the cassert build: near-distinct `INSERT` 285 MB -> 228 MB, with its seal 601-616 MB ->
385 MB; prose 137 MB -> 129 MB; flood 130 MB -> 122 MB. Allocated bytes at the seal's final
flush fell from 505 MB to 237 MB, which puts the accumulator at about 180 bytes per distinct
term on top of the document's 50 MB of buffered records. `bench/max_doc_append.sh`
measures time, not memory (plain build, minimum of 5 reps, two interleaved runs each):
near-distinct append 481-567 ms ->
457-501 ms, worst concurrent insert wait 119-173 ms -> 118-136 ms; flood and prose
unchanged (about 240 ms). Under `debug_budget = 4MB`, 400 documents of 500 distinct terms
seal into segments of at most 13 documents before and 33 after (cassert), 14 and 38 (plain).

## Alternatives considered

- **Cap the opportunistic seal's working set** (the issue's first suggestion), for example by
  skipping the seal when the pending list holds a document larger than some bound. The peak
  comes from one document that cannot be split, so a cap means deferring that seal to
  `VACUUM` or an explicit `bm25_seal`, which run the same accumulation and peak the same:
  it moves the peak into an autovacuum worker without lowering it. Cutting the per-term cost
  lowers it everywhere.
- **Recalibrate `bm25_accum_estimate_bytes`** (`AVG_TERM_ALLOC`, 4 bytes a position) to the
  smaller footprint. The estimator now over-counts, which is the safe direction (it can only
  make the merge trim refuse a set that would have fit), and recalibrating would move merge
  selections in existing suites for no correctness gain. Left; recorded in ARCHITECTURE.
- **Make the snippet's cap a GUC.** A knob for a cost bound invites setting it to the ceiling
  again; 65,535 matches the query cap and covers ordinary documents whole.
- **Raise an error from `bm25_snippet` outside a scoring scan.** Queries call it on rows a
  scoring scan did not produce (a `UNION ALL` branch, a filter-only plan the planner chose);
  an error would break them where NULL degrades. NULL with documentation was chosen.
- **A lower threshold for a lone segment.** The segment-count rule exists because rewriting
  costs a full copy; one threshold for all segments keeps the rewrite rate predictable.

## Consequences

- A one-segment index's statistics now track deletes at the same 15% granularity as a
  many-segment one. `VACUUM` of such an index may now rewrite it, which costs a copy of the
  live documents under the merge's lock, as it already did for any segment of a larger index.
  A one-segment index built before the budget existed, or under a larger one, can exceed
  `maintenance_work_mem` (or `autovacuum_work_mem`) during that rewrite; the WARNING names
  the segment, and inserts wait until the merge finishes. REINDEX rebuilds it in
  budget-sized segments.
- Tests that need a one-segment index carrying deleted documents (`sql/61`'s df > N regime,
  `sql/108`'s tombstone decay, `sql/124`'s stamped live-docs cut) can no longer reach that
  state through `VACUUM`; they tombstone through `bm25_debug_livedocs_clear`, by each row's
  rank by ctid. `sql/17` now reads 0 dead documents after its `VACUUM`. The df > N regime
  that `sql/61` guards remains reachable in production below the threshold.
- A stored column longer than 65,535 tokens is highlighted from its first 65,535 only;
  `sql/156` and `sql/161` moved with the cap.
- No format change and no catalog change.
- `sql/162_ceiling_costs` pins the four decisions; its first three sections fail on the
  previous code on both a cassert and a plain build.

## Addendum (2026-12-22)

The maintenance memory budget named in the Decision and Consequences is precisely what
`bm25_maintenance_budget_bytes` returns: `autovacuum_work_mem` only in an autovacuum worker
and only if it is set (its default of -1 falls back to `maintenance_work_mem`), otherwise
`maintenance_work_mem`. "`maintenance_work_mem` (or `autovacuum_work_mem`)" above means
that rule, not that an autovacuum worker always uses `autovacuum_work_mem`.
