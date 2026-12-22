/* bm25_tokenize.c -- the tokenizers: split text into word runs and case-fold them.
 * bm25_tokenize is the minimal M0/M1 form (now debug-only); bm25_analyze is the M3
 * analyzer that adds the stopword + stemmer stage, and under tokenizer = 'cjk' cuts
 * CJK runs into overlapping bigrams (analyze_cjk; the character layer it walks is
 * bm25_cjk.c). Both of bm25_analyze's tokenizers send word runs through one shared
 * per-run pipeline, analyze_word_run. bm25_wildcard_fold_pattern gives a wildcard
 * pattern the same folds, so the expander and the snippet glob meet the terms these
 * functions wrote.
 *
 * Both are encoding-aware (ADR 0046): a word run is measured in CHARACTERS via
 * bm25_next_char, not bytes, so a multibyte character is never split down the
 * middle, and case folding happens on the bytes we EMIT rather than on a working
 * copy. Folding up front is what the byte-wise version did, and it could not work:
 * a fold is not byte-length preserving, and a byte-wise tolower() corrupts a
 * multibyte lead byte outright on any platform whose single-byte ctype table
 * covers 0x80-0xFF. */

#include "postgres.h"

#include "bm25.h"
#include "bm25_cjk.h"       /* the 'cjk' tokenizer's character layer */
#include "mb/pg_wchar.h"    /* PG_UTF8, report_invalid_encoding */
#include "miscadmin.h"      /* CHECK_FOR_INTERRUPTS */
#include "tsearch/ts_cache.h"
#include "tsearch/ts_public.h"
#include "utils/array.h"
#include "utils/builtins.h"

/* Ceiling on the UP-FRONT token-array guess, in entries.
 *
 * Both tokenizers used to allocate textlen/2+1 entries immediately. At
 * sizeof(BM25Token) == 24 that is TWELVE bytes of scratch per input byte, so an
 * ordinary large text column crossed MaxAllocSize (1 GB - 1) at about 89.5 MB of
 * input and died with "invalid memory allocation request size 1200000024" --
 * naming neither bm25 nor the document, and far below text's own ~1 GB limit
 * (#65.13). The array grows on demand anyway (a compound-splitting dictionary can
 * emit several tokens per run, so the run count was never a bound on the token
 * count), so the estimate only has to cover the common small document; anything
 * larger pays for the tokens it actually produces, not for its input size.
 * 1024 entries = 24 KB, enough that a typical document still never repallocs. */
#define BM25_TOKCAP_INITIAL_MAX 1024

/* Hard ceiling on the token array, in entries. repalloc refuses anything past
 * MaxAllocSize, and reaching that through the doubling below would resurface the
 * same anonymous allocator error this fix exists to remove. It also keeps the int
 * doubling from overflowing to a negative capacity. */
#define BM25_MAX_DOC_TOKENS ((int) (MaxAllocSize / sizeof(BM25Token)))

/*
 * tok_array_grow -- double the token array, or fail naming the document.
 *
 * Shared by every emit site in this file so the ceiling and its wording exist
 * once. Callers guarantee *tokcap >= 1, which is what makes the doubling advance.
 */
static void
tok_array_grow(BM25Token **toks, int *tokcap)
{
    int     newcap;

    if (*tokcap >= BM25_MAX_DOC_TOKENS)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("bm25: document produces more than %d index tokens",
                        BM25_MAX_DOC_TOKENS),
                 errdetail("The per-document token array cannot exceed %zu bytes.",
                           (Size) MaxAllocSize)));

    /* Saturate at the ceiling rather than overshooting it, so the last growth
     * step is still usable instead of erroring one allocation early. */
    newcap = (*tokcap > BM25_MAX_DOC_TOKENS / 2)
        ? BM25_MAX_DOC_TOKENS
        : *tokcap * 2;

    *toks   = (BM25Token *) repalloc(*toks, sizeof(BM25Token) * (Size) newcap);
    *tokcap = newcap;
}

/*
 * bm25_tokenize -- split text into tokens (no stopword/stemmer stage).
 *
 * Superseded by bm25_analyze for every indexing path; it survives only as the
 * token source for three debug SRFs (bm25_debug_pending_append in bm25_pending.c,
 * and the accumulator probes bm25_debug_accum / bm25_debug_accum_multi in
 * bm25_accum.c), which is why it needs no analyzer config. It shares the analyzer's
 * character rules so a debug probe cannot disagree with the real tokenizer about
 * where a word ends or how it folds.
 *
 * Each token owns its folded bytes: the fold can change length, so a token can no
 * longer be a (offset, length) view into one shared buffer. Returns the number of
 * tokens found (0 for empty or separator-only input).
 *
 * All allocations are in the current memory context; callers that need a shorter
 * lifetime should switch context before calling.
 */
int
bm25_tokenize(const char *text, int textlen, BM25Token **out)
{
    BM25Token  *toks;
    int         ntok = 0;
    int         tokcap;
    int         i;
    int         pos = 0;

    /* Alternating word/non-word gives at most textlen/2+1 runs and this tokenizer
     * emits exactly one token per run, so that IS a true bound -- but paying it up
     * front costs 12 bytes of scratch per input byte (#65.13). Clamp the guess and
     * grow on demand; the bound still holds, it is just no longer prepaid. */
    tokcap = Min(textlen / 2 + 1, BM25_TOKCAP_INITIAL_MAX);
    toks   = palloc(sizeof(BM25Token) * (Size) tokcap);

    i = 0;
    while (i < textlen)
    {
        int     start;
        int     rawlen;
        int     foldedlen;
        char   *folded;
        bool    is_word;

        /* Cancellable, like bm25_analyze's loop (TEXT-09). This walks caller-supplied
         * text a character at a time and folds each run, so a large input is a long
         * uninterruptible stretch of work reachable from SQL -- and the header above
         * claims this function "shares the analyzer's character rules so a debug probe
         * cannot disagree with the real tokenizer", which had quietly stopped being
         * true of everything except the character classification itself. */
        CHECK_FOR_INTERRUPTS();

        /* Skip leading separators. */
        while (i < textlen)
        {
            int clen = bm25_next_char(text + i, textlen - i, &is_word);

            if (is_word)
                break;
            i += clen;
        }
        start = i;

        /* Consume word characters. */
        while (i < textlen)
        {
            int clen = bm25_next_char(text + i, textlen - i, &is_word);

            if (!is_word)
                break;
            i += clen;
        }

        rawlen = i - start;
        if (rawlen == 0)
            continue;           /* ran off the end skipping separators */

        /* Same term-length cap as bm25_analyze, and for the same reason: a term longer
         * than BM25_MAX_TERM_BYTES cannot be stored, so emitting one here would let a
         * debug probe produce a token stream the real indexing path would have refused.
         * NOTICE-and-skip rather than ERROR, matching bm25_analyze's sites -- an
         * over-long word is dropped, not a failure of the whole call.
         *
         * The raw length is only the cheap pre-filter. The bound that matters is on the
         * STORED bytes, and a case fold can LENGTHEN a term (ICU maps a single dotted
         * capital I to two characters), which is exactly why bm25_analyze re-checks
         * after folding rather than before. Checking rawlen alone would leave a
         * lengthening fold able to emit a token the real path refuses -- the same drift
         * this fix exists to remove, one step further along. */
        if (rawlen > BM25_MAX_TERM_BYTES)
        {
            ereport(NOTICE,
                    (errmsg("bm25: word is too long to be indexed"),
                     errdetail("Words longer than %d bytes are ignored.",
                               BM25_MAX_TERM_BYTES)));
            continue;
        }

        if (ntok == tokcap)
            tok_array_grow(&toks, &tokcap);

        folded = bm25_fold_term(text + start, rawlen, &foldedlen);
        if (foldedlen > BM25_MAX_TERM_BYTES)
        {
            /* Freed through the char* bm25_fold_term returned, not through
             * toks[ntok].ptr, which is const char * -- the token never took
             * ownership because it is not being emitted. */
            pfree(folded);
            ereport(NOTICE,
                    (errmsg("bm25: word is too long to be indexed"),
                     errdetail("Words longer than %d bytes are ignored.",
                               BM25_MAX_TERM_BYTES)));
            continue;
        }
        toks[ntok].ptr = folded;
        toks[ntok].len = foldedlen;
        toks[ntok].pos = pos++;
        /* No snippet path consumes these, but leave them at the documented
         * "no source run" value rather than uninitialized. */
        toks[ntok].src_off = -1;
        toks[ntok].src_len = 0;
        ntok++;
    }

    *out = toks;
    return ntok;
}

