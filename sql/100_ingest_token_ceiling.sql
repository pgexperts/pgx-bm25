-- 100_ingest_token_ceiling: both ingest paths agree on what is indexable (#158).
--
-- The INSERT path has always capped a document's tokens; CREATE INDEX bypasses the
-- pending list entirely and feeds the accumulator, whose AccumPosting.tf is uint32, so it
-- had no ceiling at all.
--
-- The consequence was not a missing check in the abstract: the SAME ROW was accepted or
-- rejected depending on index-creation order. Load-then-index worked; index-then-load
-- did not, for byte-identical data. And it was durable rather than a one-off, because
-- REINDEX takes the builder path -- an index in that state rebuilt into the same state
-- instead of surfacing the limit.
--
-- The ceiling was 65,535 tokens, the width of the pending entry's on-disk tf, until v9
-- let an entry be written as pieces. Since v10 it is BM25_DOC_TOKEN_LIMIT = 1,048,575 on
-- both paths (ADR 0133); this suite pins the agreement at the new number.
CREATE EXTENSION bm25_native;

-- 1,100,000 tokens, comfortably over the 1,048,575 ceiling.
CREATE TABLE ceil_a (id int primary key, body text);
INSERT INTO ceil_a SELECT 1, (SELECT string_agg('t'||(g % 5000), ' ') FROM generate_series(1,1100000) g);

\set VERBOSITY terse
-- LOAD THEN INDEX. This used to succeed and produce a sealed segment carrying a tf no
-- INSERT could write; it now refuses, like the other path.
CREATE INDEX ceil_a_bm ON ceil_a USING bm25_native (body);
\set VERBOSITY default

-- INDEX THEN LOAD. Refused the same way.
CREATE TABLE ceil_b (id int primary key, body text);
CREATE INDEX ceil_b_bm ON ceil_b USING bm25_native (body);
\set VERBOSITY terse
INSERT INTO ceil_b SELECT 1, (SELECT string_agg('t'||(g % 5000), ' ') FROM generate_series(1,1100000) g);
\set VERBOSITY default

-- The ceiling is on the DOCUMENT, summed across fields -- not per field. Two fields of
-- 600,000 tokens each is 1,200,000 for the row, so it is refused even though neither
-- column reaches the limit alone. This is the case a per-field check would have missed.
CREATE TABLE ceil_multi (id int primary key, a text, b text);
INSERT INTO ceil_multi SELECT 1,
  (SELECT string_agg('x'||(g % 5000), ' ') FROM generate_series(1,600000) g),
  (SELECT string_agg('y'||(g % 5000), ' ') FROM generate_series(1,600000) g);
\set VERBOSITY terse
CREATE INDEX ceil_multi_bm ON ceil_multi USING bm25_native (a, b);
\set VERBOSITY default

-- A document just UNDER the ceiling still indexes on both paths, so the cap did not
-- swallow the useful range. 1,000,000 tokens, and 70,000 distinct ones: the old
-- ceiling's over-limit case, which both paths refused before v10.
CREATE TABLE ceil_ok (id int primary key, body text);
INSERT INTO ceil_ok SELECT 1, (SELECT string_agg('u'||(g % 70000), ' ') FROM generate_series(1,1000000) g);
CREATE INDEX ceil_ok_bm ON ceil_ok USING bm25_native (body);
SET enable_seqscan = off;
SELECT count(*) AS builder_path_ok FROM ceil_ok WHERE body @@@ 'u42';
-- And the same size through the INSERT path.
INSERT INTO ceil_ok SELECT 2, (SELECT string_agg('v'||(g % 70000), ' ') FROM generate_series(1,1000000) g);
SELECT count(*) AS insert_path_ok FROM ceil_ok WHERE body @@@ 'v42';
RESET enable_seqscan;

DROP TABLE ceil_ok;
DROP TABLE ceil_multi;
DROP TABLE ceil_b;
DROP TABLE ceil_a;
DROP EXTENSION bm25_native;
