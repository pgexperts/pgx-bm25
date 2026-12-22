use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/lib";
use Bm25LogCheck;

# Physical replication of documents written as several pending records (ADR 0038) and
# of (field, term) entries written as several same-term pieces (format v9, ADR 0131).
# Closes the follow-up both ADRs left open: no replica suite ever built such a
# document.
#
#  1. A streaming standby returns the primary's term, phrase and score answers for the
#     pending split documents and a wide one of hundreds of records (over 65,535
#     tokens, format v10), and again once the primary's seal has replayed.
#  2. The floor raise reaches a standby in the SAME replayed record as the document's
#     first part. Two archive-recovery nodes stop at that record, one just before it
#     and one just after: before, the floor is 8 and the document is not counted;
#     after, the floor is 9 and it is. pg_waldump names the record (the first Generic
#     record touching the index after the INSERT began), and every record of the
#     document must register the metapage first (block 0, ADR 0083's order).
#  3. The standby, promoted, seals a pending split document it received by replay and
#     answers as the primary does with that document still pending. Before that it
#     holds, by replay, parts 0..k of a document the primary is still appending (the
#     append parked at its second page allocation): it answers as before the insert.
#     The primary then dies with the document open; the promoted standby's seal over
#     that fragment succeeds and the row, inserted again, is found once.
#
# Scores are compared as (id, score rounded to 9 places) sets per query; a pending and
# a sealed document score identically (sql/159), which is what lets 3 compare across
# the seal.

my $primary = PostgreSQL::Test::Cluster->new('span_primary');
$primary->init(allows_streaming => 1, has_archiving => 1);
$primary->append_conf('postgresql.conf', qq{
autovacuum = off
checkpoint_timeout = 1h
max_wal_size = 10GB
});
$primary->start;

my $no_autoseal = q{SET bm25_native.seal_threshold = '1GB';};
my $pause_key = 1651323445;    # BM25_DEBUG_PAUSE_LOCKKEY
my $point = 10;                # pending_append_alloc