/*
 * The token array bm25_analyze builds and the position counter both of its run kinds
 * advance. One struct so the 'standard' loop and the 'cjk' walker (analyze_cjk) share
 * analyze_word_run, which is the whole WORD-run pipeline, instead of two copies of it.
 */
typedef struct BM25TokSink
{
    BM25Token  *toks;
    int         ntok;
    int         tokcap;
    int         pos;            /* next position to assign */
    int         limit;          /* most tokens the caller accepts (bm25_analyze_limited) */
    bool        overflow;       /* a token past limit was refused; analysis must stop */
} BM25TokSink;

static void
tok_sink_init(BM25TokSink *s, int textlen, int limit)
{
    /* Initial guess, not a bound: alternating word/non-word gives at most
     * (textlen+1)/2 word RUNS, and textlen/2+1 covers that. It does NOT bound the
     * TOKEN count, because ts_lexize returns a lexeme ARRAY and analyze_word_run's emit loop
     * appends one token per lexeme -- a compound splitter or a thesaurus dictionary
     * turns one run into several. stem_dict_oid is a user-chosen dictionary (the
     * `language` reloption, resolved by name through search_path), so nothing
     * upstream constrains it to one lexeme per run and this array must grow. #148
     * HDL-07 gave that reloption a validator, and it does NOT change this: it checks
     * that "<language>_stem" RESOLVES, never what the dictionary DOES, so an ispell
     * compound splitter or a thesaurus passes it and still returns several lexemes
     * per run. See ADR 0023's addendum.
     *
     * Clamped, because the guess is not a bound in the other direction either: it
     * scaled with the INPUT (12 bytes of scratch per input byte) rather than with
     * the tokens produced, which put a hard ~89.5 MB ceiling on an indexable value
     * (#65.13). Small documents still fit the first allocation and never repalloc;
     * large ones now grow to what they actually need. */
    s->tokcap = Min(textlen / 2 + 1, BM25_TOKCAP_INITIAL_MAX);
    s->toks   = palloc(sizeof(BM25Token) * (Size) s->tokcap);  /* tokcap >= 1: growth advances */
    s->ntok   = 0;
    s->pos    = 0;
    s->limit  = limit;
    s->overflow = false;
}

/*
 * tok_sink_reserve -- make room for one more token, or refuse it at the caller's limit.
 *
 * cjk_emit calls this before it allocates the token's bytes; the word-run sites have
 * already built theirs, so a refused token costs at most one run's lexemes. The limit is
 * what makes a document certain to be rejected stop here, at the first token past it,
 * instead of being analyzed in full and refused afterwards (#374, closing #305's
 * TEXT-03(b) residual): under 'cjk' every character is a token, so full analysis of a
 * large unspaced value took 13 to 21 times its size (ADR 0129).
 * Only an EMITTED token counts -- a stoplist drop, an over-long run and a within-run
 * duplicate never reach here -- so the count matches what the caller would have seen.
 */
static bool
tok_sink_reserve(BM25TokSink *s)
{
    if (s->ntok >= s->limit)
    {
        s->overflow = true;
        return false;
    }
    if (s->ntok == s->tokcap)
        tok_array_grow(&s->toks, &s->tokcap);
    return true;
}

/*
 * analyze_word_run -- the dictionary pipeline for ONE word run: term cap, ts_lexize,
 * stoplist drop or stopwords=none surface fold, within-run dedup, and one position
 * for the run if it emitted anything. bm25_analyze's header describes the pipeline;
 * this is its per-run body, factored out so the 'cjk' tokenizer's WORD runs go through
 * the identical code rather than a restatement of it.
 *
 * run/rawlen are the bytes handed to the dictionary and must be followed by a NUL
 * (a user-chosen dictionary may scan for one; see the working-copy note in
 * bm25_analyze). For 'standard' they are the original bytes; for 'cjk' they are the
 * width-folded bytes, which is why the source span is passed separately: src_off/
 * src_len always describe the ORIGINAL text, which is what the snippet highlighter
 * marks. An over-long run returns before run is read, so a caller that stopped
 * collecting bytes at the cap may pass its true length here.
 */
