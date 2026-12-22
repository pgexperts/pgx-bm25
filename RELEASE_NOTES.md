# Release notes

## 1.1.0 (source: see tag v1.1.0-source)

1.1.0 moves the on-disk format to version 10 and changes the `standard` tokenizer. The
extension SQL is unchanged: `bm25_native--1.0.sql` is the same script as in 1.0.x and the
SQL extension version stays `1.0`.

### Upgrading from 1.0.x

- **Install the new binary on every node first, standbys before the primary.** A standby on
  the old binary still replays the primary's WAL, but queries on it fail: on the analyzer
  fingerprint once the primary's indexes are rebuilt, and on the format gate once an index's
  floor reaches 9 or 10.
- **`ALTER EXTENSION bm25_native UPDATE` has nothing to apply.** There is no update script,
  because no SQL changed.
- **`REINDEX` every bm25_native index.** The analyzer revision moves from 6 to 7 (see the
  first fix below), and the revision is part of every index's analyzer fingerprint, so every
  index is refused until it is rebuilt, whatever its tokenizer or encoding. Scans fail with
  `analyzer fingerprint mismatch ... REINDEX`, and `INSERT` and non-HOT `UPDATE` fail with
  `analyzer fingerprint mismatch on insert`. Setting `require_analyzer_match = false` is not
  a safe way to defer it: the index keeps the old terms, queries silently miss rows, and rows
  written meanwhile are stored under the new rules beside them (ADR 0130).
- **No `bm25_upgrade` step is needed for the format change.** Indexes written by 1.0.x
  (format 8) are valid format 9 and 10 indexes and are read as before; there is no
  upgrade transform. That the format is readable does not remove the `REINDEX` above: the
  analyzer fingerprint still refuses the index until it is rebuilt. An index raises its `min_read_version` only when a pending write first
  needs a new capability: to 9 for a split term entry, to 10 for a pending document of more
  than 65,535 tokens. A plain `CREATE INDEX` or `REINDEX` writes no pending records and
  raises neither (ADRs 0131, 0133). pg_upgrade copies the index unchanged.
- **Downgrading to 1.0.x requires a `REINDEX` with the 1.0.x binary.** A 1.0.x binary
  refuses an index whose floor has reached 9 or 10 (ADRs 0131, 0133), and an index rebuilt
  under 1.1.0 carries the analyzer revision 7 fingerprint, which a 1.0.x binary does not
  match (ADR 0130). Under 1.0.x that `REINDEX` refuses a row of more than 65,535 tokens, so
  such rows must be shortened or removed first. A `cjk` index has no 1.0.x equivalent: a
  1.0.x binary resolves its tokenizer as `standard` and refuses it on the fingerprint
  (ADR 0129), so drop it, or recreate it as a `standard` index, before downgrading.

### Enhancements

- **Opt-in CJK bigram tokenizer, `tokenizer = 'cjk'`** (`c8f1851`). Han, kana and Hangul
  runs are indexed as overlapping bigrams (one position each) through the same analyzer that
  index and query share; words in other scripts keep the standard dictionary pipeline.
  Fullwidth ASCII and halfwidth katakana are width-folded, a variation selector after a CJK
  character is dropped from the term so spellings with and without one match, wildcard
  patterns are checked on the folded form, and snippets merge overlapping bigram hits and
  cut excerpts between analyzer units while still honouring `max_num_chars`. The tokenizer
  is accepted in UTF-8 databases only, and an existing `standard` index's fingerprint does
  not change because of it (ADRs 0129, 0130; also `9154898`, `21839c7`, `31a0e1c`,
  `8e09554`, `4a193e1`, `a4584d7`, `710f6e2`).
- **Per-document token ceiling raised to 1,048,575 (format v10)** (`6363c32`). `INSERT` and
  `CREATE INDEX` both accept a document of up to 1,048,575 tokens across its indexed columns,
  where 1.0.x refused anything over 65,535 on both paths; under `tokenizer = 'cjk'` that is
  about 1.05 million CJK characters. The ceiling now bounds the memory and lock hold of one
  insert (a maximal document took 0.2-0.5 s and roughly 90-240 MB to append in the measured
  cases; ADR 0134). `bm25_snippet` keeps its own per-field cap (see Fixes). Query text keeps its own 65,535-token
  limit (ADR 0133, superseding ADR 0079).
- **PostgreSQL 19.0 in CI** (`863594c`, `8b12426`). CI now tests PostgreSQL 19.0 instead of its release
  candidate, and the source-built hardening and ASan legs move to 17.12, 18.7 and 19.0
  (ADR 0128 addendum). Two report-only benchmarks were added: CJK build and query, and
  maximal-document append.

### Fixes

