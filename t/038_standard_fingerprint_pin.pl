use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/lib";
use Bm25LogCheck;

# 038_standard_fingerprint_pin.pl -- the analyzer fingerprint of three standard-tokenizer
# configurations, pinned to LITERAL values per server major.
#
# Every other fingerprint check in the tree compares a stored fingerprint with a
# recomputed one (sql/04_build, sql/101, sql/102, t/006, t/007). Both sides run the same
# code, so a change to how the fingerprint is computed passes all of them while every
# existing index in the field silently stops matching, or worse, keeps matching after
# its tokenization changed. This suite is the one place that would notice: it holds the
# values a released binary computes, so a fingerprint that moves for the 'standard'
# tokenizer fails here unless the move is deliberate.
#
# It exists ahead of the 'cjk' tokenizer, which adds an eighth fingerprint component
# ONLY for a non-standard tokenizer and must leave every standard index's fingerprint
# byte-identical (no BM25_ANALYZER_REVISION bump, no REINDEX). Landing it on untouched
# analyzer code first is what made "still green afterwards" mean something.
#
# Why per major: component 7 (ADR 0114) hashes what the resolved Snowball dictionary
# does to a fixed word list, and PostgreSQL 18 updated Snowball, so 17 differs from
# 18 and 19. Recorded at analyzer revision 7 (#375) on 17.12, 18.6 and 19.0, with a
# UTF8 database under the C locale (component 6 is the database encoding, and the
# probe's UTF-8 list runs only in a UTF8 database). The cluster is initialized that way
# explicitly because TAP clusters otherwise take the runner's environment locale.
#
# A LEGITIMATE MOVE re-records the literals in the same change, with the reason in the
# commit: a BM25_ANALYZER_REVISION bump, a Snowball change in a minor release, or a new
# supported major (which has no entry below and fails until one is recorded).

my %pinned = (
	17 => { 'english/default' => 2524731866, 'english/none' => 88978574,
		'german/default' => 3642608977 },
	18 => { 'english/default' => 129988773, 'english/none' => 3719248873,
		'german/default' => 3875528932 },
	19 => { 'english/default' => 129988773, 'english/none' => 3719248873,
		'german/default' => 3875528932 },
);

my $node = PostgreSQL::Test::Cluster->new('fppin');
$node->init(extra => [ '--encoding=UTF8', '--locale=C' ]);
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION bm25_native');

my $major = int($node->safe_psql('postgres',
	"SELECT current_setting('server_version_num')::int / 10000"));
ok(exists $pinned{$major}, "a pinned fingerprint exists for server major $major")
  or diag("record this major's literals in $0 (see the header)");

is($node->safe_psql('postgres', 'SELECT getdatabaseencoding()'), 'UTF8',
	'the database is UTF8, as the literals assume');

$node->safe_psql('postgres', 'CREATE TABLE fp (id int, body text)');
$node->safe_psql('postgres',
	"INSERT INTO fp VALUES (1, 'the quick brown fox'), (2, 'der schnelle braune Fuchs')");

foreach my $cfg ('english/default', 'english/none', 'german/default')
{
	my ($lang, $stop) = split m{/}, $cfg;
	my $idx = 'fp_' . $lang . '_' . $stop;

	$node->safe_psql('postgres',
		"CREATE INDEX $idx ON fp USING bm25_native (body) "
	  . "WITH (language = '$lang', stopwords = '$stop')");

	# The value the scan and insert gates recompute, and the value CREATE INDEX stored.
	my $recomputed = $node->safe_psql('postgres',
		"SELECT bm25_debug_analyzer_fingerprint('$idx')");
	my $stored = $node->safe_psql('postgres',
		"SELECT (bm25_stats('$idx')).analyzer_fingerprint");

  SKIP:
	{
		skip "no pinned literal for major $major", 2 unless exists $pinned{$major};
		is($recomputed, $pinned{$major}{$cfg},
			"$cfg: recomputed fingerprint equals the pinned literal");
		is($stored, $pinned{$major}{$cfg},
			"$cfg: fingerprint stored at build equals the pinned literal");
	}
}

$node->stop;
bm25_check_logs($node);
done_testing();