static void
analyze_word_run(const BM25AnalyzerConfig *cfg, TSDictionaryCacheEntry *dict,
                 char *run, int rawlen, int src_off, int src_len, BM25TokSink *s)
{
    TSLexeme   *res;

    /* An alphanumeric run has no natural length limit (base64/hex blobs, DNA
     * strings, machine-generated identifiers), but a term must fit one segment
     * page inline in its dictionary record. Drop the run here rather than let it
     * reach the writer: skipping one unsearchable monster token keeps the rest of
     * the document indexable, and mirrors what core FTS does with the same limit.
     * Checked BEFORE ts_lexize so a 20 KB run costs no stemming work either. */
    if (rawlen > BM25_MAX_TERM_BYTES)
    {
        ereport(NOTICE,
                (errmsg("bm25: word is too long to be indexed"),
                 errdetail("Words longer than %d bytes are ignored.",
                           BM25_MAX_TERM_BYTES)));
        return;
    }

    res = (TSLexeme *) DatumGetPointer(
        FunctionCall4(&dict->lexize,
                      PointerGetDatum(dict->dictData),
                      PointerGetDatum(run),
                      Int32GetDatum(rawlen),
                      PointerGetDatum(NULL)));

    if (res == NULL || res[0].lexeme == NULL)
    {
        /* Stoplist word (or fully filtered). Drop it for the default stopword
         * policy; keep its lowercased surface form for stopwords=none so the
         * token stream still contains it. An empty result array is still an
         * allocation (dict_snowball returns a zeroed two-entry array), freed
         * here as ts_parse.c's parsetext frees every result it consumes. */
        if (res != NULL)
            pfree(res);
        if (cfg->stopwords == BM25_STOPWORDS_NONE)
        {
            int     keptlen;
            char   *kept;

            /* This is the ONE path that writes a dictionary key without going
             * through ts_lexize, so it must fold exactly the way the dictionary
             * folds its own input -- otherwise a stopwords=none index and a
             * wildcard query disagree about the same word's bytes. */
            kept = bm25_fold_term(run, rawlen, &keptlen);

            /* The rawlen cap above bounded the run, not the fold: a case fold can
             * LENGTHEN a term (ICU maps a single 'I-dot' to two characters), so the
             * bytes we are about to store need their own check, exactly as the
             * stemmed branch re-checks its lexemes. */
            if (keptlen > BM25_MAX_TERM_BYTES)
            {
                ereport(NOTICE,
                        (errmsg("bm25: word is too long to be indexed"),
                         errdetail("Words longer than %d bytes are ignored.",
                                   BM25_MAX_TERM_BYTES)));
                pfree(kept);
                return;
            }
            if (!tok_sink_reserve(s))
            {
                pfree(kept);
                return;
            }
            s->toks[s->ntok].ptr = kept;
            s->toks[s->ntok].len = keptlen;
            s->toks[s->ntok].pos = s->pos++;
            s->toks[s->ntok].src_off = src_off;     /* D10: original-text byte span of this run */
            s->toks[s->ntok].src_len = src_len;
            s->ntok++;
        }
    }
    else
    {
        /* One or more stemmed lexemes (compound splitters emit several;
         * Snowball stem emits one). Emit each, ALL AT THE RUN'S POSITION.
         *
         * ONE POSITION PER SOURCE RUN, matching core FTS (issue #184, ADR 0087,
         * analyzer revision 5). src/backend/tsearch/ts_parse.c bumps `prs->pos`
         * once per LexizeExec result set and then again only for a lexeme carrying
         * TSL_ADDPOS, so a compound split's lexemes SHARE the run's position. This
         * loop now does the same: `pos` is stamped, not incremented, inside the
         * per-lexeme body, and bumped once after the run.
         *
         * The TSL_ADDPOS half is deliberately NOT reproduced, and today it cannot
         * be reached: the only core dictionaries that set that flag are multi-word
         * substituters, and the lexize call below passes a NULL DictSubState, which
         * makes a thesaurus fail loud ("forbidden call of thesaurus or nested
         * call") rather than emit anything. So co-positioning every lexeme of a run
         * is exact parity for every dictionary that can actually be configured
         * here. If lookahead-capable dictionaries are ever supported, this loop
         * must give an ADDPOS lexeme its own position or parity breaks silently.
         *
         * WHY THIS COULD NOT BE DONE ON ITS OWN -- the history is load-bearing,
         * because the obvious one-line version of this change was written once,
         * passed all 105 suites of the day, and silently broke phrase search into
         * zero-row results (ADR 0077). The document side is only half the pipeline.
         * The query side used to expand a phrase into one matcher term per query
         * LEXEME, and bm25_phrase.c's ordered_match requires STRICTLY INCREASING
         * document positions -- N co-positioned document lexemes can never fill N
         * strictly increasing slots. Core survives the identical document layout
         * only because phraseto_tsquery compensates on the QUERY side, emitting
         * alternatives ('footballklubber' | 'foot' & 'ball' & 'klubber' | ...).
         *
         * That counterpart now exists and shipped first, deliberately inert: #193
         * gave the matcher a SLOT model (bm25_phrase_slot_map plus the recheck's
         * per-slot list merge, and an exact bipartite path in unordered_match for
         * the overlapping slot sets co-positioning makes reachable), and #194 made
         * doclen the run count on both ingest paths (format v8). Both derive their
         * behaviour from the very positions this loop emits, so while position
         * advanced per lexeme every slot was one token and doclen equalled ntok.
         * This loop is what activates them; neither needed a further change.
         *
         * WITHIN-RUN DEDUP BY EXACT TERM BYTES, and it belongs in this same change
         * rather than after it. A compound repeats lexemes -- ispell_sample turns
         * 'footballklubber' into {footballklubber, foot, ball, klubber, football,
         * klubber}, with 'klubber' twice. Once those share a position, keeping both
         * would give a term the text contains ONCE a tf of 2, and store that term
         * twice at the same position. That is the tf third of "one source word
         * counted N times", and it is also what core's to_tsvector does not do
         * (five distinct lexemes, each at :1).
         *
         * NOTHING DOWNSTREAM WOULD HAVE CAUGHT IT, which is the actual argument for
         * doing it here. It is tempting to believe bm25_seg_build.c's
         * Assert(npos == tfs[j]) is a tripwire for the un-deduped case; it is not.
         * bm25_accum_add_field_tokens increments tf and appends a position in the
         * SAME iteration, so npos == tf holds by construction whatever the values,
         * and both position codecs use unbiased deltas, so the resulting zero delta
         * encodes and decodes silently. An un-deduped build would therefore be
         * quietly wrong in tf and in core parity with every assertion green -- the
         * same shape of failure as ADR 0077's.
         *
         * It also cannot land separately AFTERWARDS without spending a second
         * BM25_ANALYZER_REVISION, i.e. a second REINDEX for every user.
         *
         * Scope is the RUN, not the document: the same term in two different source
         * words is two occurrences and must stay two postings. Comparison is over
         * [run_first, ntok), the tokens this run has emitted so far -- O(k^2) in one
         * run's lexeme count, which a dictionary bounds, against an O(1) allocation.
         *
         * WHAT DID NOT CHANGE. The stopwords=none surface branch above already
         * emitted at most one token per run, so its `pos++` was per-run already.
         * bm25_tokenize (the raw, dictionary-free tokenizer at the top of this file)
         * likewise emits one token per run and is deliberately untouched. */
        int     j;
        /* First token ordinal this run emits; the dedup window's lower bound, and
         * the test for "did this run emit anything" once the loop is done. Both
         * uses need it to be read AFTER the over-long-lexeme `continue` below has
         * had its chance to skip every lexeme the run produced. */
        int     run_first = s->ntok;

        /* MEMORY (TEXT-03(a), issue #305). Each lexeme is its own palloc chunk
         * in the caller's context -- the dictionary API's contract, which
         * ts_parse.c's parsetext relies on when it keeps every lexeme as its word
         * and pfrees only the result array. This loop does the same: a kept
         * lexeme becomes the token's bytes with no second copy, a skipped one
         * (over-long or a within-run duplicate) is freed, and the array goes once
         * the run is done. Per analyzed word that drops two dead allocations, the
         * result array and the copy, which were about half of what a long
         * document's analysis held live until its caller's context was reset.
         *
         * The TEXT-03(b) residual (decision D21), analysis of a whole field before
         * the caller could learn it was over the token ceiling, is closed by the
         * sink's limit (tok_sink_reserve, #374). */
        for (j = 0; res[j].lexeme != NULL; j++)
        {
            int     llen = (int) strlen(res[j].lexeme);
            int     d;
            bool    dup = false;

            /* stem_dict_oid is a user-chosen TS dictionary, and not every
             * dictionary shortens: a thesaurus/synonym dictionary can emit a
             * lexeme LONGER than the run it replaced, so the rawlen check above
             * does not bound this. Re-check what we are about to store. */
            if (llen > BM25_MAX_TERM_BYTES)
            {
                ereport(NOTICE,
                        (errmsg("bm25: word is too long to be indexed"),
                         errdetail("Words longer than %d bytes are ignored.",
                                   BM25_MAX_TERM_BYTES)));
                pfree(res[j].lexeme);
                continue;
            }
            /* Within-run dedup (see the block comment above). Scans only this
             * run's own emissions, so a repeat of the SAME word later in the
             * document is untouched and still counts toward tf. */
            for (d = run_first; d < s->ntok; d++)
            {
                if (s->toks[d].len == llen &&
                    memcmp(s->toks[d].ptr, res[j].lexeme, (Size) llen) == 0)
                {
                    dup = true;
                    break;
                }
            }
            if (dup)
            {
                pfree(res[j].lexeme);
                continue;
            }

            /* One token per LEXEME, so this is the site that can outrun the
             * run-count estimate. Grow before the write, never after. At the
             * caller's limit the run's remaining lexemes are abandoned to the
             * caller's context: at most one run's, since analysis stops here. */
            if (!tok_sink_reserve(s))
                break;

            /* Adopted, not copied (see MEMORY above). The token is (ptr, len), so
             * the lexeme's trailing NUL is simply not part of it. */
            s->toks[s->ntok].ptr = res[j].lexeme;
            s->toks[s->ntok].len = llen;
            /* Stamped, not incremented: every lexeme of this run shares it. */
            s->toks[s->ntok].pos = s->pos;
            /* D10: all lexemes of a compound-split run share the run's source span
             * (src_off .. src_off+src_len). The snippet highlighter marks the whole run. */
            s->toks[s->ntok].src_off = src_off;
            s->toks[s->ntok].src_len = src_len;
            s->ntok++;
        }

        /* Consume the position only if the run actually emitted. A run whose every
         * lexeme was over-long (or deduped to nothing) contributes no token, and
         * must not leave a GAP in the position sequence: doclen is max(pos)+1
         * (bm25_accum_add_field_tokens), so a gap would inflate the BM25 length
         * denominator for a document whose text is unchanged, and bm25_phrase's
         * slop arithmetic counts position distance. This is why the run's emission
         * is detected by comparing ntok rather than by inspecting res[]. */
        if (s->ntok > run_first)
            s->pos++;
        pfree(res);
    }
}

