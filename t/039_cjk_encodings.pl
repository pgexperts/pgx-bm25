use strict;
use warnings;
use Encode qw(encode);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/lib";
use Bm25LogCheck;

# 039_cjk_encodings.pl -- tokenizer = 'cjk' is refused outside a UTF8 database, and the
# refusal creates and stores nothing (design spec 2026-12-17, R2 and section 4.5).
#
# The 'cjk' tokenizer classifies by Unicode code point and decodes UTF-8 to get one.
# Another encoding's bytes would decode to arbitrary code points, and converting them
# would go through pg_conversion, which CREATE DEFAULT CONVERSION can redirect (the
# objection ADR 0114 records to inputs the fingerprint cannot see). So the shared
# tokenizer validator refuses 'cjk' with 0A000 in LATIN1, EUC_JP and SQL_ASCII, at
# CREATE INDEX, at ALTER INDEX ... SET and on the four-argument debug probes, and the
# 'standard' tokenizer keeps working in every one of them.
#
# Why TAP: the regression suite runs in one database whose encoding is the cluster's,
# and this needs several encodings side by side. As in t/026, CREATE DATABASE ...
# LC_CTYPE 'C' TEMPLATE template0 is accepted for any encoding, so no OS locale is
# needed. All SQL is sent as UTF-8 and converted by the server; the file stays 7-bit
# with non-ASCII text written as \x{...} escapes.

my $node = PostgreSQL::Test::Cluster->new('cjkenc');
$node->init(extra => [ '--encoding=UTF8', '--locale=C' ]);
$node->start;

sub u8 { return encode('UTF-8', $_[0]); }

sub q8
{
    my ($db, $sql) = @_;
    return $node->safe_psql($db,
        "SET client_encoding = 'UTF8'; SET enable_seqscan = off; "
      . "SET enable_bitmapscan = off; " . u8($sql));
}

sub mkdb
{
    my ($db, $enc) = @_;
    $node->safe_psql('postgres',
        "CREATE DATABASE $db WITH ENCODING '$enc' LC_COLLATE 'C' LC_CTYPE 'C' "
      . "TEMPLATE template0");
    $node->safe_psql($db, 'CREATE EXTENSION bm25_native');
    # SQLSTATE, message and detail of a statement that should fail, on one line; or
    # 'ok' when it does not fail.
    $node->safe_psql($db, q{
        CREATE FUNCTION err_of(q text) RETURNS text LANGUAGE plpgsql AS $$
        DECLARE d text;
        BEGIN
            EXECUTE q;
            RETURN 'ok';
        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL;
            RETURN SQLSTATE || ' | ' || SQLERRM || ' | ' || d;
        END $$});
}

# A CJK document: "full-text search is convenient".
my $zenbun = "\x{5168}\x{6587}\x{691C}\x{7D22}\x{306F}\x{4FBF}\x{5229}\x{3067}\x{3059}";

