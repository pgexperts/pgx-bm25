use strict;
use warnings;
use Encode qw(encode decode);
use FindBin;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use lib "$FindBin::RealBin/lib";
use Bm25LogCheck;
use JSON::PP;

# 040_cjk_oracle.pl -- a tokenizer = 'cjk' index ranks exactly as an independent model
# of the design says it should (design spec 2026-12-17, section 4.6).
#
# t/001_oracle.pl checks the BM25 arithmetic by feeding the Python oracle the tokens the
# index's own analyzer produced, which cannot catch a tokenization error. This suite
# does the opposite for 'cjk': test/oracle/bm25_oracle.py re-implements the width fold,
# the classification and the bigram rule from the design text (its ranges are restated
# there, not taken from src/bm25_cjk.c), tokenizes the RAW documents and queries itself,
# and the index's ranked ids must equal the oracle's for every query. A disagreement in
# a term, a run boundary, a fold or a document length moves some score.
#
# The oracle's WORD path lowercases ASCII and does not stem and keeps stopwords, so the
# corpora use only English words the english stemmer leaves intact and no stopwords;
# the suite asserts that precondition rather than trusting it. Documents are inserted
# in id order with no updates, so equal scores order by id on both sides. The file
# stays 7-bit: non-ASCII text is written as \x{...} escapes.

my $node = PostgreSQL::Test::Cluster->new('cjkoracle');
$node->init(extra => [ '--encoding=UTF8', '--locale=C' ]);
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION bm25_native');

sub u8 { return encode('UTF-8', $_[0]); }

sub q8
{
    my ($sql) = @_;
    return $node->safe_psql('postgres',
        "SET client_encoding = 'UTF8'; SET enable_seqscan = off; " . u8($sql));
}

sub sql_lit
{
    (my $s = $_[0]) =~ s/'/''/g;
    return "'$s'";
}

# The spec's match corpus (section 4.2), all thirteen rows.
my @corpus_a = (
    "\x{5168}\x{6587}\x{691C}\x{7D22}\x{306F}\x{4FBF}\x{5229}\x{3067}\x{3059}",
    "\x{4E2D}\x{6587}\x{5206}\x{8BCD}\x{5F88}\x{91CD}\x{8981}",
    "\x{D55C}\x{AD6D}\x{C5B4} \x{AC80}\x{C0C9} \x{C5D4}\x{C9C4}",
    "\x{6771}\x{4EAC}\x{90FD}\x{306B}\x{4F4F}\x{3093}\x{3067}\x{3044}\x{307E}\x{3059}",
    "\x{4EAC}\x{90FD}\x{306F}\x{53E4}\x{3044}\x{753A}\x{3067}\x{3059}",
    "\x{6771}\x{4EAC}\x{3001}\x{4EAC}\x{90FD}\x{3001}\x{5927}\x{962A}\x{3092}\x{65C5}\x{884C}\x{3057}"
      . "\x{305F}",
    "PostgreSQL\x{306E}\x{5168}\x{6587}\x{691C}\x{7D22}",
    "\x{732B} \x{3068} \x{72AC}",
    "\x{9ED2}\x{732B}\x{304C}\x{3044}\x{308B}",
    "\x{FF30}\x{FF4F}\x{FF53}\x{FF54}\x{FF47}\x{FF52}\x{FF45}\x{FF33}\x{FF31}\x{FF2C}\x{5165}\x{9580}",
    "\x{FF76}\x{FF9E}\x{FF72}\x{FF84}\x{FF9E}\x{FF8C}\x{FF9E}\x{FF6F}\x{FF78}",
    "\x{30AC}\x{30A4}\x{30C9}\x{30D6}\x{30C3}\x{30AF}\x{3092}\x{8AAD}\x{3080}",
    "\x{767D}\x{732B}",
);
my @queries_a = (
    "\x{691C}\x{7D22}",
    "PostgreSQL \x{691C}\x{7D22}",
    "\x{6771}\x{4EAC}\x{90FD}",
    "\x{30AC}\x{30A4}\x{30C9}\x{30D6}\x{30C3}\x{30AF}",
    "\x{4E2D}\x{6587} \x{D55C}\x{AD6D}\x{C5B4}",
);