/*
 * bm25_cjk_require_utf8 -- the 'cjk' tokenizer's encoding precondition (declared in
 * bm25.h). Its decoder reads UTF-8 code points and nothing else: another encoding's
 * bytes would decode to arbitrary code points and classify as noise. The tokenizer is
 * refused rather than converted because the server's conversion routines resolve
 * through pg_conversion, which CREATE DEFAULT CONVERSION can redirect (ADR 0114's
 * objection to unrecorded inputs), and SQL_ASCII bytes were never validated at all.
 */
void
bm25_cjk_require_utf8(void)
{
    if (GetDatabaseEncoding() != PG_UTF8)
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("bm25: tokenizer \"cjk\" requires a UTF8 database"),
                 errdetail("This database's encoding is %s.", GetDatabaseEncodingName())));
}

/*
 * cjk_emit -- append one CJK term: the bigram a+b, or the unigram a when b is NULL.
 *
 * The term is the folded characters' UTF-8 bytes (3 to 8), NUL-terminated like every
 * other token, and deliberately not passed to the dictionary, the stoplist or
 * bm25_fold_term: CJK scripts are caseless, Snowball has nothing to say about them,
 * and skipping the collation-driven fold keeps CJK terms identical in every database
 * whatever its collation. Each term takes the next position, so a run of n >= 2
 * characters contributes n - 1 to doclen and a CJK phrase is a sequence of
 * consecutive single-token slots, which the phrase matcher already handles (ADR 0085).
 * The span is the ORIGINAL bytes of the one or two units, so a composed halfwidth
 * letter's span covers its mark too.
 */
static void
cjk_emit(BM25TokSink *s, const BM25CjkUnit *a, const BM25CjkUnit *b)
{
    const BM25CjkUnit *last = (b != NULL) ? b : a;
    int         len = a->folded_len + (b != NULL ? b->folded_len : 0);
    char       *term;

    if (!tok_sink_reserve(s))
        return;
    term = palloc(len + 1);
    memcpy(term, a->folded, a->folded_len);
    if (b != NULL)
        memcpy(term + a->folded_len, b->folded, b->folded_len);
    term[len] = '\0';

    s->toks[s->ntok].ptr = term;
    s->toks[s->ntok].len = len;
    s->toks[s->ntok].pos = s->pos++;
    s->toks[s->ntok].src_off = a->src_off;
    s->toks[s->ntok].src_len = last->src_off + last->src_len - a->src_off;
    s->ntok++;
}

/* Source bytes between interrupt checks in analyze_cjk. A unit is at least one byte,
 * so this is also at most this many characters, the bound R17 of the design states. */
#define BM25_CJK_CFI_BYTES 1024