# d carries the corpus; f is the floor witness: one ordinary pending document, so its
# floor is 8 (the per-field doclen array) until a split document lands.
$primary->safe_psql('postgres', q{
CREATE EXTENSION bm25_native;
CREATE TABLE d (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX d_bm ON d USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
CREATE TABLE f (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX f_bm ON f USING bm25_native (body);
INSERT INTO f VALUES (1, 'an ordinary document');
} . <<'SQL');
-- Every question asked of the corpus, by name. A real table, so it survives the crash
-- (and, in t/042, replicates).
CREATE TABLE span_queries (name text PRIMARY KEY, q jsonb);
INSERT INTO span_queries
SELECT 't_' || t, bm25_term('body', t)
  FROM unnest(ARRAY['alpha', 'beta', 'delta', 'gamma', 'lead', 'tail', 'omega',
                    'term1', 'term750', 'term1500', 'mk300', 'mk9000',
                    'widestart', 'wd1', 'wd35000', 'wd70000', 'wideend']) t;
INSERT INTO span_queries VALUES
  ('p_wide_end',     bm25_phrase('body', 'wideend widetail')),
  ('p_wide_pair',    bm25_phrase('body', 'wd69999 wd70000')),
  ('p_wide_reverse', bm25_phrase('body', 'wd70000 wd69999', 0, true)),
  ('p_lead_gamma',   bm25_phrase('body', 'lead gamma')),
  ('p_gamma_tail',   bm25_phrase('body', 'gamma tail')),
  ('p_gamma_gamma',  bm25_phrase('body', 'gamma gamma')),
  ('p_omega_gamma',  bm25_phrase('body', 'omega gamma')),
  ('p_gamma_gamma_ordered', bm25_phrase('body', 'gamma gamma', 0, true)),
  ('p_term_pair',    bm25_phrase('body', 'term749 term750')),
  ('p_term_last',    bm25_phrase('body', 'term1499 term1500'));
-- A phrase at every marker, so some sit across a piece boundary: exact on both sides,
-- a wide unordered slop, and a control that must match nothing.
INSERT INTO span_queries
SELECT 'm' || lpad(g::text, 4, '0') || '_' || v.k,
       CASE v.k WHEN 'a' THEN bm25_phrase('body', 'gamma mk' || g)
                WHEN 'b' THEN bm25_phrase('body', 'mk' || g || ' gamma')
                WHEN 'c' THEN bm25_phrase('body', 'mk' || g || ' lead', 9000, false)
                ELSE bm25_phrase('body', 'mk' || g || ' tail') END
  FROM generate_series(300, 9000, 300) g, (VALUES ('a'), ('b'), ('c'), ('d')) v(k);

-- One line per query: the matching ids with their scores, as a set (ordered by id,
-- so equal-score ties cannot reorder it). The scan is the ranked one, because
-- bm25_score_key reads the score the ordered scan leaves behind.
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
$primary->safe_psql('postgres', q{CHECKPOINT});
$primary->backup('b');

my $standby = PostgreSQL::Test::Cluster->new('span_standby');
$standby->init_from_backup($primary, 'b', has_streaming => 1);
$standby->start;

sub answers
{
	my ($node) = @_;
	return $node->safe_psql('postgres',
		q{SET enable_seqscan = off; SELECT span_answers('d')});
}

sub meta
{
	my ($node, $idx) = @_;
	return $node->safe_psql('postgres',
		qq{SELECT min_read_version || ',' || pending_ndocs FROM bm25_stats('$idx')});
}

sub catch_up
{
	$primary->wait_for_catchup($standby, 'replay', $primary->lsn('insert'));
}

# ------------------------------------------------------------ the floor witness
my $l0 = $primary->lsn('insert');
$primary->safe_psql('postgres', $no_autoseal
	  . q{INSERT INTO f VALUES (2, 'lead ' || trim(repeat('gamma ', 20000)) || ' tail')});
my $l1 = $primary->lsn('insert');
my $rel = $primary->safe_psql('postgres', q{
SELECT '1663/' || (SELECT oid FROM pg_database WHERE datname = current_database())
       || '/' || pg_relation_filenode('f_bm')});

# ------------------------------------------------------------ 1. streaming, pending
$primary->safe_psql('postgres', $no_autoseal . <<'SQL');
-- The corpus, written in first-seen entry order:
--   2  'lead', 9,001 tokens of 'gamma' with a marker mkN every 300, then 'tail delta':
--      the oversized entry in the middle, its last piece followed by ordinary entries;
--   4  'gamma' alone, 20,000 times: three pieces;
--   5  9,000 x 'omega' then 9,000 x 'gamma': two oversized entries in one document;
--   6  'gamma' and 1,500 distinct terms: several records, no piece (ADR 0038);
--   1, 3, 7  ordinary documents, two of them sharing 'gamma', so idf carries the split
--      documents' df into their scores;
--  10  70,003 tokens, 70,000 of them distinct (format v10, ADR 0133): a wide document of
--      hundreds of records, whose last terms sit at positions past 65,535, so it raises
--      the floor to 10.
INSERT INTO d VALUES (1, 'alpha beta');
INSERT INTO d SELECT 2, 'lead ' || string_agg(CASE WHEN g % 300 = 0 THEN 'mk' || g
                                                   ELSE 'gamma' END, ' ' ORDER BY g)
                        || ' tail delta'
                FROM generate_series(1, 9001) g;
INSERT INTO d VALUES (3, 'gamma delta');
INSERT INTO d VALUES (4, trim(repeat('gamma ', 20000)));
INSERT INTO d VALUES (5, trim(repeat('omega ', 9000)) || ' ' || trim(repeat('gamma ', 9000)));
INSERT INTO d SELECT 6, 'gamma ' || string_agg('term' || k, ' ' ORDER BY k)
                FROM generate_series(1, 1500) k;
INSERT INTO d VALUES (7, 'gamma beta beta');
INSERT INTO d SELECT 10, 'widestart ' || string_agg('wd' || g, ' ' ORDER BY g)
                         || ' wideend widetail'
                FROM generate_series(1, 70000) g;
SQL
catch_up();

my $pending = answers($primary);
like($pending, qr/^t_gamma=2:[0-9.]+,3:[0-9.]+,4:[0-9.]+,5:[0-9.]+,6:[0-9.]+,7:[0-9.]+$/m,
	'the primary finds every gamma document');
like($pending, qr/^m4500_a=2:/m, 'a marker phrase inside the flood matches');
unlike($pending, qr/^m[0-9]{4}_d=./m, 'no marker control phrase matches');
is(answers($standby), $pending,
	'the standby returns the primary\'s answers for the pending split documents');
like($pending, qr/^p_wide_end=10:/m, 'a phrase past position 65,535 of the wide document matches');
is(meta($standby, 'd_bm'), '10,8', 'the standby sees the floor at 10 and eight documents pending');

# ------------------------------------------------------------ 2. the floor's record
my ($dump, $dump_err) = run_command([
	'pg_waldump', '-p', $primary->data_dir . '/pg_wal', '-s', $l0, '-e', $l1,
	'--rmgr=Generic', "--relation=$rel" ]);
my @recs = grep { /lsn: / } split /\n/, $dump;
cmp_ok(scalar @recs, '>=', 3, 'the split document was written as several records')
  or diag("pg_waldump: $dump_err");
is(scalar(grep { !m{blkref #0: rel \Q$rel\E (?:fork main )?blk 0\b} } @recs), 0,
	'every record of the document registers the metapage first');
my ($part0) = ($recs[0] // '') =~ m{lsn: ([0-9A-F]+/[0-9A-F]+)};
die "no Generic record for $rel between $l0 and $l1:\n$dump_err" unless $part0;

# Archive the segment holding the document, then recover two nodes from the same base
# backup to just before and just after its first record.
my $walfile = $primary->safe_psql('postgres', qq{SELECT pg_walfile_name('$l1')});
$primary->safe_psql('postgres', 'SELECT pg_switch_wal()');
$primary->poll_query_until('postgres',
	qq{SELECT last_archived_wal >= '$walfile' FROM pg_stat_archiver})
  or die "segment $walfile was never archived";

my %at;
foreach my $side ('before', 'after')
{
	my $n = PostgreSQL::Test::Cluster->new("span_target_$side");
	$n->init_from_backup($primary, 'b', has_restoring => 1);
	$n->append_conf('postgresql.conf', qq{
recovery_target_lsn = '$part0'
recovery_target_inclusive = } . ($side eq 'after' ? 'on' : 'off') . qq{
recovery_target_action = 'pause'
});
	$n->start;
	$n->poll_query_until('postgres',
		q{SELECT pg_get_wal_replay_pause_state() = 'paused'})
	  or die "recovery of $side never paused at $part0";
	$at{$side} = $n;
}
is(meta($at{before}, 'f_bm'), '8,1',
	'stopped just before the first record: floor 8, the document not yet counted');
is(meta($at{after}, 'f_bm'), '9,2',
	'stopped just after it: the floor is 9 in the record that counts the document');
$_->stop foreach values %at;

# ------------------------------------------------------------ 1. after the seal
$primary->safe_psql('postgres', q{SELECT bm25_seal('d_bm')});
catch_up();
is(meta($standby, 'd_bm'), '10,0', 'the seal replayed: nothing pending on the standby');
my $sealed = answers($primary);
is($sealed, $pending, 'the primary answers the same after its seal');
is(answers($standby), $sealed, 'and the standby returns those answers after replaying it');

# ------------------------------------------------------------ 3. promote and seal
$primary->safe_psql('postgres', $no_autoseal
	  . q{INSERT INTO d VALUES (8, trim(repeat('gamma ', 12000)) || ' mk300 ' || trim(repeat('gamma ', 3000)))});
catch_up();
my $with8 = answers($primary);
like($with8, qr/^t_gamma=2:[0-9.]+,3:[0-9.]+,4:[0-9.]+,5:[0-9.]+,6:[0-9.]+,7:[0-9.]+,8:/m,
	'the primary finds the new pending split document');
is(answers($standby), $with8, 'the standby agrees before promotion');

# An open document on the standby (spec section 1.1b): the primary's append of a split
# document parks at its SECOND pending_append_alloc, so parts 0..k are in WAL and the
# rest never will be. The same three-session wait as t/041's: A holds the pause lock and
# the insert waits at its first allocation; B queues behind it; A's release grants the
# insert's ShareLock and, on its release, B's, so the insert parks at the next one.
# Its records are not flushed until it commits, so a WAL switch flushes them and the
# standby replays them. Its walk ends inside the document, which therefore counts for
# nothing; the primary itself is not asked, because the parked insert holds d_bm's
# metapage. Then the primary dies with the document open, and the promoted standby
# must seal over the fragment and take the row again.
my $doc9 = q{'lead9 ' || trim(repeat('gamma ', 20000)) || ' tail9'};
my $holder = $primary->background_psql('postgres');
$holder->query_safe("SELECT pg_advisory_lock($pause_key, $point)");
my $parked = $primary->background_psql('postgres', on_error_stop => 0);
$parked->query_safe("SET application_name = 'parked'");
$parked->query_safe($no_autoseal);
$parked->query_safe("SET bm25_native.debug_pause = 'pending_append_alloc'");
$parked->query_until(qr/started/, qq{\\echo started
INSERT INTO d VALUES (9, $doc9);
});
my $waiting = q{
SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid)
 WHERE a.application_name = 'parked' AND l.locktype = 'advisory' AND NOT l.granted};
$primary->poll_query_until('postgres', $waiting, '1')
  or die 'the insert never reached its first allocation';
my $second = $primary->background_psql('postgres');
$second->query_safe("SET application_name = 'second_holder'");
$second->query_until(qr/started/, qq{\\echo started
SELECT pg_advisory_lock($pause_key, $point);
});
$primary->poll_query_until('postgres', q{
SELECT EXISTS (SELECT 1 FROM pg_locks l JOIN pg_stat_activity a USING (pid)
                WHERE a.application_name = 'second_holder'
                  AND l.locktype = 'advisory' AND NOT l.granted)})
  or die 'the second holder never queued behind the insert';
$holder->query_safe("SELECT pg_advisory_unlock($pause_key, $point)");
$primary->poll_query_until('postgres', qq{
SELECT EXISTS (SELECT 1 FROM pg_locks l JOIN pg_stat_activity a USING (pid)
                WHERE a.application_name = 'second_holder'
                  AND l.locktype = 'advisory' AND l.granted)
   AND ($waiting) = 1})
  or die 'the insert never reached its second allocation';

# After the switch the insert position sits past the next segment's page header, which
# replay does not reach until another record arrives; the flush position is the
# segment boundary that replaying the switch record ends at.
$primary->safe_psql('postgres', 'SELECT pg_switch_wal()');
$primary->wait_for_catchup($standby, 'replay', $primary->lsn('flush'));

sub ids
{
	my ($node, $q) = @_;
	return $node->safe_psql('postgres', qq{SET enable_seqscan = off;
SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '') FROM d WHERE body @@@ '$q'});
}

is(meta($standby, 'd_bm'), '10,2',
	'the standby replayed part 0 of the open document: it is counted as appended');
is(ids($standby, 'lead9') . ids($standby, 'tail9'), '',
	'the standby does not find the open document');
is(answers($standby), $with8,
	'with parts of an open document replayed, the standby answers as before the insert');

$primary->stop('immediate');
eval { $_->quit } foreach ($parked, $holder, $second);
$standby->promote;

my ($seal_ret, $seal_out, $seal_err) =
  $standby->psql('postgres', q{SELECT bm25_seal('d_bm')});
is($seal_ret, 0, 'the promoted standby seals over the fragment')
  or diag($seal_err);
is(meta($standby, 'd_bm'), '10,0', 'the promoted standby sealed every replayed document');
is(answers($standby), $with8,
	'after its seal the promoted standby answers as the primary did with doc 8 pending');
is($standby->safe_psql('postgres', q{SELECT count(*) FROM d WHERE id = 9}), '0',
	'the open document\'s row did not survive the primary');

$standby->safe_psql('postgres', $no_autoseal . qq{INSERT INTO d VALUES (9, $doc9)});
foreach my $state ('pending', 'sealed')
{
	$standby->safe_psql('postgres', q{SELECT bm25_seal('d_bm')}) if $state eq 'sealed';
	is(join(' ', map { ids($standby, $_) } 'lead9', 'tail9', '"gamma tail9"'),
		'9 9 9', "re-inserted on the promoted standby, the row is found once ($state)");
}

$standby->stop;
bm25_check_logs($primary, $standby, values %at);
done_testing();
