use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/lib";
use Bm25LogCheck;

# Crash recovery of documents written as several pending records (ADR 0038) and of
# (field, term) entries written as several same-term pieces (format v9, ADR 0131).
# Closes the follow-up both ADRs left open: no crash suite ever built such a document.
#
# (a) Committed multi-record and split documents, and a wide one of hundreds of records
#     (over 65,535 tokens, format v10), survive an immediate shutdown. They
#     are appended after the last checkpoint, so recovery REPLAYS every piece record
#     (and, with wal_consistency_checking on, as CI's hardening leg runs it, compares
#     each replayed page with the logged image). Term, phrase and score answers must be
#     what they were before the crash, while pending and again after a seal.
# (b) An append parked at pending_append_alloc on a LATER part, WAL flushed, crash: the
#     incomplete document of the spec's section 1.1b, reached through recovery. Two
#     shapes. In p the document is 'lead', 20,000 x 'gamma', 'tail': part 0 ('lead')
#     fits the anchor's tail page and each of the three gamma pieces needs a fresh page,
#     so parking at the SECOND allocation leaves part 0 and the first piece durable and
#     the piece's continuation never written -- a split entry cut short, under an
#     uncommitted TID. In v it is 'lead gamma' and 3,000 distinct terms, several records
#     with no piece (ADR 0038's shape, floor 8), because the defect this guards against
#     predates format v9. After recovery each fragment must be invisible; the committed
#     anchor, which shares 'gamma' and 'lead' with it, must score exactly as it does in
#     r, an index that never saw the insert, both before the seal and after it (a
#     fragment counted into N, avgdl or df would move that score); no initialised
#     PENDING page may sit outside the chain (t/028's check); the seal over the fragment
#     must succeed -- on the cassert leg it is the regression test for the drain's
#     per-field length assertion, which an incomplete document used to reach and trip;
#     a VACUUM must get through it; and the row, inserted again, must be found exactly
#     once, pending and sealed. pending_ndocs still counts the fragment until the seal:
#     it counts appended documents, and part 0 is where that count is taken.
# (c) The same parked append on an UNLOGGED index (ADR 0042): recovery resets the main
#     fork from the init fork, so the table comes back empty and the index must come
#     back empty and usable.
#
# Why the second allocation, and how. The pause point fires at every allocation, so
# the first hit would park the append before any piece exists. Session A holds the
# pause lock and both inserts wait on it, in ShareLock mode, at their first
# allocation. Session B then asks for the lock too and queues BEHIND them. When A
# releases, the lock manager grants the waiting ShareLocks in queue order and leaves B
# waiting; each insert releases its ShareLock at once, and the last release grants B
# the lock inside LockRelease itself, before that insert can reach its next
# allocation. So both inserts park again at their second allocation, every time:
# "B holds the lock and both inserts wait" is reachable only there.
#
# The same holds for three inserts as for one: an insert that releases its ShareLock
# and reaches its next allocation while another still holds one queues behind B, whose
# request conflicts with it, so it parks there too.
#
# One crash serves (a), (b) and (c): the parked inserts hold only their own indexes'
# metapages, and each crash restart is expensive under the cassert/UBSan legs. A parked
# insert holds three content locks and cannot be cancelled; only the immediate stop
# ends it (t/028).

use constant {
	PAGE_PENDING => 1 << 1,
	PAGE_DELETED => 1 << 9,
};

my $pause_key = 1651323445;    # BM25_DEBUG_PAUSE_LOCKKEY
my $point = 10;                # pending_append_alloc

my $node = PostgreSQL::Test::Cluster->new('term_span_crash');
$node->init;
# No checkpoint may fall between the appends and the crash, or recovery would replay
# nothing of them.
$node->append_conf('postgresql.conf', qq{
autovacuum = off
checkpoint_timeout = 1h
max_wal_size = 10GB
});
$node->start;

# No opportunistic seal: every seal below is one this suite asks for.
my $no_autoseal = q{SET bm25_native.seal_threshold = '1GB';};