/*
 * analyze_cjk -- bm25_analyze under tokenizer = 'cjk'.
 *
 * bm25_cjk.c decodes, width-folds and classifies each character and says where a run
 * begins; this turns runs into tokens. Separators are dropped. A WORD run's FOLDED
 * bytes are collected and given to analyze_word_run, the same code the 'standard' loop
 * runs, which is what makes the two tokenizers agree exactly on text that contains no
 * character the fold or the CJK ranges name and no variation selector after a separator,
 * which only 'cjk' drops (#375): same run edges, same bytes to the dictionary, same
 * positions, same spans. A CJK run of n characters
 * emits its n - 1 overlapping bigrams, or the one character when n = 1 (cjk_emit).
 * Positions are assigned in source order across both kinds of run with no gaps, so
 * doclen is still max(position) + 1 and the accumulator needs no change.
 *
 * STREAMING, NOT RUN-AT-A-TIME. A CJK run has no length limit -- a megabyte of
 * unspaced text is one run -- so units are consumed one at a time: a bigram needs only
 * the previous unit, and a WORD run's bytes are copied only up to the term cap (one
 * character past it is enough to know the run is too long). Memory is therefore the
 * tokens themselves, in the caller's context, which every caller resets per row
 * (ADR 0033); the array grows by the shared doubling rule (ADR 0023).
 *
 * CANCELLATION. The 'standard' loop checks once per run, which is enough when a run
 * is bounded by the term cap; here it is not, so the check is by source distance:
 * once per BM25_CJK_CFI_BYTES of input reached. A stretch of separators is skipped
 * inside bm25_cjk_seg_next without a check, as the 'standard' loop skips them; that
 * loop does no allocation and no per-character work beyond the classification.
 *
 * TERM CAP. A CJK term is at most two characters (8 bytes) and is never dropped. A
 * WORD run is capped on its folded bytes with the existing NOTICE, raised by
 * analyze_word_run's own check.
 *
 * A trailing character that textlen cuts short raises core's "invalid byte sequence"
 * report, as bm25_mblen_bounded does on the 'standard' path; the segmenter never reads
 * past textlen to find it.
 */
static int
analyze_cjk(const BM25AnalyzerConfig *cfg, TSDictionaryCacheEntry *dict,
            const char *text, int textlen, int limit, BM25Token **out)
{
    BM25TokSink     sink;
    BM25CjkSeg      seg;
    BM25CjkUnit     u;
    BM25CjkUnit     prev;
    BM25CjkClass    run_cls = BM25_CJK_CLASS_SEP;
    int             run_units = 0;
    char           *word;
    int             wordlen = 0;
    int             word_off = 0;
    int             word_end = 0;
    int             next_check = 0;
    bool            run_start = false;

    /* Repeated from the DDL-time validator: a config that reached this point any other
     * way must not run the UTF-8 decoder over another encoding's bytes.
     *
     * unreachable: through SQL. Every route to a cjk config (the tokenizer reloption and
     * the four-argument debug overloads) goes through bm25_validate_tokenizer, which
     * refuses a non-UTF8 database first, and a database's encoding is fixed. Kept because
     * the decoder's safety should not depend on every future caller having validated. */
    bm25_cjk_require_utf8();

    tok_sink_init(&sink, textlen, limit);
    /* One buffer for every WORD run: the cap, one more folded character so an
     * over-long run is known to be one, and the NUL a dictionary may scan for. */
    word = palloc(BM25_MAX_TERM_BYTES + BM25_CJK_MAX_FOLDED + 1);
    memset(&prev, 0, sizeof(prev));
    bm25_cjk_seg_init(&seg, text, textlen);

    for (;;)
    {
        bool    more;

        /* Every emit goes through tok_sink_reserve, so whatever this unit tried
         * after the overflow was refused too; this only stops the walk. */
        if (sink.overflow)
            break;
        more = bm25_cjk_seg_next(&seg, &u, &run_start);

        if (seg.truncated)
            report_invalid_encoding(PG_UTF8, text + seg.off, textlen - seg.off);

        /* Close the run in progress when a new one begins or the text ends. A WORD
         * run's tokens are emitted here, before anything of the next run, which keeps
         * positions in source order. A CJK run has already emitted its bigrams; one of
         * a single character emits its unigram now. */
        if (!more || run_start)
        {
            if (run_cls == BM25_CJK_CLASS_WORD)
            {
                word[Min(wordlen, BM25_MAX_TERM_BYTES + BM25_CJK_MAX_FOLDED)] = '\0';
                analyze_word_run(cfg, dict, word, wordlen, word_off, word_end - word_off,
                                 &sink);
            }
            else if (run_cls == BM25_CJK_CLASS_CJK && run_units == 1)
                cjk_emit(&sink, &prev, NULL);
            if (!more)
                break;
            run_cls = u.cls;
            run_units = 0;
            wordlen = 0;
            word_off = u.src_off;
        }

        if (u.src_off >= next_check)
        {
            CHECK_FOR_INTERRUPTS();
            next_check = u.src_off + BM25_CJK_CFI_BYTES;
        }

        if (u.cls == BM25_CJK_CLASS_CJK)
        {
            if (run_units > 0)
                cjk_emit(&sink, &prev, &u);
            prev = u;
        }
        else
        {
            /* WORD. Stop copying once past the cap but keep counting, so the length
             * analyze_word_run checks is the run's true folded length. */
            if (wordlen <= BM25_MAX_TERM_BYTES)
                memcpy(word + wordlen, u.folded, u.folded_len);
            wordlen += u.folded_len;
            word_end = u.src_off + u.src_len;
        }
        run_units++;
    }

    pfree(word);
    *out = sink.toks;
    return sink.overflow ? -1 : sink.ntok;
}

/*
 * bm25_analyze -- M3 analyzer token production.
 *
 * Filter order is fixed: split -> stopword -> stemmer -> fold. The stopword +
 * stemmer steps are a SINGLE ts_lexize() call over the Snowball "<language>_stem"
 * dictionary (which carries the language stoplist), which is what makes
 * tokenization a deterministic pure function of (dict OID, token) -- the property
 * WAL replay and physical replicas rely on. The config (dict OID, stopword policy)
 * comes from bm25_analyzer.c.
 *
 * The fold sits LAST, not first, and only on the stopwords=none path: the stemmed path
 * is folded by ts_lexize, and folding beforehand would be both redundant and
 * destructive (see the working-copy comment below). "The dictionary folds its own
 * input" holds for every core template that can plausibly sit behind a `<language>_stem`
 * name -- snowball, simple, ispell, thesaurus -- but `stem_dict_oid` is resolved by NAME
 * and a `synonym` dictionary declared CaseSensitive=true does not fold. Such a
 * dictionary now receives raw-cased text where it used to receive byte-lowercased text,
 * and its caller gets whatever it returns; nothing downstream is corrupted, but
 * cross-case matching through it is the configuration's own responsibility.
 *
 * One consequence worth naming: the fold's
 * mapping comes from the database default collation, so "deterministic" here means
 * deterministic for a given database -- the same guarantee ts_lexize itself carries,
 * since dict_snowball folds through the same locale machinery. It is NOT a promise
 * that two servers with different collation providers agree, which is why a
 * collation-library upgrade is a REINDEX event for this index type exactly as it is
 * for a collated btree (ADR 0046).
 *
 * We call the cached dictionary's lexize FmgrInfo directly: preload-free, and
 * replica-identical because a PHYSICAL replica has byte-identical catalogs, so the
 * same OID is the same dictionary there. That is the ONLY sense in which a dict OID
 * is stable -- pg_upgrade renumbers it, which is why the fingerprint records a
 * name-derived identity rather than this OID (ADR 0080).
 *
 * The token is a (char*, len)
 * pair, NOT NUL-terminated -- the lexize function reads the len arg. A stoplist
 * word yields res == NULL or res[0].lexeme == NULL; a stemmed word yields one
 * (or, for compound splitters, several) lexemes.
 *
 * POSITION ADVANCES ONCE PER SOURCE RUN, not once per emitted lexeme (issue #184,
 * ADR 0087, analyzer revision 5): all the lexemes of one word share that word's
 * position, matching core FTS's ts_parse.c, and a run's repeated lexemes are
 * deduplicated. Positions advance only for runs that KEPT at least one token, so
 * they are post-stopword (matching index time) unless stopwords=none -- a dropped
 * stopword leaves no gap, which still differs from core and is out of scope here
 * (ADR 0087 names it).
 *
 * LIMIT (#374). bm25_analyze_limited stops at the first token past `limit` and returns
 * -1; *out then holds exactly `limit` complete tokens, the text's first, because a token
 * is refused only when the array already holds that many. (The last run may have had more
 * lexemes.) What -1 means is the caller's choice. Ingest passes what remains of the
 * BM25_DOC_TOKEN_LIMIT document ceiling and raises its own existing error, so a document
 * certain to be rejected never holds more than that many tokens in memory. bm25_snippet
 * highlights an over-limit field from the tokens it got (#382). The limit is
 * on tokens, not bytes: text that emits none (stopwords, over-long runs) is still walked
 * to its end. Query text and the analyzer probes go through bm25_analyze_query, the
 * leaves of a query tree through bm25_analyze_query_budget.
 * bm25_analyze is the unlimited form, bounded only by tok_array_grow's allocator ceiling.
 */