- **The standard tokenizer kept Unicode punctuation inside terms** (`4432e1e`). In a UTF-8
  database every non-ASCII character counted as a word character, so curly quotes, dashes,
  ellipses and CJK punctuation were stored inside the neighbouring term and a search for
  `quoted` silently missed “quoted”. Such characters now separate words, using the
  same separator table as the `cjk` tokenizer, and U+0080-U+00FF follows the LATIN1 word table
  (so the no-break space, guillemets and the middle dot separate too). Stored terms change,
  so the analyzer revision moves to 7 and every index needs a `REINDEX`; other encodings
  are unchanged (ADR 0130).
- **An interrupted multi-record pending insert skewed statistics** (`0411992`). An ERROR or a
  crash between the records of a document too large for one pending page left a fragment
  whose stored lengths were counted in the document count, average length and document
  frequencies, so scores moved at the next seal, and an assert-enabled build trapped in the
  seal. Every record but a document's last now carries a continuation marker, and a document
  whose end never arrives is not counted, expanded or sealed. Fragments left by a 1.0.x
  binary cannot be recognised and are handled as before (ADR 0132).
- **Analysis was not stopped at the token ceiling, and query text was uncapped** (`c4da8f0`).
  `CREATE INDEX` and `INSERT` analysed a whole field before comparing it with the ceiling,
  and query text was never compared with it, so one very large value could take a backend to
  more than a gigabyte of memory before being refused. Analysis now stops at the first token
  past the remaining budget, and query text over 65,535 tokens is refused with SQLSTATE
  54000. When analysis stopped early, the refusal's DETAIL gives the count as a lower bound
  ("at least N tokens").
- **`bm25_snippet` analysed its text argument without a limit** (`2d59eab`, `2cff741`). The
  text passed to `bm25_snippet` is not bounded by any ingest ceiling, so a large literal
  could exhaust a backend's memory. It now analyses at most 65,535 tokens of each field value,
  a per-call bound independent of the 1,048,575-token document ceiling. A stored column
  longer than that is highlighted from its first 65,535 tokens, and a match only past them
  returns NULL, as no match does (ADR 0079 addenda, ADRs 0133, 0134).
- **Each leaf of a jsonb query tree had its own token budget** (`0d5e778`). A tree of many
  leaves could analyse many times the 65,535-token query limit. The leaves of one tree now
  share a single budget in the scorer and in `bm25_snippet`, and a tree past it raises the
  existing 54000 error; plain text queries and single-leaf trees are unchanged.
- **`INSERT` refused rows that `CREATE INDEX` indexed: one term repeated too often**
  (`c44686e`). A pending `(field, term)` entry had to fit one page, so a term repeated more
  than about 8,000 times in one field was refused at `INSERT` while a rebuild indexed the
  same row. Such an entry is now written as same-term pieces across pending records (format
  v9), and a document holding one raises the index's floor to 9 (ADR 0131).
- **An assert-enabled build could trap in the pending phrase check on an invalidated piece**
  (`08da9fb`). When a query's walk of the pending list met an invalidated piece of a split
  term entry directly after a valid piece of the same term, the continuation check compared
  the two row identifiers before testing validity, and an assert-enabled build stopped there.
  Validity is now tested first. Production builds already skipped the record, so their
  answers do not change (ADR 0131 addendum).
- **Lower peak memory for very large documents** (`2cff741`). The accumulator and the pending
  append keep short position lists inline and start each term with one posting slot, so a
  distinct term costs about 250 bytes instead of about 640. For a near-distinct
  1,048,575-token document on a plain PostgreSQL 18.6 build, the inserting backend's peak RSS
  fell from about 290 MB to 237 MB for the `INSERT` alone and from about 697 MB to 457 MB
  when the same `INSERT` also sealed (`seal_threshold = 4MB`). A build or seal can still
  hold its budget plus one document's share, because a document is never split across
  segments; the README gives the sizing rule (ADR 0134).
- **A lone segment kept its deleted documents** (`2cff741`). The merge's tombstone rule fired
  only when the index had more than one segment, so a one-segment index counted its deleted
  rows in N and the average document length indefinitely. A lone segment 15% or more deleted
  is now rewritten by the next merge, including the one `VACUUM` attempts. The rewrite is
  whole even past the maintenance memory budget: it logs a WARNING naming the segment once
  its memory passes twice the budget, and inserts into the index wait until it finishes
  (ADR 0134).
- **`bm25_snippet` needs an ordered scan, now documented** (`2cff741`). `bm25_snippet`
  returns NULL unless the query runs an ordered `ORDER BY col &@@ q` index scan (a bare `@@@`
  filter, a bitmap scan or a sequential scan registers no query); this was always so and is
  now stated in the README,
  `docs/grammar-mapping.md` and ARCHITECTURE.md, and pinned by a regression test (ADR 0134).