# A longer mixed corpus: several scripts in one document, ASCII words between CJK runs,
# fullwidth and halfwidth forms, CJK and ASCII punctuation, and a document that repeats
# terms so tf and length both vary.
my @corpus_b = (
    "\x{6771}\x{4EAC}\x{30BF}\x{30EF}\x{30FC}\x{306E}\x{8FD1}\x{304F}\x{3067}ramen\x{3092}\x{98DF}"
      . "\x{3079}\x{305F}\x{3002}tokyo travel",
    "\x{4EAC}\x{90FD}\x{306E}\x{5BFA}\x{3068}\x{795E}\x{793E}\x{3092}\x{5DE1}\x{308B}\x{65C5}\x{884C}"
      . " kyoto map",
    "\x{5927}\x{962A}\x{57CE}\x{3001}\x{901A}\x{5929}\x{95A3}\x{3001}\x{9053}\x{9813}\x{5800} osaka food",
    "\x{C11C}\x{C6B8}\x{C758} \x{C9C0}\x{D558}\x{CCA0} \x{B178}\x{C120}\x{B3C4} seoul train map",
    "\x{5317}\x{4EAC}\x{70E4}\x{9E2D}\x{548C}\x{4E0A}\x{6D77}\x{5C0F}\x{7B3C}\x{5305} food",
    "\x{FF76}\x{FF80}\x{FF76}\x{FF85}\x{306E}\x{FF76}\x{FF9E}\x{FF72}\x{FF84}\x{FF9E}\x{FF8C}\x{FF9E}"
      . "\x{FF6F}\x{FF78} book",
    "\x{FF30}\x{FF4F}\x{FF53}\x{FF54}\x{FF47}\x{FF52}\x{FF45}\x{FF33}\x{FF31}\x{FF2C}\x{3067}\x{5168}"
      . "\x{6587}\x{691C}\x{7D22} index bm25",
    "\x{5168}\x{6587}\x{691C}\x{7D22}\x{30A8}\x{30F3}\x{30B8}\x{30F3}\x{306E}index\x{69CB}\x{9020} search",
    "\x{6771}\x{4EAC}\x{304B}\x{3089}\x{4EAC}\x{90FD}\x{307E}\x{3067}\x{65B0}\x{5E79}\x{7DDA}\x{3067}"
      . "\x{4E8C}\x{6642}\x{9593} train",
    "\x{732B}\x{3068}\x{72AC}\x{3068}\x{9CE5} cat dog",
    "hotel \x{4E88}\x{7D04} \x{6771}\x{4EAC} \x{5927}\x{962A} \x{4EAC}\x{90FD}",
    "\x{6771}\x{4EAC}\x{306F}\x{65E5}\x{672C}\x{306E}\x{9996}\x{90FD}\x{3067}\x{3059}\x{3002}\x{6771}"
      . "\x{4EAC}\x{306E}\x{4EBA}\x{53E3}\x{306F}\x{591A}\x{3044}\x{3002}tokyo tokyo",
);
my @queries_b = (
    "\x{6771}\x{4EAC}",
    "tokyo \x{6771}\x{4EAC}",
    "\x{4EAC}\x{90FD} kyoto",
    "\x{FF76}\x{FF9E}\x{FF72}\x{FF84}\x{FF9E}",
    "\x{5168}\x{6587}\x{691C}\x{7D22} index",
    "train map",
    "\x{98DF}\x{3079}",
    "food \x{5317}\x{4EAC}",
);