int
bm25_analyze(const BM25AnalyzerConfig *cfg, const char *text, int textlen,
             BM25Token **out)
{
    return bm25_analyze_limited(cfg, text, textlen, PG_INT32_MAX, out);
}

int
bm25_analyze_limited(const BM25AnalyzerConfig *cfg, const char *text, int textlen,
                     int limit, BM25Token **out)
{
    char       *buf;
    BM25TokSink sink;
    int         i;
    TSDictionaryCacheEntry *dict = lookup_ts_dictionary_cache(cfg->stem_dict_oid);

    /* The dictionary is resolved first because the 'cjk' path needs it too: its WORD
     * runs take exactly the pipeline below. */
    if (cfg->tokenizer_type == BM25_TOKENIZER_CJK)
        return analyze_cjk(cfg, dict, text, textlen, limit, out);

    /* VERBATIM NUL-terminated working copy -- deliberately NOT folded. The fold used
     * to happen here, which is what broke multibyte text: a byte-wise fold rewrites a
     * multibyte lead byte (0xC3 -> 0xE3 under a UTF-8 LC_CTYPE on BSD/macOS), and no
     * fold is byte-length preserving, so folding before the split destroys both the
     * characters and the src_off/src_len spans measured against them. Runs are now
     * split on these original bytes and folded at emit (ADR 0046).
     *
     * The copy itself stays, for the NUL: stem_dict_oid is a user-chosen dictionary,
     * and while the core dictionaries honour the length argument, handing one a
     * pointer into a bare varlena payload would leave a NUL-scanning dictionary
     * reading off the end of the datum.
     *
     * The textlen guard is required, not defensive. Callers may legitimately pass
     * (NULL, 0) -- a query-tree leaf carrying no text reaches this through
     * bm25_scan_rank.c's per-leaf analyze -- and the byte loop this replaced tolerated that
     * implicitly by never executing. memcpy does not: C requires both pointers to be
     * valid even when n is 0, glibc annotates it __nonnull, and UBSan's
     * nonnull-attribute check duly halted the backend on it. macOS's memcpy carries no
     * such annotation, so the local UBSan build cannot see this one -- it took the
     * hardening gate. */
    buf = palloc(textlen + 1);
    if (textlen > 0)
        memcpy(buf, text, textlen);
    buf[textlen] = '\0';

    tok_sink_init(&sink, textlen, limit);

    i = 0;
    while (i < textlen && !sink.overflow)
    {
        int         start;
        int         rawlen;
        bool        is_word;

        /* Per word run, so every caller is cancellable in proportion to its input. The
         * scan paths gained their checks in ADR 0024 but this loop had none, which left
         * the tokenizer itself an uninterruptible stretch on a large value -- reachable
         * from ordinary SQL through the @@@ standalone evaluator, whose operands are
         * unbounded user text (H15), as well as from build and insert. */
        CHECK_FOR_INTERRUPTS();

        /* Character-wise, not byte-wise: bm25_next_char always returns >= 1 and never
         * more than the bytes remaining, so each loop advances and neither can stop on
         * a continuation byte. That is what keeps a run's edges on character
         * boundaries, which is in turn what lets src_off/src_len be exact. */
        while (i < textlen)
        {
            int clen = bm25_next_char(buf + i, textlen - i, &is_word);

            if (is_word)
                break;
            i += clen;
        }
        start = i;
        while (i < textlen)
        {
            int clen = bm25_next_char(buf + i, textlen - i, &is_word);

            if (!is_word)
                break;
            i += clen;
        }
        rawlen = i - start;
        if (rawlen == 0)
            continue;           /* ran off the end skipping separators */

        analyze_word_run(cfg, dict, buf + start, rawlen, start, rawlen, &sink);
    }

    *out = sink.toks;
    return sink.overflow ? -1 : sink.ntok;
}

/*
 * bm25_analyze_query -- bm25_analyze for text that is not a document being ingested:
 * the right-hand side of @@@ / &@@ (every scan, rank, snippet and filter-path site) and
 * the input of the debug functions that run the analyzer.
 *
 * Capped at BM25_MAX_QUERY_TOKENS (65,535, #374) so query text has an analysis bound as
 * ingest does; there is deliberately no GUC for it. It was the document ceiling until ADR
 * 0133 raised that and kept this: a query of 65,535 tokens is far past any real search,
 * and without the cap one statement could drive the tokenizer to 13 to 21 times a CJK
 * string's size.
 *
 * The cap is on the QUERY, so a caller that analyzes one in pieces, the leaves of a jsonb
 * tree, uses bm25_analyze_query_budget instead: a cap per leaf would let a tree hold
 * BM25_QUERY_MAX_LEAVES times as much (#382).
 */
int
bm25_analyze_query(const BM25AnalyzerConfig *cfg, const char *text, int textlen,
                   BM25Token **out)
{
    int     budget = BM25_MAX_QUERY_TOKENS;

    return bm25_analyze_query_budget(cfg, text, textlen, &budget, out);
}