$node->safe_psql('postgres', q{
CREATE EXTENSION bm25_native;
CREATE TABLE d (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX d_bm ON d USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
CREATE TABLE p (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX p_bm ON p USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
CREATE TABLE v (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX v_bm ON v USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
CREATE TABLE r (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX r_bm ON r USING bm25_native (body) INCLUDE (id) WITH (key_field = 'id');
CREATE UNLOGGED TABLE u (id int, body text) WITH (autovacuum_enabled = off);
CREATE INDEX u_bm ON u USING bm25_native (body);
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
$node->safe_psql('postgres', q{CHECKPOINT});

# ------------------------------------------------------------ (a) committed documents
$node->safe_psql('postgres', $no_autoseal . <<'SQL');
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

sub answers
{
	my ($tbl) = @_;
	return $node->safe_psql('postgres',
		qq{SET enable_seqscan = off; SELECT span_answers('$tbl')});
}

sub meta
{
	my ($idx) = @_;
	return $node->safe_psql('postgres',
		qq{SELECT min_read_version || ',' || pending_ndocs FROM bm25_stats('$idx')});
}

my $pre = answers('d');
like($pre, qr/^t_gamma=2:[0-9.]+,3:[0-9.]+,4:[0-9.]+,5:[0-9.]+,6:[0-9.]+,7:[0-9.]+$/m,
	'before the crash every gamma document is found');
like($pre, qr/^m4500_a=2:/m, 'a marker phrase inside the flood matches');
unlike($pre, qr/^m[0-9]{4}_d=./m, 'no marker control phrase matches');
like($pre, qr/^p_wide_end=10:/m, 'a phrase past position 65,535 of the wide document matches');
like($pre, qr/^p_wide_reverse=$/m, 'and its reversed control does not');
cmp_ok(scalar(my @dchain = chain_pages('d_bm')), '>=', 200,
	'the wide document spans hundreds of pending pages');
is(meta('d_bm'), '10,8', 'the wide document raised the floor to 10; eight are pending');

# ------------------------------------------------------------ (b) and (c): park, crash
# The anchor shares 'gamma' and 'lead' with both fragments, so their N, df and avgdl
# would reach its score. r holds it alone and never sees an insert: the control.
$node->safe_psql('postgres', q{
INSERT INTO p VALUES (1, 'gamma anchor document lead');
INSERT INTO v VALUES (1, 'gamma anchor document lead');
INSERT INTO r VALUES (1, 'gamma anchor document lead');
INSERT INTO u VALUES (1, 'anchor document already on the chain');
});
is(meta('p_bm') . ' ' . meta('v_bm'), '8,1 8,1', 'before the parked appends the floors are 8');
my $ref = answers('r');
like($ref, qr/^t_gamma=1:[0-9.]+$/m, 'the control finds and scores the anchor');

my $doc = q{'lead ' || trim(repeat('gamma ', 20000)) || ' tail'};
my $vdoc = q{(SELECT 'lead gamma ' || string_agg('term' || k, ' ' ORDER BY k) || ' tail'
                FROM generate_series(1, 3000) k)};
my %doc = (p => $doc, u => $doc, v => $vdoc);

my $holder = $node->background_psql('postgres');
$holder->query_safe("SELECT pg_advisory_lock($pause_key, $point)");

my %ins;
foreach my $t ('p', 'u', 'v')
{
	$ins{$t} = $node->background_psql('postgres', on_error_stop => 0);
	$ins{$t}->query_safe("SET application_name = 'parked_$t'");
	$ins{$t}->query_safe($no_autoseal);
	$ins{$t}->query_safe("SET bm25_native.debug_pause = 'pending_append_alloc'");
	$ins{$t}->query_until(qr/started/, qq{\\echo started
INSERT INTO $t VALUES (2, $doc{$t});
});
}

my $waiting = q{
SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid)
 WHERE a.application_name IN ('parked_p', 'parked_u', 'parked_v')
   AND l.locktype = 'advisory' AND NOT l.granted};
$node->poll_query_until('postgres', "$waiting", '3')
  or die 'the inserts never reached their first allocation';

my $second = $node->background_psql('postgres');
$second->query_safe("SET application_name = 'second_holder'");
$second->query_until(qr/started/, qq{\\echo started
SELECT pg_advisory_lock($pause_key, $point);
});
$node->poll_query_until('postgres', q{
SELECT EXISTS (SELECT 1 FROM pg_locks l JOIN pg_stat_activity a USING (pid)
                WHERE a.application_name = 'second_holder'
                  AND l.locktype = 'advisory' AND NOT l.granted)})
  or die 'the second holder never queued behind the inserts';

$holder->query_safe("SELECT pg_advisory_unlock($pause_key, $point)");
$node->poll_query_until('postgres', qq{
SELECT EXISTS (SELECT 1 FROM pg_locks l JOIN pg_stat_activity a USING (pid)
                WHERE a.application_name = 'second_holder'
                  AND l.locktype = 'advisory' AND l.granted)
   AND ($waiting) = 3})
  or die 'the inserts never reached their second allocation';

# An INSERT's records are not flushed until it commits; this flushes what the parked
# ones already wrote, part 0 and the record after it.
$node->safe_psql('postgres', 'SELECT pg_switch_wal()');
$node->stop('immediate');
eval { $_->quit } foreach (values %ins, $holder, $second);
$node->start;

# ------------------------------------------------------------ (a) after recovery
is(answers('d'), $pre, 'after recovery the pending answers are the pre-crash answers');
is(meta('d_bm'), '10,8', 'after recovery the floor is 10 and eight documents are pending');
$node->safe_psql('postgres', q{SELECT bm25_seal('d_bm')});
is(meta('d_bm'), '10,0', 'the post-recovery seal drained every part; the floor stays 10');
is(answers('d'), $pre, 'after the seal the answers are still the pre-crash answers');

# ------------------------------------------------------------ (b) the parked append
# Pages that are initialised PENDING pages, not freed, and not on the chain.
sub stray_pending
{
	my ($idx) = @_;
	my %flags = map { split /:/ } split /,/, $node->safe_psql('postgres', qq{
SELECT string_agg(b || ':' || bm25_debug_page_flags('$idx', b), ',')
  FROM generate_series(1, bm25_debug_npages('$idx')::int - 1) b});
	my %chain = map { $_ => 1 } chain_pages($idx);
	return sort { $a <=> $b } grep {
		($flags{$_} & PAGE_PENDING) && !($flags{$_} & PAGE_DELETED) && !$chain{$_}
	} keys %flags;
}

sub chain_pages
{
	my ($idx) = @_;
	return grep { length } split /,/, $node->safe_psql('postgres', qq{
SELECT string_agg(p::text, ',' ORDER BY n)
  FROM generate_series(0, 1000) n, LATERAL bm25_debug_pending_nth_page('$idx', n) p
 WHERE p IS NOT NULL});
}

# The ids a query finds, through the index.
sub ids
{
	my ($tbl, $q) = @_;
	return $node->safe_psql('postgres', qq{SET enable_seqscan = off;
SELECT coalesce(string_agg(id::text, ',' ORDER BY id), '') FROM $tbl WHERE body @@@ '$q'});
}

sub seal_succeeds
{
	my ($idx) = @_;
	my ($ret, $out, $err) = $node->psql('postgres', qq{SELECT bm25_seal('$idx')});
	diag($err) if $ret;
	return $ret == 0;
}

# The fragment really is on disk: part 0 counted the document (and, in p, raised the
# floor) in the same record, and the record after it is on a page linked after the
# anchor's.
is(meta('p_bm'), '9,2',
	'part 0 of the parked split append was replayed: floor 9, two documents pending');
is(meta('v_bm'), '8,2',
	'part 0 of the parked multi-record append was replayed: floor 8, two documents pending');
foreach my $t ('p', 'v')
{
	is(scalar(my @c = chain_pages("${t}_bm")), 2,
		"$t: the chain is the anchor's page and the next record's; the rest is missing");
	is(join(',', stray_pending("${t}_bm")), '',
		"$t: no initialised PENDING page is left outside the chain");
	is(ids($t, 'gamma') . '|' . ids($t, 'lead'), '1|1',
		"$t: the fragment is not found; the committed anchor is");
	is(answers($t), $ref,
		"$t: pending, the anchor scores as in the index that never saw the insert");
}
is(ids('v', 'term1') . ids('v', 'tail'), '', 'v: nor through the terms only the fragment holds');

foreach my $t ('p', 'v')
{
	ok(seal_succeeds("${t}_bm"),
		"$t: the seal over the fragment succeeds (on cassert, the drain assertion holds)");
	is(answers($t), $ref, "$t: sealed, the anchor still scores as in the control");
	is(ids($t, 'gamma'), '1', "$t: the fragment stays invisible after the seal");
	$node->safe_psql('postgres', qq{VACUUM $t});
}
is(meta('p_bm') . ' ' . meta('v_bm'), '9,0 8,0', 'a seal and a VACUUM get through each fragment');

$node->safe_psql('postgres', $no_autoseal . qq{INSERT INTO p VALUES (2, $doc)});
$node->safe_psql('postgres', $no_autoseal . qq{INSERT INTO v VALUES (2, $vdoc)});
foreach my $state ('pending', 'sealed')
{
	if ($state eq 'sealed')
	{
		$node->safe_psql('postgres', qq{SELECT bm25_seal('$_')}) foreach ('p_bm', 'v_bm');
	}
	is(join(' ', map { ids('p', $_) } 'gamma', 'lead', '"lead gamma"', '"gamma tail"'),
		'1,2 1,2 2 2', "p: re-inserted, the row is found once ($state)");
	is(join(' ', map { ids('v', $_) } 'gamma', 'term1', 'term3000', '"term2999 term3000"'),
		'1,2 2 2 2', "v: re-inserted, the row is found once ($state)");
}
is($node->safe_psql('postgres', q{SELECT (SELECT count(*) FROM p) || ',' || (SELECT count(*) FROM v)}),
	'2,2', 'each heap holds the anchor and the re-inserted row');

# ------------------------------------------------------------ (c) the unlogged index
is($node->safe_psql('postgres', q{SELECT count(*) FROM u}), '0',
	'the unlogged table is empty after recovery');
is(ids('u', 'anchor') . ids('u', 'gamma'), '',
	'the unlogged index reads as empty, the parked fragment included');
is(join(',', stray_pending('u_bm')), '',
	'no initialised PENDING page is left outside the unlogged index\'s chain');
$node->safe_psql('postgres', q{SELECT bm25_seal('u_bm')});
$node->safe_psql('postgres', q{VACUUM u});
$node->safe_psql('postgres', $no_autoseal . qq{INSERT INTO u VALUES (2, $doc)});
is(ids('u', 'gamma') . '|' . ids('u', '"gamma tail"'), '2|2',
	'the unlogged index accepts the split document again; found once (pending)');
$node->safe_psql('postgres', q{SELECT bm25_seal('u_bm')});
is(ids('u', 'gamma') . '|' . ids('u', '"lead gamma"'), '2|2',
	'and found once after a seal');

$node->stop;
bm25_check_logs($node);
done_testing();