foreach my $enc ('LATIN1', 'EUC_JP', 'SQL_ASCII')
{
    my $db = 'db_' . lc($enc);
    mkdb($db, $enc);
    my $refusal = qq{0A000 | bm25: tokenizer "cjk" requires a UTF8 database | }
      . qq{This database's encoding is $enc.};

    q8($db,
        "CREATE TABLE e (id int PRIMARY KEY, body text); "
      . "INSERT INTO e VALUES (1, 'quick brown fox'), (2, 'lazy dog'); "
      . "CREATE INDEX e_std ON e USING bm25_native (body)");

    is(q8($db, q{SELECT err_of($$CREATE INDEX e_cjk ON e USING bm25_native (body) }
          . q{WITH (tokenizer = 'cjk')$$)}),
        $refusal, "$enc: CREATE INDEX ... WITH (tokenizer = 'cjk') is refused");
    is(q8($db, q{SELECT err_of($$ALTER INDEX e_std SET (tokenizer = 'cjk')$$)}),
        $refusal, "$enc: ALTER INDEX ... SET (tokenizer = 'cjk') is refused");
    is(q8($db, q{SELECT err_of($$SELECT bm25_debug_tokenize('x', 'cjk', 'default', }
          . q{'english')$$)}),
        $refusal, "$enc: bm25_debug_tokenize(text, 'cjk', ...) is refused");
    is(q8($db, q{SELECT err_of($$SELECT bm25_debug_analyze_positions('x', 'cjk', }
          . q{'default', 'english')$$)}),
        $refusal, "$enc: bm25_debug_analyze_positions(text, 'cjk', ...) is refused");

    # Nothing was created or stored by the refused statements.
    is(q8($db, "SELECT count(*) FROM pg_class WHERE relname = 'e_cjk'"),
        '0', "$enc: no index was created");
    is(q8($db, "SELECT coalesce(array_to_string(reloptions, ','), '<none>') "
          . "FROM pg_class WHERE relname = 'e_std'"),
        '<none>', "$enc: no reloption was stored on the standard index");

    # The standard tokenizer is unaffected, explicitly named or by default.
    is(q8($db, "SELECT array_agg(id ORDER BY id) FROM e WHERE body @@@ 'fox'"),
        '{1}', "$enc: the standard index still answers a query");
    is(q8($db, q{SELECT err_of($$ALTER INDEX e_std SET (tokenizer = 'standard')$$)}),
        'ok', "$enc: tokenizer = 'standard' is still accepted");
    is(q8($db, "SELECT bm25_debug_tokenize('quick brown', 'standard', 'default', 'english')"),
        '{quick,brown}', "$enc: the standard debug probe still runs");
}

# EUC_JP keeps the standard tokenizer's behaviour for CJK text (N9): an unspaced clause
# is one whole-run term, findable by that run and not by a part of it.
q8('db_euc_jp',
    "CREATE TABLE j (id int PRIMARY KEY, body text); "
  . "INSERT INTO j VALUES (1, '$zenbun'); "
  . "CREATE INDEX j_bm ON j USING bm25_native (body)");
is(q8('db_euc_jp', "SELECT bm25_debug_tokenize('$zenbun', 'standard', 'default', 'english')"),
    u8("{$zenbun}"), 'EUC_JP: a CJK clause is one whole-run token under standard');
is(q8('db_euc_jp', "SELECT array_agg(id) FROM j WHERE body @@@ '$zenbun'"),
    '{1}', 'EUC_JP: the whole run is found');
is(q8('db_euc_jp', "SELECT count(*) FROM j WHERE body @@@ '\x{691C}\x{7D22}'"),
    '0', 'EUC_JP: a part of the run is not');
# Punctuation separates under 'standard' only where the server encoding is UTF8 (#375).
is(q8('db_euc_jp', "SELECT bm25_debug_tokenize('\x{201C}abc\x{201D}\x{3001}def', 'standard', 'default', 'english')"),
    u8("{\x{201C}abc\x{201D}\x{3001}def}"),
    'EUC_JP: non-ASCII punctuation stays inside the term under standard');

# ---------------------------------------------------------------- UTF8 control
# The same three statements succeed in a UTF8 database.
mkdb('db_utf8', 'UTF8');
q8('db_utf8',
    "CREATE TABLE e (id int PRIMARY KEY, body text); "
  . "INSERT INTO e VALUES (1, '$zenbun'), (2, 'lazy dog'); "
  . "CREATE INDEX e_std ON e USING bm25_native (body)");
is(q8('db_utf8', q{SELECT err_of($$CREATE INDEX e_cjk ON e USING bm25_native (body) }
      . q{WITH (tokenizer = 'cjk')$$)}),
    'ok', "UTF8: CREATE INDEX ... WITH (tokenizer = 'cjk') succeeds");
is(q8('db_utf8', q{SELECT err_of($$ALTER INDEX e_std SET (tokenizer = 'cjk')$$)}),
    'ok', "UTF8: ALTER INDEX ... SET (tokenizer = 'cjk') succeeds");
is(q8('db_utf8', "SELECT bm25_debug_tokenize('\x{5168}\x{6587}\x{691C}\x{7D22}', 'cjk', 'default', 'english')"),
    u8("{\x{5168}\x{6587},\x{6587}\x{691C},\x{691C}\x{7D22}}"),
    "UTF8: bm25_debug_tokenize(text, 'cjk', ...) returns bigrams");
# On its own table, so the planner has only the 'cjk' index to choose.
q8('db_utf8',
    "CREATE TABLE c (id int PRIMARY KEY, body text); "
  . "INSERT INTO c VALUES (1, '$zenbun'), (2, 'lazy dog'); "
  . "CREATE INDEX c_cjk ON c USING bm25_native (body) WITH (tokenizer = 'cjk')");
is(q8('db_utf8', "SELECT array_agg(id) FROM c WHERE body @@@ '\x{691C}\x{7D22}'"),
    '{1}', "UTF8: the 'cjk' index finds a bigram");

$node->stop;
bm25_check_logs($node);
done_testing();