/*
 * bm25_analyze_query_budget -- one piece of a query, charged to *budget, the tokens the
 * whole query has left. The caller starts it at BM25_MAX_QUERY_TOKENS for each analysis of
 * the query, not once per scan, or rescans would add up. A piece that emits nothing is
 * accepted even at 0.
 */
int
bm25_analyze_query_budget(const BM25AnalyzerConfig *cfg, const char *text, int textlen,
                          int *budget, BM25Token **out)
{
    int     n = bm25_analyze_limited(cfg, text, textlen, *budget, out);

    if (n < 0)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("bm25: query text produces more than %d tokens",
                        BM25_MAX_QUERY_TOKENS),
                 errdetail("Query text (for a query tree, that of all its leaves together), "
                           "and the input of the debug functions that run the analyzer, have "
                           "this limit of their own, lower than a document's %d.",
                           BM25_DOC_TOKEN_LIMIT),
                 errhint("Shorten the query.")));
    *budget -= n;
    return n;
}

/*
 * bm25_wildcard_fold_pattern -- fold a wildcard pattern the way the index folded the
 * terms it will be globbed against (declared in bm25.h).
 *
 * Under 'standard' this is bm25_fold_term and nothing else, so a standard index's
 * expansion is unchanged byte for byte. Under 'cjk' the pattern is width-folded first
 * (R4-R5 of the CJK design, through the same bm25_cjk_next_unit the analyzer walks,
 * composition included) and then given to bm25_fold_term, the analyzer's own order:
 * width first, then case. For most text either order gives the same bytes (a
 * fullwidth capital lowercases to a fullwidth small letter, which then width-folds to
 * ASCII), but a locale fold of a fullwidth letter need not agree with the fold of its
 * ASCII twin, so the pattern takes the analyzer's steps in the analyzer's order and
 * agreement holds by construction. bm25_fold_term leaves CJK characters alone (they
 * are caseless), which is why one fold over the whole pattern serves both kinds of
 * term.
 *
 * A fullwidth asterisk folds to '*' and so becomes a wildcard. That is the fold doing
 * what it does everywhere else; it is why the parser (validate_wildcard_pattern) and the
 * expander (bm25_dict_expand_wildcard) count stars on the folded pattern.
 *
 * reject_impossible is the expander's D11 check, passed false by the parser, which checks
 * only the pattern's shape, and by the snippet glob, which runs only after the scan's
 * expansion has already accepted the pattern. A 'cjk'
 * index holds CJK text only as one- and two-character terms, and each term is all CJK
 * or all WORD, so a pattern whose literal characters include more than two CJK
 * characters, or a CJK and a WORD character together, can match nothing. That is an
 * ERROR rather than an empty expansion because zero rows would read as "no such
 * documents" when it means "this query cannot be asked this way". Stars are not
 * literals and separators are not counted: a separator in a pattern also matches
 * nothing, but the design names only the two shapes above, and the standard
 * tokenizer has never rejected an unmatchable pattern either.
 *
 * Returns a NUL-terminated palloc'd pattern; its length goes to *foldedlen, which the
 * caller must use, since neither fold preserves byte length. The pattern itself is
 * echoed in errors as given.
 */
char *
bm25_wildcard_fold_pattern(const BM25AnalyzerConfig *cfg, const char *pattern, int patlen,
                           bool reject_impossible, int *foldedlen)
{
    char       *width;
    char       *result;
    int         widthlen = 0;
    int         off = 0;
    int         ncjk = 0;
    int         nword = 0;

    if (cfg->tokenizer_type != BM25_TOKENIZER_CJK)
        return bm25_fold_term(pattern, patlen, foldedlen);

    /* Same precondition the analyzer enforces before decoding: these bytes are UTF-8
     * only in a UTF8 database. */
    bm25_cjk_require_utf8();

    /* A unit consumes at least one source byte and yields at most BM25_CJK_MAX_FOLDED,
     * so this bound needs no reasoning about which forms the fold shortens. The
     * pattern is already capped by bm25_native.wildcard_max_pattern_length, which parse
     * enforces before it calls this, so the loop needs no interrupt check of its own. */
    width = palloc((Size) patlen * BM25_CJK_MAX_FOLDED + 1);
    while (off < patlen)
    {
        BM25CjkUnit u;
        int         consumed = bm25_cjk_next_unit(pattern, patlen, off, &u);

        if (consumed < 0)
            report_invalid_encoding(PG_UTF8, pattern + off, patlen - off);
        memcpy(width + widthlen, u.folded, u.folded_len);
        widthlen += u.folded_len;
        off += consumed;

        if (u.cp == '*')
            continue;
        if (u.cls == BM25_CJK_CLASS_CJK)
            ncjk++;
        else if (u.cls == BM25_CJK_CLASS_WORD)
            nword++;
    }

    if (reject_impossible && (ncjk > 2 || (ncjk > 0 && nword > 0)))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("bm25: wildcard pattern \"%.*s\" cannot match under tokenizer \"cjk\"",
                        patlen, pattern),
                 errdetail("CJK text is indexed as one- and two-character terms."),
                 errhint("Use a phrase query for a longer CJK string.")));

    result = bm25_fold_term(width, widthlen, foldedlen);
    pfree(width);
    return result;
}

/*
 * bm25_tokenize_to_array -- shared helper: run bm25_analyze with cfg and return
 * the resulting token strings as a palloc'd text[].  Called by both debug
 * overloads so the array-building logic lives in one place.
 */
static ArrayType *
bm25_tokenize_to_array(const BM25AnalyzerConfig *cfg, text *in)
{
    BM25Token  *toks;
    int         n,
                i;
    Datum      *elems;

    n = bm25_analyze_query(cfg, VARDATA_ANY(in), VARSIZE_ANY_EXHDR(in), &toks);
    elems = palloc(sizeof(Datum) * n);
    for (i = 0; i < n; i++)
        elems[i] = PointerGetDatum(
            cstring_to_text_with_len(toks[i].ptr, toks[i].len));
    return construct_array_builtin(elems, n, TEXTOID);
}

/*
 * bm25_debug_tokenize(text) -- index-default english/default/standard analyzer.
 *
 * Builds the documented default config (language="english",
 * stopwords=BM25_STOPWORDS_DEFAULT, tokenizer=STANDARD), derives the dict OID
 * via bm25_analyzer_default_config, then calls bm25_analyze.  Replaces the old
 * ASCII-only bm25_tokenize wrapper that predated the M3 analyzer.  STABLE
 * because it performs a catalog lookup to resolve the Snowball dict OID.
 */
PG_FUNCTION_INFO_V1(bm25_debug_tokenize);
Datum
bm25_debug_tokenize(PG_FUNCTION_ARGS)
{
    text               *in = PG_GETARG_TEXT_PP(0);
    BM25AnalyzerConfig  cfg;

    memset(&cfg, 0, sizeof(cfg));
    strlcpy(cfg.language, "english", BM25_STEMMER_NAME_LEN);
    cfg.stopwords      = BM25_STOPWORDS_DEFAULT;
    cfg.tokenizer_type = BM25_TOKENIZER_STANDARD;
    bm25_analyzer_default_config(&cfg);   /* fills stem_dict_oid, stemmer_id, stopword_set_hash */

    PG_RETURN_ARRAYTYPE_P(bm25_tokenize_to_array(&cfg, in));
}