# Variation selectors (#375) from both ranges: inside a run, at its end, doubled, after CJK
# punctuation, around a halfwidth voiced mark, four in a row (the most that are dropped) and
# five, and the two places one is kept, after a word character and at the start of the text.
# Queries carry them too. The last two rows have Latin-1 punctuation, alone and with a
# selector after it.
my @corpus_c = (
    "\x{845B}\x{98FE}\x{533A}",
    "\x{845B}\x{E0100}\x{98FE}\x{533A}",
    "\x{6771}\x{4EAC}\x{306E}\x{845B}\x{98FE}\x{FE00}",
    "\x{845B} \x{3068} \x{98FE}",
    "\x{6771}\x{4EAC}\x{3001}\x{FE00}\x{4EAC}\x{90FD}\x{306E}\x{845B}\x{E0101}\x{E0102}\x{98FE}",
    "\x{FF76}\x{FE00}\x{FF9E}\x{E0100}\x{FF72}\x{FF84}\x{FF9E} book",
    "\x{30AC}\x{30A4}\x{30C9} travel map",
    "cat\x{FE0F} dog",
    "cat dog",
    "\x{FE0F}\x{6771}\x{4EAC}",
    "\x{845B}" . "\x{E0100}" x 4 . "\x{98FE}\x{533A}",
    "\x{845B}" . "\x{E0100}" x 5 . "\x{98FE}\x{533A}",
    "\x{AB}\x{6771}\x{4EAC}\x{BB}\x{A0}travel\x{B7}map",
    "cat\x{A9}\x{FE0F} \x{4EAC}\x{90FD}\x{AE}\x{FE0F}dog",
);
my @queries_c = (
    "\x{845B}\x{98FE}",
    "\x{845B}\x{E0100}\x{98FE}\x{533A}",
    "\x{30AC}\x{30A4}\x{30C9}",
    "\x{FF76}\x{FF9E}\x{FE00}\x{FF72}\x{FF84}\x{FF9E} book",
    "cat",
    "cat\x{FE0F} dog",
    "\x{6771}\x{4EAC}\x{E01EF}",
    "\x{98FE}\x{533A} \x{845B}",
    "map\x{B7}travel",
    "\x{AB}\x{4EAC}\x{90FD}\x{BB} dog",
);

# Precondition for the oracle's unstemmed WORD path.
foreach my $w (qw(postgresql ramen tokyo travel kyoto map osaka food seoul train
    book index bm25 search cat dog hotel))
{
    is(q8("SELECT bm25_debug_tokenize('$w')"), "{$w}",
        "english leaves '$w' intact, as the oracle assumes");
}

check_corpus('ca', \@corpus_a, \@queries_a);
check_corpus('cb', \@corpus_b, \@queries_b);
check_corpus('cc', \@corpus_c, \@queries_c);

$node->stop;
bm25_check_logs($node);
done_testing();

sub check_corpus
{
    my ($tbl, $docs, $queries) = @_;

    q8("CREATE TABLE $tbl (id int PRIMARY KEY, body text) WITH (autovacuum_enabled = off)");
    for my $i (0 .. $#$docs)
    {
        q8("INSERT INTO $tbl VALUES (" . ($i + 1) . ", " . sql_lit($docs->[$i]) . ")");
    }
    q8("CREATE INDEX ${tbl}_bm ON $tbl USING bm25_native (body) WITH (tokenizer = 'cjk')");

    my $payload = encode_json({ docs => $docs, queries => $queries, k1 => 1.2, b => 0.75,
            tokenizer => 'cjk' });
    my $out = '';
    run_log([ 'python3', "$FindBin::RealBin/../test/oracle/bm25_oracle.py" ],
        '<', \$payload, '>', \$out);
    my $oracle = decode_json($out)->{q};

    for my $qi (0 .. $#$queries)
    {
        my $q = sql_lit($queries->[$qi]);
        # ARRAY(subquery) keeps the subquery's ORDER BY, which is the ranking under test.
        # A window over the rows (row_number() OVER ()) is computed below that sort and
        # reads the rank only while the plan happens to be an ordered index scan.
        my $got = q8(qq{
            SELECT array_to_string(ARRAY(
                SELECT id FROM $tbl WHERE body \@\@\@ $q ORDER BY body &\@\@ $q), ',')});
        my $want = join(',', map { $_->[0] + 1 } @{ $oracle->[$qi] });
        ok($want ne '', "$tbl query $qi: the oracle finds something to rank");
        is($got, $want, "$tbl query $qi: index ranking equals the oracle's");
    }
}
