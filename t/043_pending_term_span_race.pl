use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/lib";
use Bm25LogCheck;

# Small INSERTs racing INSERTs of split documents (format v9, ADR 0131), in t/015's
# shape: one session streams documents whose 'gamma' entry is cut into pieces, the
# other streams one-line documents, both into the same pending list.
#
# What must hold: a split document's records are CONSECUTIVE in the chain, because the
# drain and every per-document reader reassemble a document from consecutive same-TID
# records and a continuation piece from the record right before it. Only the metapage
# buffer, held EXCLUSIVE across all of an append's parts, keeps another appender out
# from between them (PEND-19). If a small insert landed between two pieces, the drain
# would refuse the continuation (INDEX_CORRUPTED) or attribute positions to the wrong
# document. So: every small row is found, each split document is found by phrases at
# both of its ends and nowhere else, and every answer -- term, phrase and score -- is
# what CREATE INDEX gives for the same rows, pending and again after a seal.
#
# The overlap of the two streams is not guaranteed, as in t/015; with the property
# intact every assertion here is exact however they interleave, so this cannot
# false-fail, and a lost overlap only makes a regression less certain to show.

my $node = PostgreSQL::Test::Cluster->new('term_span_race');
$node->init;
$node->start;

my $no_autoseal = q{SET bm25_native.seal_threshold = '1GB';};
my $nsplit = 30;
my $nsmall = 2000;

$node->safe_psql('postgres', qq{
CREATE EXTENSION bm25_native;
CREATE TABLE c (id int, body text);
CREATE INDEX c_bm ON c USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
CREATE TABLE span_queries (name text PRIMARY KEY, q jsonb);
INSERT INTO span_queries VALUES
  ('t_gamma',  bm25_term('body', 'gamma')),
  ('t_racer',  bm25_term('body', 'racer')),
  ('t_common', bm25_term('body', 'common'));
INSERT INTO span_queries
SELECT 'p' || lpad(i::text, 2, '0') || v.k,
       CASE v.k WHEN 'a' THEN bm25_phrase('body', 'lead' || i || ' gamma')
                ELSE bm25_phrase('body', 'gamma tail' || i) END
  FROM generate_series(1, $nsplit) i, (VALUES ('a'), ('b')) v(k);
} . <<'SQL');
CREATE FUNCTION span_answers(tbl regclass) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    q   record;
    r   text;
    acc text := '';
BEGIN
    FOR q IN SELECT name, span_queries.q FROM span_queries ORDER BY name LOOP
        EXECUTE format('SELECT string_agg(id || '':'' || s, '','' ORDER BY id)
                          FROM (SELECT id, round(bm25_score_key(id)::numeric, 9) AS s
                                  FROM %s WHERE body @@@ $1 ORDER BY body &@@ $1) x', tbl)
           INTO r USING q.q;
        acc := acc || q.name || '=' || coalesce(r, '') || E'\n';
    END LOOP;
    RETURN acc;
END $$;
SQL

# The split documents: 9,000 to 23,500 x 'gamma', so two to three pieces each, between
# a leading and a trailing term of their own.
my $h = $node->background_psql('postgres');
$h->query_until(qr//, $no_autoseal . qq{
DO \$\$
BEGIN
  FOR i IN 1..$nsplit LOOP
    INSERT INTO c VALUES (i, 'common lead' || i || ' '
                             || trim(repeat('gamma ', 9000 + 500 * i)) || ' tail' || i);
  END LOOP;
END \$\$;
});

$node->safe_psql('postgres', $no_autoseal . qq{
DO \$\$
BEGIN
  FOR i IN 1..$nsmall LOOP
    INSERT INTO c VALUES (1000 + i, 'common racer tok' || i);
  END LOOP;
END \$\$;
});

$h->quit;

sub found
{
	my ($q) = @_;
	return $node->safe_psql('postgres',
		qq{SET enable_seqscan = off; SELECT count(*) FROM c WHERE body @@@ '$q'});
}

is($node->safe_psql('postgres', 'SELECT count(*) FROM c'), $nsplit + $nsmall,
	'both writers committed everything');
is(found('racer'), $nsmall, 'every small document is found through the index');
is(found('gamma'), $nsplit, 'every split document is found through the index');
is(found('common'), $nsplit + $nsmall, 'no document is lost');
is($node->safe_psql('postgres', q{SELECT min_read_version FROM bm25_stats('c_bm')}), '9',
	'the split documents raised the floor');

# The reference: the same rows through CREATE INDEX, which writes no pending records.
$node->safe_psql('postgres', q{
CREATE TABLE cb AS SELECT * FROM c ORDER BY id;
CREATE INDEX cb_bm ON cb USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
});
my $built = $node->safe_psql('postgres',
	q{SET enable_seqscan = off; SELECT span_answers('cb')});
my @own = grep { /^p(\d\d)[ab]=(\d+):[0-9.]+$/ && $1 == $2 } split /\n/, $built;
is(scalar @own, 2 * $nsplit,
	'reference: each split document alone matches the phrases at both of its ends');

is($node->safe_psql('postgres', q{SET enable_seqscan = off; SELECT span_answers('c')}),
	$built, 'pending answers equal the CREATE INDEX answers for the same rows');
$node->safe_psql('postgres', q{SELECT bm25_seal('c_bm')});
is($node->safe_psql('postgres', q{SELECT pending_ndocs FROM bm25_stats('c_bm')}), '0',
	'the seal drained every document');
is($node->safe_psql('postgres', q{SET enable_seqscan = off; SELECT span_answers('c')}),
	$built, 'sealed answers equal the CREATE INDEX answers');

$node->stop;
bm25_check_logs($node);
done_testing();