/*
 * debug_cfg_from_args -- the analyzer config the two explicit-config debug probes
 * (bm25_debug_tokenize_cfg and bm25_debug_analyze_positions) build from their
 * (tokenizer, stopwords, language) arguments. One helper since issue #313 TEXT-10:
 * the block was duplicated verbatim in both.
 *
 * The language length check is bm25_validate_language's, with its message. Without
 * it the strlcpy into the BM25_STEMMER_NAME_LEN buffer TRUNCATED an over-long name
 * silently, and the truncated name went to the dictionary lookup -- which errors in
 * practice, but resolves to the wrong dictionary if one shares the first 31 bytes.
 * The full bm25_validate_language is not called: the lookup itself stays
 * bm25_analyzer_default_config's, as before.
 */
static void
debug_cfg_from_args(BM25AnalyzerConfig *cfg, const char *tokenizer,
                    const char *stopwords, const char *language)
{
    /* Second argument is the TOKENIZER; see bm25_debug_tokenize_cfg's header. Shared
     * with the `tokenizer` reloption. */
    bm25_validate_tokenizer(tokenizer);

    if (strlen(language) >= BM25_STEMMER_NAME_LEN)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("bm25: language name \"%s\" is too long", language),
                 errdetail("The maximum length is %d bytes.",
                           BM25_STEMMER_NAME_LEN - 1)));

    memset(cfg, 0, sizeof(*cfg));
    strlcpy(cfg->language, language, BM25_STEMMER_NAME_LEN);
    /* Validated above, so anything but "cjk" is "standard" -- the same mapping as
     * bm25_analyzer_config_from_opts, so a probe answers as the index would. */
    cfg->tokenizer_type = (strcmp(tokenizer, "cjk") == 0)
        ? BM25_TOKENIZER_CJK : BM25_TOKENIZER_STANDARD;

    if (strcmp(stopwords, "none") == 0)
        cfg->stopwords = BM25_STOPWORDS_NONE;
    else if (strcmp(stopwords, "default") == 0)
        cfg->stopwords = BM25_STOPWORDS_DEFAULT;
    else
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("bm25: unknown stopwords value \"%s\" (expected \"default\" or \"none\")",
                        stopwords)));

    bm25_analyzer_default_config(cfg);   /* fills stem_dict_oid, stemmer_id, stopword_set_hash */
}

/*
 * bm25_debug_tokenize_cfg(text, tokenizer text, stopwords text, language text)
 * -- explicit-config overload.
 *
 * Builds a BM25AnalyzerConfig from the caller-supplied args. `language` drives the
 * Snowball stemmer; `stopwords` is "default" or "none"; `tokenizer` selects the
 * tokenizer, "standard" or "cjk". STABLE for the same reason as the
 * 1-arg form: catalog lookup for the dict OID.
 *
 * THE SECOND ARGUMENT IS THE TOKENIZER, NOT THE ANALYZER (#148 HDL-07), and it used
 * to be named `analyzer` here while being discarded under a comment that read
 * "standard is the only tokenizer in M3" -- the two knobs conflated in one
 * declaration. Every one of the eleven call sites in sql/ passes "standard", which is
 * a tokenizer value, so the NAME was the thing that was wrong, not the callers.
 *
 * It is now validated, through bm25_handler.c's bm25_validate_tokenizer -- the same
 * function the `tokenizer` reloption uses, deliberately shared rather than copied.
 * Before this it accepted any string whatsoever and discarded it, so
 * bm25_debug_tokenize(t,'TOTAL_NONSENSE','default','german') returned German stems
 * and reported nothing: the same accepted-and-ignored defect HDL-07 fixed on the
 * reloption, on the surface a test would have used to notice.
 *
 * There is deliberately NO `analyzer` argument here to validate against
 * bm25_validate_analyzer, so the asymmetry that leaves is nominal, not behavioural:
 * the reloption's reserved `analyzer` knob has no counterpart in this signature.
 */
PG_FUNCTION_INFO_V1(bm25_debug_tokenize_cfg);
Datum
bm25_debug_tokenize_cfg(PG_FUNCTION_ARGS)
{
    text               *in        = PG_GETARG_TEXT_PP(0);
    char               *tokenizer = text_to_cstring(PG_GETARG_TEXT_PP(1));
    char               *stopwords = text_to_cstring(PG_GETARG_TEXT_PP(2));
    char               *language  = text_to_cstring(PG_GETARG_TEXT_PP(3));
    BM25AnalyzerConfig  cfg;

    debug_cfg_from_args(&cfg, tokenizer, stopwords, language);

    PG_RETURN_ARRAYTYPE_P(bm25_tokenize_to_array(&cfg, in));
}

/* bm25_debug_analyze_positions(text, tokenizer, stopwords, language) -- the POSITION of
 * each token bm25_analyze emits, as an int[] parallel to bm25_debug_tokenize's text[].
 *
 * Exists because TEXT-05 was invisible without it. 65_multilexeme_tokens has exercised
 * the compound-splitting path since it was written, but asserts only token COUNTS -- so
 * the one dimension that was wrong (position advancing per lexeme instead of per run)
 * had no assertion anywhere. A probe that returns the tokens but not their positions
 * cannot distinguish the two behaviours. Development and regression testing only. */
PG_FUNCTION_INFO_V1(bm25_debug_analyze_positions);
Datum
bm25_debug_analyze_positions(PG_FUNCTION_ARGS)
{
    text               *in        = PG_GETARG_TEXT_PP(0);
    char               *tokenizer = text_to_cstring(PG_GETARG_TEXT_PP(1));
    char               *stopwords = text_to_cstring(PG_GETARG_TEXT_PP(2));
    char               *language  = text_to_cstring(PG_GETARG_TEXT_PP(3));
    BM25AnalyzerConfig  cfg;
    BM25Token          *toks;
    int                 ntok, i;
    Datum              *elems;
    ArrayType          *arr;

    debug_cfg_from_args(&cfg, tokenizer, stopwords, language);

    ntok  = bm25_analyze_query(&cfg, VARDATA_ANY(in), (int) VARSIZE_ANY_EXHDR(in), &toks);
    elems = (Datum *) palloc(sizeof(Datum) * Max(ntok, 1));
    for (i = 0; i < ntok; i++)
        elems[i] = Int32GetDatum((int32) toks[i].pos);

    arr = construct_array(elems, ntok, INT4OID, sizeof(int32), true, TYPALIGN_INT);
    PG_RETURN_ARRAYTYPE_P(arr);
}
