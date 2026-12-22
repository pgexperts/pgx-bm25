/*
 * bm25_cjk.c -- the character layer of tokenizer = 'cjk': UTF-8 decode, width fold,
 * script classification and run segmentation.
 *
 * ROLE IN THE SYSTEM. The 'cjk' tokenizer cuts text into maximal runs of one class and
 * indexes a CJK run as overlapping bigrams while a WORD run takes the 'standard'
 * pipeline (dictionary, stoplist, case fold). This file answers the two questions that
 * split needs -- what is this character, and where does a run begin -- plus a hash of
 * its own answers for the analyzer fingerprint (bm25_cjk_probe). It forms no terms,
 * assigns no positions and checks no interrupts; those are the caller's, so that the
 * token array, the term cap and cancellation stay in one place (bm25_tokenize.c). In
 * return the file touches no PostgreSQL state at all: no palloc, no ereport, no
 * encoding or locale lookup. That is what lets the BM25_CJK_SELFTEST block at the end
 * build it as a standalone binary, and it is also the determinism argument: every
 * answer here is a function of the input bytes and this source.
 *
 * ALSO USED BY 'standard'. In a UTF-8 database the 'standard' tokenizer asks
 * bm25_cjk_classify whether a non-ASCII character is a separator (utf8_char_is_word in
 * bm25_analyzer.c, #375, ADR 0130), so the separator ranges serve both tokenizers and
 * moving one bumps both BM25_ANALYZER_REVISION and BM25_CJK_REVISION. It takes only the
 * separator answer: CJK and WORD characters alike join a word there. Because the lookup
 * folds width first, fullwidth punctuation separates, though the term keeps its bytes.
 *
 * UTF-8 ONLY. The decoder assumes UTF-8; the tokenizer is refused at DDL time in any
 * other database encoding, so nothing else should reach it. Sequence lengths follow
 * core's pg_utf_mblen exactly, so a unit always ends where bm25_mblen_bounded would put
 * the character boundary and spans stay comparable with the snippet code's character
 * walks.
 *
 * THE TABLE IS HAND-WRITTEN AND BLOCK-ALIGNED. The 41 ranges in cjk_ranges[] follow
 * Unicode block boundaries where they can -- whole blocks, runs of adjacent blocks,
 * all of planes 2 and 3 -- and split a block only by character role (Latin-1 Supplement
 * around its letters, CJK Symbols and Punctuation, General Punctuation around the
 * joiners). So an ideograph Unicode assigns
 * later inside a listed range is already classified, and a code point that is
 * unassigned inside a range classifies with the range. Nothing is read from the
 * server: PostgreSQL's Unicode tables move with the major (15.1 in 17, 16.0 in 18, 17.0
 * in 19), which ADR 0114 already rejected as an input the fingerprint cannot see.
 *
 * FOLD BEFORE CLASSIFY. Fullwidth ASCII (FF01-FF5E) folds to ASCII by subtraction;
 * halfwidth punctuation and katakana (FF61-FF9F) fold to their fullwidth forms through
 * a 63-entry table, and a halfwidth katakana letter immediately followed by the
 * halfwidth voiced (FF9E) or semi-voiced (FF9F) mark becomes the precomposed katakana
 * when Unicode has one. Classification sees only the folded code point, which is why a
 * fullwidth letter joins a WORD run and a halfwidth ideographic full stop is a
 * separator. Nothing else is normalized: no NFC/NFKC, no fold of the fullwidth currency
 * signs FFE0-FFE6 (separators as they stand) and none of halfwidth Hangul (CJK as it
 * stands).
 *
 * VARIATION SELECTORS ARE DROPPED (#375, ADR 0130). A selector (FE00-FE0F, E0100-E01EF)
 * picks a glyph for the character before it and is not a character of its own, so after a
 * CJK or SEP character it is absorbed into that unit's source span and reaches no folded
 * byte: text gives the same terms with it or without it, and variants are not told apart.
 * At most BM25_CJK_MAX_SELECTORS in a row are absorbed; any beyond that are WORD units, so
 * a long run of them cannot stretch one character's span without limit.
 * Absorbing happens before the look-ahead for a voiced mark, so a selector between a
 * halfwidth letter and its mark does not stop them composing. After a WORD character (a
 * letter, most emoji), or with nothing before it, a selector is a WORD unit, as
 * bm25_cjk_classify says: a WORD run's bytes stay the ones 'standard' would see.
 *
 * MEMORY SAFETY ON BAD INPUT. Text reaching an analyzer has passed the server's encoding
 * verification, so the decoder does not validate. Its one guarantee is bounds: it
 * reads only the bytes the lead byte's length grants, never past textlen, and a
 * sequence that textlen cuts short is REPORTED (-1, or seg->truncated) for the caller
 * to raise core's "invalid byte sequence" error. Both look-aheads (selectors, voiced
 * mark) obey the same rule, so a mark cut short leaves the letter uncomposed and is
 * reported on the next step. An invalid sequence that reached a datum some other way is classified by
 * whatever value it decodes to.
 */
#include "postgres.h"

#include "bm25_cjk.h"

/*
 * One classification range, over FOLDED code points. Sorted ascending and
 * non-overlapping so bm25_cjk_classify can binary-search it; the selftest restates the
 * boundaries independently. 20 CJK ranges and 21 separator ranges; every other code
 * point at or above 0x80 is WORD.
 *
 * The separator ranges serve BOTH tokenizers: in a UTF-8 database 'standard' splits on
 * them too (bm25_next_char, #375), so moving one bumps BM25_ANALYZER_REVISION as well as
 * BM25_CJK_REVISION.
 */
typedef struct BM25CjkRange
{
    uint32          lo;
    uint32          hi;
    BM25CjkClass    cls;
} BM25CjkRange;

static const BM25CjkRange cjk_ranges[] = {
    /* Latin-1 Supplement, less its letters (U+00AA, U+00B5 and U+00BA among them): the
     * controls, the no-break space, signs and punctuation. These are the bytes the LATIN1
     * word table (bm25_sb_wordclass.c) leaves clear, restated because this file cannot
     * call it; t/026 compares the two, so that a text splits the same way in a LATIN1 and
     * a UTF-8 database. */
    {0x00080, 0x000A9, BM25_CJK_CLASS_SEP},
    {0x000AB, 0x000B4, BM25_CJK_CLASS_SEP},
    {0x000B6, 0x000B9, BM25_CJK_CLASS_SEP},
    {0x000BB, 0x000BF, BM25_CJK_CLASS_SEP},
    {0x000D7, 0x000D7, BM25_CJK_CLASS_SEP},     /* multiplication sign */
    {0x000F7, 0x000F7, BM25_CJK_CLASS_SEP},     /* division sign */
    {0x01100, 0x011FF, BM25_CJK_CLASS_CJK},     /* Hangul Jamo */
    /* General Punctuation, less U+200C/U+200D: the joiners sit inside words (Indic,
     * emoji sequences) and stay WORD. U+200B (zero width space) is a separator. */
    {0x02000, 0x0200B, BM25_CJK_CLASS_SEP},
    {0x0200E, 0x0206F, BM25_CJK_CLASS_SEP},
    {0x02E00, 0x02E7F, BM25_CJK_CLASS_SEP},     /* Supplemental Punctuation */
    {0x02E80, 0x02FDF, BM25_CJK_CLASS_CJK},     /* CJK Radicals Supplement, Kangxi Radicals */
    /* CJK Symbols and Punctuation is split: its letters and numerals (iteration marks,
     * closing mark, ideographic zero, Hangzhou numerals, vertical kana repeat marks,
     * masu mark) are CJK and everything else in the block is a separator. */
    {0x03000, 0x03004, BM25_CJK_CLASS_SEP},
    {0x03005, 0x03007, BM25_CJK_CLASS_CJK},
    {0x03008, 0x03020, BM25_CJK_CLASS_SEP},
    {0x03021, 0x03029, BM25_CJK_CLASS_CJK},
    {0x0302A, 0x03030, BM25_CJK_CLASS_SEP},
    {0x03031, 0x03035, BM25_CJK_CLASS_CJK},
    {0x03036, 0x03037, BM25_CJK_CLASS_SEP},
    {0x03038, 0x0303C, BM25_CJK_CLASS_CJK},
    {0x0303D, 0x0303F, BM25_CJK_CLASS_SEP},
    /* Hiragana and Katakana. 3040, 3097 and 3098 are unassigned and fall through to
     * WORD; the voicing marks 3099-309F are CJK so a decomposed kana stays in its run. */
    {0x03041, 0x03096, BM25_CJK_CLASS_CJK},
    {0x03099, 0x0309F, BM25_CJK_CLASS_CJK},
    {0x030A0, 0x030A0, BM25_CJK_CLASS_SEP},     /* katakana-hiragana double hyphen */
    {0x030A1, 0x030FA, BM25_CJK_CLASS_CJK},
    {0x030FB, 0x030FB, BM25_CJK_CLASS_SEP},     /* katakana middle dot */
    {0x030FC, 0x030FF, BM25_CJK_CLASS_CJK},     /* prolonged mark, iteration marks, koto */
    {0x03131, 0x0318E, BM25_CJK_CLASS_CJK},     /* Hangul Compatibility Jamo */
    {0x031F0, 0x031FF, BM25_CJK_CLASS_CJK},     /* Katakana Phonetic Extensions */
    {0x03400, 0x04DBF, BM25_CJK_CLASS_CJK},     /* CJK Unified Ideographs Extension A */
    {0x04E00, 0x09FFF, BM25_CJK_CLASS_CJK},     /* CJK Unified Ideographs */
    {0x0A960, 0x0A97F, BM25_CJK_CLASS_CJK},     /* Hangul Jamo Extended-A */
    {0x0AC00, 0x0D7FF, BM25_CJK_CLASS_CJK},     /* Hangul Syllables, Jamo Extended-B */
    {0x0F900, 0x0FAFF, BM25_CJK_CLASS_CJK},     /* CJK Compatibility Ideographs */
    {0x0FE10, 0x0FE1F, BM25_CJK_CLASS_SEP},     /* Vertical Forms */
    {0x0FE30, 0x0FE6F, BM25_CJK_CLASS_SEP},     /* CJK Compatibility, Small Form Variants */
    /* What remains of Halfwidth and Fullwidth Forms once FF01-FF5E and FF61-FF9F have
     * been folded away (they never reach the table). */
    {0x0FF00, 0x0FF00, BM25_CJK_CLASS_SEP},
    {0x0FF5F, 0x0FF60, BM25_CJK_CLASS_SEP},     /* fullwidth white parentheses */
    {0x0FFA0, 0x0FFDC, BM25_CJK_CLASS_CJK},     /* halfwidth Hangul, deliberately not folded */
    {0x0FFDD, 0x0FFEF, BM25_CJK_CLASS_SEP},     /* includes the fullwidth currency signs */
    /* Kana Extended-B, Kana Supplement, Kana Extended-A, Small Kana Extension */
    {0x1AFF0, 0x1B16F, BM25_CJK_CLASS_CJK},
    /* Planes 2 and 3 whole: every ideograph extension from B onward and the
     * Compatibility Ideographs Supplement, including the ones not yet assigned. */
    {0x20000, 0x3FFFF, BM25_CJK_CLASS_CJK},
};

/*
 * Halfwidth CJK punctuation and katakana, FF61-FF9F, to their fullwidth forms: the
 * compatibility decompositions Unicode gives these 63 characters, written out so the
 * mapping does not depend on any Unicode library. Indexed by cp - 0xFF61.
 */
static const uint16 halfwidth_fold[63] = {
    0x3002, 0x300C, 0x300D, 0x3001, 0x30FB,             /* FF61-FF65 punctuation */
    0x30F2,                                             /* FF66 wo */
    0x30A1, 0x30A3, 0x30A5, 0x30A7, 0x30A9,             /* FF67-FF6B small a-o */
    0x30E3, 0x30E5, 0x30E7, 0x30C3,                     /* FF6C-FF6F small ya, yu, yo, tu */
    0x30FC,                                             /* FF70 prolonged sound mark */
    0x30A2, 0x30A4, 0x30A6, 0x30A8, 0x30AA,             /* FF71-FF75 a-o */
    0x30AB, 0x30AD, 0x30AF, 0x30B1, 0x30B3,             /* FF76-FF7A ka-ko */
    0x30B5, 0x30B7, 0x30B9, 0x30BB, 0x30BD,             /* FF7B-FF7F sa-so */
    0x30BF, 0x30C1, 0x30C4, 0x30C6, 0x30C8,             /* FF80-FF84 ta-to */
    0x30CA, 0x30CB, 0x30CC, 0x30CD, 0x30CE,             /* FF85-FF89 na-no */
    0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB,             /* FF8A-FF8E ha-ho */
    0x30DE, 0x30DF, 0x30E0, 0x30E1, 0x30E2,             /* FF8F-FF93 ma-mo */
    0x30E4, 0x30E6, 0x30E8,                             /* FF94-FF96 ya, yu, yo */
    0x30E9, 0x30EA, 0x30EB, 0x30EC, 0x30ED,             /* FF97-FF9B ra-ro */
    0x30EF, 0x30F3,                                     /* FF9C wa, FF9D n */
    0x3099, 0x309A                                      /* FF9E, FF9F combining marks */
};

/* The halfwidth voiced and semi-voiced sound marks, which compose with a preceding
 * halfwidth letter. */
#define HW_VOICED       0xFF9E
#define HW_SEMIVOICED   0xFF9F

/* Fullwidth katakana bases that take the voiced mark. In the Katakana block each
 * voiced form directly follows its base (KA 30AB, GA 30AC), and in the HA row the
 * semi-voiced form follows that (HA 30CF, BA 30D0, PA 30D1). U, WA and WO are the
 * exceptions, voiced at 30F4, 30F7 and 30FA, and are handled separately. */
static const uint16 voiceable_bases[] = {
    0x30AB, 0x30AD, 0x30AF, 0x30B1, 0x30B3,             /* ka ki ku ke ko */
    0x30B5, 0x30B7, 0x30B9, 0x30BB, 0x30BD,             /* sa si su se so */
    0x30BF, 0x30C1, 0x30C4, 0x30C6, 0x30C8,             /* ta ti tu te to */
    0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB              /* ha hi hu he ho */
};

/*
 * utf8_seq_len -- encoded length implied by a lead byte.
 *
 * Deliberately core's pg_utf_mblen rule, including its answer of 1 for a continuation
 * byte or an F8-FF byte in lead position: the analyzer's 'standard' path measures
 * characters with that function, and a different rule here would let the two
 * tokenizers disagree about where a character ends.
 */
static int
utf8_seq_len(unsigned char lead)
{
    if ((lead & 0x80) == 0)
        return 1;
    if ((lead & 0xE0) == 0xC0)
        return 2;
    if ((lead & 0xF0) == 0xE0)
        return 3;
    if ((lead & 0xF8) == 0xF0)
        return 4;
    return 1;
}

/* Decode exactly len bytes (the caller has checked they are owned). Payload bits only:
 * nothing is validated, so a malformed sequence yields whatever value its bits spell. */
static uint32
utf8_decode(const unsigned char *p, int len)
{
    switch (len)
    {
        case 2:
            return ((uint32) (p[0] & 0x1F) << 6) | (p[1] & 0x3F);
        case 3:
            return ((uint32) (p[0] & 0x0F) << 12) | ((uint32) (p[1] & 0x3F) << 6) |
                (p[2] & 0x3F);
        case 4:
            return ((uint32) (p[0] & 0x07) << 18) | ((uint32) (p[1] & 0x3F) << 12) |
                ((uint32) (p[2] & 0x3F) << 6) | (p[3] & 0x3F);
        default:
            return p[0];
    }
}

/* Encode a folded code point. Only reached for a code point a fold produced, which is
 * always below 0x10000, but the four-byte arm keeps the function total. */
static int
utf8_encode(uint32 cp, char *out)
{
    if (cp < 0x80)
    {
        out[0] = (char) cp;
        return 1;
    }
    if (cp < 0x800)
    {
        out[0] = (char) (0xC0 | (cp >> 6));
        out[1] = (char) (0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000)
    {
        out[0] = (char) (0xE0 | (cp >> 12));
        out[1] = (char) (0x80 | ((cp >> 6) & 0x3F));
        out[2] = (char) (0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = (char) (0xF0 | (cp >> 18));
    out[1] = (char) (0x80 | ((cp >> 12) & 0x3F));
    out[2] = (char) (0x80 | ((cp >> 6) & 0x3F));
    out[3] = (char) (0x80 | (cp & 0x3F));
    return 4;
}

/*
 * bm25_cjk_fold -- the single-character width fold.
 *
 * Fullwidth ASCII by subtraction, halfwidth forms by table, everything else unchanged.
 * Composition with a following mark needs the next character, so it lives in
 * bm25_cjk_next_unit; this function folds a lone FF9E/FF9F to its combining mark.
 */
uint32
bm25_cjk_fold(uint32 cp)
{
    if (cp >= 0xFF01 && cp <= 0xFF5E)
        return cp - 0xFEE0;
    if (cp >= 0xFF61 && cp <= 0xFF9F)
        return halfwidth_fold[cp - 0xFF61];
    return cp;
}

/*
 * kana_compose -- the precomposed katakana for a folded base and a halfwidth mark, or 0
 * when Unicode has none (a vowel, N, the prolonged sound mark, a small kana, or a
 * semi-voiced mark on anything outside the HA row). There are 28 such pairs: 23 voiced,
 * 5 semi-voiced.
 */
static uint32
kana_compose(uint32 base, uint32 mark)
{
    int     i;

    if (mark == HW_VOICED)
    {
        if (base == 0x30A6)
            return 0x30F4;      /* U -> VU */
        if (base == 0x30EF)
            return 0x30F7;      /* WA -> VA */
        if (base == 0x30F2)
            return 0x30FA;      /* WO -> VO */
        for (i = 0; i < (int) lengthof(voiceable_bases); i++)
            if (voiceable_bases[i] == base)
                return base + 1;
        return 0;
    }
    /* Semi-voiced: the HA row only, each form two after its base. */
    if (base == 0x30CF || base == 0x30D2 || base == 0x30D5 || base == 0x30D8 ||
        base == 0x30DB)
        return base + 2;
    return 0;
}

/* Class of an already-folded code point. */
static BM25CjkClass
classify_folded(uint32 cp)
{
    int     lo;
    int     hi;

    /* ASCII: letters and digits are WORD, everything else separates. This is the
     * 'standard' tokenizer's own test (bm25_is_word_byte's ASCII branch, isalnum)
     * written as explicit ranges, so it reads no LC_CTYPE; every C library this builds
     * on agrees with isalnum on 7-bit input. */
    if (cp < 0x80)
    {
        if ((cp >= '0' && cp <= '9') || (cp >= 'A' && cp <= 'Z') ||
            (cp >= 'a' && cp <= 'z'))
            return BM25_CJK_CLASS_WORD;
        return BM25_CJK_CLASS_SEP;
    }

    lo = 0;
    hi = (int) lengthof(cjk_ranges) - 1;
    while (lo <= hi)
    {
        int     mid = lo + (hi - lo) / 2;

        if (cp < cjk_ranges[mid].lo)
            hi = mid - 1;
        else if (cp > cjk_ranges[mid].hi)
            lo = mid + 1;
        else
            return cjk_ranges[mid].cls;
    }
    return BM25_CJK_CLASS_WORD;
}

/*
 * bm25_cjk_classify -- class of a single code point as it stands in text: folded
 * first, then looked up. Total over every uint32; a value outside Unicode is WORD.
 */
BM25CjkClass
bm25_cjk_classify(uint32 cp)
{
    return classify_folded(bm25_cjk_fold(cp));
}

/*
 * selector_run_len -- bytes of the variation selectors at the start of p[0..remaining),
 * counting at most BM25_CJK_MAX_SELECTORS of them.
 *
 * A selector that remaining cuts short is left for the next step to report.
 */
static int
selector_run_len(const unsigned char *p, int remaining)
{
    int     len = 0;
    int     n;

    for (n = 0; n < BM25_CJK_MAX_SELECTORS && len < remaining; n++)
    {
        int     clen = utf8_seq_len(p[len]);
        uint32  cp;

        if (clen > remaining - len)
            break;
        cp = utf8_decode(p + len, clen);
        if (!((cp >= 0xFE00 && cp <= 0xFE0F) || (cp >= 0xE0100 && cp <= 0xE01EF)))
            break;
        len += clen;
    }
    return len;
}

/*
 * bm25_cjk_next_unit -- decode, fold and classify the unit starting at text[off].
 *
 * Requires 0 <= off < textlen. Returns the source bytes the unit covers (>= 1, the
 * caller's step; absorbed selectors count), or -1 when the character at off is longer
 * than the textlen - off bytes that remain; nothing past textlen is read in either case.
 * The look-aheads for selectors and for a halfwidth mark are bounded the same way and
 * simply decline a character that is cut short.
 */
int
bm25_cjk_next_unit(const char *text, int textlen, int off, BM25CjkUnit *u)
{
    const unsigned char *p = (const unsigned char *) text + off;
    int         remaining = textlen - off;
    int         len = utf8_seq_len(p[0]);
    uint32      cp;
    uint32      folded;
    BM25CjkClass cls;
    int         src_len;

    if (len > remaining)
        return -1;
    cp = utf8_decode(p, len);
    folded = bm25_cjk_fold(cp);
    cls = classify_folded(folded);
    src_len = len;
    if (cls != BM25_CJK_CLASS_WORD)
        src_len += selector_run_len(p + src_len, remaining - src_len);

    /* Composition: a halfwidth letter (FF66-FF9D, which includes the prolonged sound
     * mark; kana_compose declines it) followed by a whole halfwidth mark. The composed
     * form is katakana too, so cls stands. */
    if (cp >= 0xFF66 && cp <= 0xFF9D && remaining > src_len)
    {
        int     mlen = utf8_seq_len(p[src_len]);

        if (mlen <= remaining - src_len)
        {
            uint32  mark = utf8_decode(p + src_len, mlen);

            if (mark == HW_VOICED || mark == HW_SEMIVOICED)
            {
                uint32  composed = kana_compose(folded, mark);

                if (composed != 0)
                {
                    folded = composed;
                    src_len += mlen;
                    src_len += selector_run_len(p + src_len, remaining - src_len);
                }
            }
        }
    }

    u->cp = folded;
    u->cls = cls;
    u->src_off = off;
    u->src_len = src_len;
    if (folded == cp)
    {
        /* Untouched: the source bytes themselves (the character's, without any selector
         * absorbed after it), not a re-encoding, so a WORD run hands
         * the dictionary exactly the bytes 'standard' would. For a malformed sequence
         * only the bytes are guaranteed: its class follows the value it decodes to, so
         * an overlong encoding of a space separates. Encoding verification keeps such
         * input out of text values. */
        memcpy(u->folded, p, len);
        u->folded_len = len;
    }
    else
        u->folded_len = utf8_encode(folded, u->folded);
    return src_len;
}

void
bm25_cjk_seg_init(BM25CjkSeg *seg, const char *text, int textlen)
{
    seg->text = text;
    seg->textlen = textlen;
    seg->off = 0;
    seg->prev_end = -1;
    seg->prev_cls = BM25_CJK_CLASS_SEP;
    seg->truncated = false;
}

/*
 * bm25_cjk_seg_next -- the next non-separator unit, with *run_start set when it begins
 * a new run.
 *
 * A run is a maximal stretch of units of one class with no separator between them, so
 * a unit starts a run when it is the first, when its class differs from the previous
 * unit's, or when a separator was skipped since that unit (its offset is not where
 * the previous one ended). Units are handed out one at a time rather than as whole
 * runs because a CJK run has no length limit -- a megabyte of unspaced text is one run
 * -- and the caller has to emit bigrams and check for interrupts as it goes.
 *
 * Returns false at the end of the text, or when a character overruns it; the latter
 * sets seg->truncated and leaves seg->off at that character for the caller to report.
 * Once false, every later call returns false again.
 */
bool
bm25_cjk_seg_next(BM25CjkSeg *seg, BM25CjkUnit *u, bool *run_start)
{
    while (seg->off < seg->textlen)
    {
        int     n = bm25_cjk_next_unit(seg->text, seg->textlen, seg->off, u);

        if (n < 0)
        {
            seg->truncated = true;
            return false;
        }
        seg->off += n;
        if (u->cls == BM25_CJK_CLASS_SEP)
            continue;
        *run_start = (u->src_off != seg->prev_end || u->cls != seg->prev_cls);
        seg->prev_end = seg->off;
        seg->prev_cls = u->cls;
        return true;
    }
    return false;
}

/*
 * ---- The fingerprint probe (component 8, tokenizer != 'standard') ----
 *
 * WHY A PROBE AS WELL AS A REVISION NUMBER. BM25_CJK_REVISION records a deliberate
 * change to this file's output; the probe records the output itself. A table edit
 * that forgot the bump, or a build that miscompiles the classifier, moves the probe
 * and therefore every 'cjk' index's fingerprint, so the existing gate refuses to scan
 * or insert with a binary whose character layer disagrees with the one that built
 * the index. The selftest pins its value, which is what makes "forgot the bump" a
 * CI failure rather than a field discovery.
 *
 * WHAT IT COVERS. One probe string per classification range -- the code point
 * below it, its first, its last, and the one above -- so a moved boundary on either
 * side changes some unit's class; the ASCII letters and digits with their
 * neighbours; both ends of the fullwidth fold; every halfwidth form in order;
 * every halfwidth letter followed by each of the two marks, which includes all 28
 * compositions and every pair that must not compose; both ends of the two variation
 * selector ranges, with their neighbours, after a base of each class and between a
 * halfwidth letter and its mark; and runs of selectors longer than the cap, at each place
 * one is absorbed, so that changing BM25_CJK_MAX_SELECTORS moves the probe. The range
 * strings are generated from cjk_ranges[] rather than restated: a boundary edit changes
 * both the input and the output, and either change is enough.
 *
 * WHAT IT HASHES. For each string: its byte length, then for every unit (separators
 * included, since their class is part of the behaviour) the class, the span and the
 * folded bytes, each length-prefixed so no two different streams can concatenate to
 * the same bytes. It runs only the fold and the classifier -- never a dictionary, a
 * collation or the server's encoding machinery -- so its value is a function of this
 * file alone, which is what lets the analyzer compute it once per backend and cache
 * it with no invalidation.
 *
 * FNV-1a 32-bit with the analyzer's constants (bm25_analyzer.c, an on-disk contract),
 * restated here because this file links nothing from the backend.
 */
#define CJK_FNV1A_OFFSET    0x811c9dc5u
#define CJK_FNV1A_PRIME     0x01000193u

/* Longest probe string: the 63 halfwidth forms at three bytes each. The others hold at
 * most 13 code points of at most four bytes. */
#define CJK_PROBE_BUF       (63 * 3)

static uint32
cjk_fnv1a(const unsigned char *p, int n, uint32 h)
{
    int     i;

    for (i = 0; i < n; i++)
    {
        h ^= p[i];
        h *= CJK_FNV1A_PRIME;
    }
    return h;
}

static uint32
cjk_fnv1a_le32(uint32 v, uint32 h)
{
    unsigned char   le[4];

    le[0] = (unsigned char) (v & 0xFF);
    le[1] = (unsigned char) ((v >> 8) & 0xFF);
    le[2] = (unsigned char) ((v >> 16) & 0xFF);
    le[3] = (unsigned char) ((v >> 24) & 0xFF);
    return cjk_fnv1a(le, 4, h);
}

/* Hash one probe string's units into h. Every unit is whole (the string was encoded
 * here), so bm25_cjk_next_unit cannot report a cut; a -1 would still end the walk
 * rather than loop. */
static uint32
cjk_probe_string(const char *s, int len, uint32 h)
{
    int     off = 0;

    h = cjk_fnv1a_le32((uint32) len, h);
    while (off < len)
    {
        BM25CjkUnit     u;
        int             n = bm25_cjk_next_unit(s, len, off, &u);
        unsigned char   cls;

        if (n < 0)
            break;
        cls = (unsigned char) u.cls;
        h = cjk_fnv1a(&cls, 1, h);
        h = cjk_fnv1a_le32((uint32) u.src_off, h);
        h = cjk_fnv1a_le32((uint32) u.src_len, h);
        h = cjk_fnv1a_le32((uint32) u.folded_len, h);
        h = cjk_fnv1a((const unsigned char *) u.folded, u.folded_len, h);
        off += n;
    }
    return h;
}

/* Encode a list of code points into buf and hash it as one probe string. */
static uint32
cjk_probe_cps(const uint32 *cps, int ncps, uint32 h)
{
    char    buf[CJK_PROBE_BUF];
    int     len = 0;
    int     i;

    for (i = 0; i < ncps; i++)
        len += utf8_encode(cps[i], buf + len);
    return cjk_probe_string(buf, len, h);
}

/*
 * bm25_cjk_probe -- fingerprint component 8's value: FNV-1a over LE32(revision) and
 * the fold-and-classify output for the probe strings above. Pure and deterministic;
 * the caller passes BM25_CJK_REVISION (bm25_format.h), which this file does not
 * include so that the selftest builds without the on-disk headers.
 */
uint32
bm25_cjk_probe(uint32 revision)
{
    static const uint32 ascii_edges[] = {
        0x2F, 0x30, 0x39, 0x3A, 0x40, 0x41, 0x5A, 0x5B, 0x60, 0x61, 0x7A, 0x7B, 0x7F
    };
    static const uint32 fullwidth_edges[] = {0xFF00, 0xFF01, 0xFF5E, 0xFF5F};
    static const uint32 selector_edges[] = {
        0xFDFF, 0xFE00, 0xFE0F, 0xFE10, 0xE00FF, 0xE0100, 0xE01EF, 0xE01F0
    };
    /* CJK, SEP, WORD, and a fullwidth letter, whose class is its folded form's */
    static const uint32 selector_bases[] = {0x845B, 0x3001, 0x41, 0xFF21};
    /* Eight selectors in a row after a CJK character, a separator, a halfwidth letter and
     * a composed pair. Eight is written out, not computed from BM25_CJK_MAX_SELECTORS: a
     * length that followed the cap would change the input with it, and one no longer than
     * the cap would not show a change. Keep it above the cap. */
    static const uint32 selector_runs[][11] = {
        {0x845B, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0x98FE, 0x533A},
        {0x3001, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0x98FE, 0x533A},
        {0xFF76, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, HW_VOICED, 0x98FE},
        {0xFF76, HW_VOICED, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0xFE00, 0x98FE}
    };
    uint32      h = CJK_FNV1A_OFFSET;
    uint32      cps[63];
    int         i;
    int         j;
    uint32      c;

    h = cjk_fnv1a_le32(revision, h);

    for (i = 0; i < (int) lengthof(cjk_ranges); i++)
    {
        cps[0] = cjk_ranges[i].lo - 1;
        cps[1] = cjk_ranges[i].lo;
        cps[2] = cjk_ranges[i].hi;
        cps[3] = cjk_ranges[i].hi + 1;
        h = cjk_probe_cps(cps, 4, h);
    }
    h = cjk_probe_cps(ascii_edges, (int) lengthof(ascii_edges), h);
    h = cjk_probe_cps(fullwidth_edges, (int) lengthof(fullwidth_edges), h);

    /* FF61-FF9F as one string: consecutive forms, so the run also exercises the
     * composition look-ahead declining every letter that is followed by a letter. */
    for (c = 0xFF61; c <= 0xFF9F; c++)
        cps[c - 0xFF61] = c;
    h = cjk_probe_cps(cps, 63, h);

    /* Every halfwidth letter (FF66-FF9D) with each mark. */
    for (c = 0xFF66; c <= 0xFF9D; c++)
    {
        cps[0] = c;
        cps[1] = HW_VOICED;
        h = cjk_probe_cps(cps, 2, h);
        cps[1] = HW_SEMIVOICED;
        h = cjk_probe_cps(cps, 2, h);
    }

    /* Variation selectors: base, selector or neighbour, CJK character; then one on each
     * side of a mark that composes. */
    for (i = 0; i < (int) lengthof(selector_edges); i++)
    {
        for (j = 0; j < (int) lengthof(selector_bases); j++)
        {
            cps[0] = selector_bases[j];
            cps[1] = selector_edges[i];
            cps[2] = 0x98FE;
            h = cjk_probe_cps(cps, 3, h);
        }
        cps[0] = 0xFF76;
        cps[1] = selector_edges[i];
        cps[2] = HW_VOICED;
        cps[3] = selector_edges[i];
        h = cjk_probe_cps(cps, 4, h);
    }
    for (i = 0; i < (int) lengthof(selector_runs); i++)
        h = cjk_probe_cps(selector_runs[i], (int) lengthof(selector_runs[i]), h);
    return h;
}

/*
 * Standalone self-check. Compile with -DBM25_CJK_SELFTEST; it needs the server headers
 * (for c.h's types) and links nothing but libc:
 *
 *   cc -DBM25_CJK_SELFTEST -O1 -g -Wall -Wextra -Wmissing-prototypes \
 *      -Wdeclaration-after-statement -Werror \
 *      -fsanitize=address,undefined -fno-sanitize-recover=all \
 *      -I src -I "$(pg_config --includedir-server)" \
 *      -x c src/bm25_cjk.c -o /tmp/bm25_cjk_selftest && /tmp/bm25_cjk_selftest
 *
 * CI runs that as a gating step of build-and-test. The sanitizers are part of the
 * check, not an extra: every input is handed over in an exactly-sized heap block, and
 * a read one byte past textlen (in the composition look-ahead, say) changes no output,
 * so only ASan can see it.
 *
 * The expected values are restated, not derived from the tables above. The range
 * boundaries are copied from the design's classification table (those in U+0080-U+00FF
 * from the LATIN1 word table), and each neighbour's class was computed from that table and
 * the fold, not from cjk_ranges[]. The 63
 * halfwidth mappings and the 28 compositions are what Unicode's NFKC normalization
 * gives each character and each letter+mark pair, independent of halfwidth_fold[] and
 * of kana_compose's arithmetic. test_exhaustive then classifies every code point
 * through a reference built only from those restated values. A disagreement means one
 * of the two sides is wrong.
 */
#ifdef BM25_CJK_SELFTEST
#include <stdlib.h>
/* port.h redirects these to the backend's own printf family, which the selftest binary
 * does not link; take libc's. */
#undef printf
#undef fprintf
#include <stdio.h>

static int  st_checks = 0;
static int  st_failures = 0;

/* Not assert(): every check runs, counts and reports, whether or not NDEBUG is set. */
#define CHECK(cond, ...) \
    do { \
        st_checks++; \
        if (!(cond)) \
        { \
            st_failures++; \
            fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); \
            fprintf(stderr, __VA_ARGS__); \
            fprintf(stderr, "\n"); \
        } \
    } while (0)

/* The selftest's own encoder, so a fault in utf8_encode cannot hide itself. */
static int
st_encode(uint32 cp, unsigned char *out)
{
    if (cp < 0x80)
    {
        out[0] = (unsigned char) cp;
        return 1;
    }
    if (cp < 0x800)
    {
        out[0] = (unsigned char) (0xC0 | (cp >> 6));
        out[1] = (unsigned char) (0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000)
    {
        out[0] = (unsigned char) (0xE0 | (cp >> 12));
        out[1] = (unsigned char) (0x80 | ((cp >> 6) & 0x3F));
        out[2] = (unsigned char) (0x80 | (cp & 0x3F));
        return 3;
    }
    out[0] = (unsigned char) (0xF0 | (cp >> 18));
    out[1] = (unsigned char) (0x80 | ((cp >> 12) & 0x3F));
    out[2] = (unsigned char) (0x80 | ((cp >> 6) & 0x3F));
    out[3] = (unsigned char) (0x80 | (cp & 0x3F));
    return 4;
}

/* Run bm25_cjk_next_unit over a byte string held in an exactly-sized heap block. */
static int
st_unit(const unsigned char *bytes, int len, BM25CjkUnit *u)
{
    char   *buf = malloc(len > 0 ? (size_t) len : 1);
    int     n;

    if (buf == NULL)
    {
        fprintf(stderr, "out of memory\n");
        exit(2);
    }
    memcpy(buf, bytes, len);
    n = bm25_cjk_next_unit(buf, len, 0, u);
    free(buf);
    return n;
}

/* Class of one code point both ways: the classifier directly, and the unit path over
 * its UTF-8 encoding, which must also consume exactly that encoding. */
static void
st_class(uint32 cp, BM25CjkClass want)
{
    unsigned char   b[4];
    int             len = st_encode(cp, b);
    BM25CjkUnit     u;
    int             n = st_unit(b, len, &u);

    CHECK(bm25_cjk_classify(cp) == want, "classify(U+%04X) = %d, want %d",
          (unsigned) cp, (int) bm25_cjk_classify(cp), (int) want);
    CHECK(n == len && u.cls == want, "next_unit(U+%04X) = %d/class %d, want %d/class %d",
          (unsigned) cp, n, (int) u.cls, len, (int) want);
}

/* ---- every range's first and last code point, and the ones just outside ---- */
static const struct
{
    uint32          lo;
    uint32          hi;
    BM25CjkClass    cls;
    BM25CjkClass    below;          /* class of lo - 1 */
    BM25CjkClass    above;          /* class of hi + 1 */
}           st_ranges[] = {
    {0x00080, 0x000A9, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD},
    {0x000AB, 0x000B4, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x000B6, 0x000B9, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x000BB, 0x000BF, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x000D7, 0x000D7, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x000F7, 0x000F7, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x01100, 0x011FF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x02000, 0x0200B, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x0200E, 0x0206F, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x02E00, 0x02E7F, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_CJK},
    {0x02E80, 0x02FDF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD},
    {0x03000, 0x03004, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_CJK},
    {0x03005, 0x03007, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP},
    {0x03008, 0x03020, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_CJK},
    {0x03021, 0x03029, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP},
    {0x0302A, 0x03030, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_CJK},
    {0x03031, 0x03035, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP},
    {0x03036, 0x03037, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_CJK},
    {0x03038, 0x0303C, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP},
    {0x0303D, 0x0303F, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD},
    {0x03041, 0x03096, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x03099, 0x0309F, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_SEP},
    {0x030A0, 0x030A0, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_CJK},
    {0x030A1, 0x030FA, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP},
    {0x030FB, 0x030FB, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_CJK},
    {0x030FC, 0x030FF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD},
    {0x03131, 0x0318E, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x031F0, 0x031FF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x03400, 0x04DBF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x04E00, 0x09FFF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x0A960, 0x0A97F, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x0AC00, 0x0D7FF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x0F900, 0x0FAFF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x0FE10, 0x0FE1F, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x0FE30, 0x0FE6F, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x0FF00, 0x0FF00, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_SEP},
    {0x0FF5F, 0x0FF60, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_SEP},
    {0x0FFA0, 0x0FFDC, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_SEP},
    {0x0FFDD, 0x0FFEF, BM25_CJK_CLASS_SEP, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD},
    {0x1AFF0, 0x1B16F, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
    {0x20000, 0x3FFFF, BM25_CJK_CLASS_CJK, BM25_CJK_CLASS_WORD, BM25_CJK_CLASS_WORD},
};

static void
test_ranges(void)
{
    int     i;
    int     ncjk = 0;
    int     nsep = 0;

    for (i = 0; i < (int) lengthof(st_ranges); i++)
    {
        st_class(st_ranges[i].lo, st_ranges[i].cls);
        st_class(st_ranges[i].hi, st_ranges[i].cls);
        st_class(st_ranges[i].lo - 1, st_ranges[i].below);
        st_class(st_ranges[i].hi + 1, st_ranges[i].above);
        if (st_ranges[i].cls == BM25_CJK_CLASS_CJK)
            ncjk++;
        else
            nsep++;
    }
    CHECK(ncjk == 20 && nsep == 21, "range count %d CJK + %d SEP, want 20 + 21", ncjk, nsep);
    /* Same count as the implementation's table, so a range added to one and not the
     * other cannot go unnoticed. */
    CHECK(lengthof(st_ranges) == lengthof(cjk_ranges), "table sizes differ");
}

/* ---- ASCII: letters and digits WORD, everything else SEP ---- */
static void
test_ascii(void)
{
    uint32  c;

    for (c = 1; c < 0x80; c++)
    {
        bool    alnum = (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') ||
            (c >= 'a' && c <= 'z');

        st_class(c, alnum ? BM25_CJK_CLASS_WORD : BM25_CJK_CLASS_SEP);
    }
    /* Latin-1: controls, signs and punctuation separate, letters do not. */
    st_class(0x85, BM25_CJK_CLASS_SEP);
    st_class(0xA0, BM25_CJK_CLASS_SEP);
    st_class(0xB2, BM25_CJK_CLASS_SEP);
    st_class(0xAA, BM25_CJK_CLASS_WORD);
    st_class(0xB5, BM25_CJK_CLASS_WORD);
    st_class(0xBA, BM25_CJK_CLASS_WORD);
    st_class(0xC0, BM25_CJK_CLASS_WORD);
    st_class(0xFF, BM25_CJK_CLASS_WORD);
    /* Bopomofo, enclosed and squared CJK forms, and the joiners are WORD. */
    st_class(0x3100, BM25_CJK_CLASS_WORD);
    st_class(0x312F, BM25_CJK_CLASS_WORD);
    st_class(0x31A0, BM25_CJK_CLASS_WORD);
    st_class(0x31BF, BM25_CJK_CLASS_WORD);
    st_class(0x3200, BM25_CJK_CLASS_WORD);
    st_class(0x33FF, BM25_CJK_CLASS_WORD);
    st_class(0x200C, BM25_CJK_CLASS_WORD);
    st_class(0x200D, BM25_CJK_CLASS_WORD);
    /* Outside Unicode altogether. */
    st_class(0x110000, BM25_CJK_CLASS_WORD);
}

/* ---- R4: the 94 fullwidth ASCII characters ---- */
static void
test_fullwidth(void)
{
    uint32  cp;
    int     n = 0;

    for (cp = 0xFF01; cp <= 0xFF5E; cp++)
    {
        unsigned char   b[4];
        int             len = st_encode(cp, b);
        BM25CjkUnit     u;
        int             r = st_unit(b, len, &u);
        uint32          want = cp - 0xFEE0;

        CHECK(bm25_cjk_fold(cp) == want, "fold(U+%04X) = U+%04X", (unsigned) cp,
              (unsigned) bm25_cjk_fold(cp));
        CHECK(r == 3 && u.src_len == 3 && u.folded_len == 1 &&
              (unsigned char) u.folded[0] == want && u.cp == want,
              "unit(U+%04X) did not fold to the single byte 0x%02X", (unsigned) cp,
              (unsigned) want);
        n++;
    }
    CHECK(n == 94, "%d fullwidth mappings, want 94", n);
    CHECK(bm25_cjk_fold(0xFF21) == 'A' && bm25_cjk_fold(0xFF10) == '0' &&
          bm25_cjk_fold(0xFF5E) == '~', "fullwidth spot checks");
    /* Both ends are exact: the neighbours are not folded. */
    CHECK(bm25_cjk_fold(0xFF00) == 0xFF00 && bm25_cjk_fold(0xFF5F) == 0xFF5F,
          "fold leaked past FF01-FF5E");
    /* No fold of the fullwidth currency signs or of halfwidth Hangul (R6). */
    CHECK(bm25_cjk_fold(0xFFE0) == 0xFFE0 && bm25_cjk_fold(0xFFE6) == 0xFFE6 &&
          bm25_cjk_fold(0xFFA1) == 0xFFA1, "a character R6 excludes was folded");
}

/* ---- R5: the 63 halfwidth mappings, from NFKC ---- */
static const uint32 st_halfwidth[][2] = {
    {0xFF61, 0x3002}, {0xFF62, 0x300C}, {0xFF63, 0x300D}, {0xFF64, 0x3001},
    {0xFF65, 0x30FB}, {0xFF66, 0x30F2}, {0xFF67, 0x30A1}, {0xFF68, 0x30A3},
    {0xFF69, 0x30A5}, {0xFF6A, 0x30A7}, {0xFF6B, 0x30A9}, {0xFF6C, 0x30E3},
    {0xFF6D, 0x30E5}, {0xFF6E, 0x30E7}, {0xFF6F, 0x30C3}, {0xFF70, 0x30FC},
    {0xFF71, 0x30A2}, {0xFF72, 0x30A4}, {0xFF73, 0x30A6}, {0xFF74, 0x30A8},
    {0xFF75, 0x30AA}, {0xFF76, 0x30AB}, {0xFF77, 0x30AD}, {0xFF78, 0x30AF},
    {0xFF79, 0x30B1}, {0xFF7A, 0x30B3}, {0xFF7B, 0x30B5}, {0xFF7C, 0x30B7},
    {0xFF7D, 0x30B9}, {0xFF7E, 0x30BB}, {0xFF7F, 0x30BD}, {0xFF80, 0x30BF},
    {0xFF81, 0x30C1}, {0xFF82, 0x30C4}, {0xFF83, 0x30C6}, {0xFF84, 0x30C8},
    {0xFF85, 0x30CA}, {0xFF86, 0x30CB}, {0xFF87, 0x30CC}, {0xFF88, 0x30CD},
    {0xFF89, 0x30CE}, {0xFF8A, 0x30CF}, {0xFF8B, 0x30D2}, {0xFF8C, 0x30D5},
    {0xFF8D, 0x30D8}, {0xFF8E, 0x30DB}, {0xFF8F, 0x30DE}, {0xFF90, 0x30DF},
    {0xFF91, 0x30E0}, {0xFF92, 0x30E1}, {0xFF93, 0x30E2}, {0xFF94, 0x30E4},
    {0xFF95, 0x30E6}, {0xFF96, 0x30E8}, {0xFF97, 0x30E9}, {0xFF98, 0x30EA},
    {0xFF99, 0x30EB}, {0xFF9A, 0x30EC}, {0xFF9B, 0x30ED}, {0xFF9C, 0x30EF},
    {0xFF9D, 0x30F3}, {0xFF9E, 0x3099}, {0xFF9F, 0x309A},
};

static void
test_halfwidth(void)
{
    int     i;

    CHECK(lengthof(st_halfwidth) == 63, "halfwidth table has %d rows",
          (int) lengthof(st_halfwidth));
    for (i = 0; i < (int) lengthof(st_halfwidth); i++)
    {
        uint32          from = st_halfwidth[i][0];
        uint32          to = st_halfwidth[i][1];
        unsigned char   b[4];
        unsigned char   want[4];
        int             len = st_encode(from, b);
        int             wlen = st_encode(to, want);
        BM25CjkUnit     u;
        int             r = st_unit(b, len, &u);

        CHECK(bm25_cjk_fold(from) == to, "fold(U+%04X) = U+%04X, want U+%04X",
              (unsigned) from, (unsigned) bm25_cjk_fold(from), (unsigned) to);
        CHECK(r == 3 && u.cp == to && u.folded_len == wlen &&
              memcmp(u.folded, want, wlen) == 0 && u.src_len == 3,
              "unit(U+%04X) folded bytes wrong", (unsigned) from);
    }
    CHECK(bm25_cjk_fold(0xFF60) == 0xFF60 && bm25_cjk_fold(0xFFA0) == 0xFFA0,
          "fold leaked past FF61-FF9F");
}

/* ---- R5: the 28 compositions, from NFKC; every other letter+mark pair stays two ---- */
static const uint32 st_compose[][3] = {
    {0xFF66, 0xFF9E, 0x30FA},   /* KATAKANA LETTER VO */
    {0xFF73, 0xFF9E, 0x30F4},   /* KATAKANA LETTER VU */
    {0xFF76, 0xFF9E, 0x30AC},   /* KATAKANA LETTER GA */
    {0xFF77, 0xFF9E, 0x30AE},   /* KATAKANA LETTER GI */
    {0xFF78, 0xFF9E, 0x30B0},   /* KATAKANA LETTER GU */
    {0xFF79, 0xFF9E, 0x30B2},   /* KATAKANA LETTER GE */
    {0xFF7A, 0xFF9E, 0x30B4},   /* KATAKANA LETTER GO */
    {0xFF7B, 0xFF9E, 0x30B6},   /* KATAKANA LETTER ZA */
    {0xFF7C, 0xFF9E, 0x30B8},   /* KATAKANA LETTER ZI */
    {0xFF7D, 0xFF9E, 0x30BA},   /* KATAKANA LETTER ZU */
    {0xFF7E, 0xFF9E, 0x30BC},   /* KATAKANA LETTER ZE */
    {0xFF7F, 0xFF9E, 0x30BE},   /* KATAKANA LETTER ZO */
    {0xFF80, 0xFF9E, 0x30C0},   /* KATAKANA LETTER DA */
    {0xFF81, 0xFF9E, 0x30C2},   /* KATAKANA LETTER DI */
    {0xFF82, 0xFF9E, 0x30C5},   /* KATAKANA LETTER DU */
    {0xFF83, 0xFF9E, 0x30C7},   /* KATAKANA LETTER DE */
    {0xFF84, 0xFF9E, 0x30C9},   /* KATAKANA LETTER DO */
    {0xFF8A, 0xFF9E, 0x30D0},   /* KATAKANA LETTER BA */
    {0xFF8A, 0xFF9F, 0x30D1},   /* KATAKANA LETTER PA */
    {0xFF8B, 0xFF9E, 0x30D3},   /* KATAKANA LETTER BI */
    {0xFF8B, 0xFF9F, 0x30D4},   /* KATAKANA LETTER PI */
    {0xFF8C, 0xFF9E, 0x30D6},   /* KATAKANA LETTER BU */
    {0xFF8C, 0xFF9F, 0x30D7},   /* KATAKANA LETTER PU */
    {0xFF8D, 0xFF9E, 0x30D9},   /* KATAKANA LETTER BE */
    {0xFF8D, 0xFF9F, 0x30DA},   /* KATAKANA LETTER PE */
    {0xFF8E, 0xFF9E, 0x30DC},   /* KATAKANA LETTER BO */
    {0xFF8E, 0xFF9F, 0x30DD},   /* KATAKANA LETTER PO */
    {0xFF9C, 0xFF9E, 0x30F7},   /* KATAKANA LETTER VA */
};

static void
test_compose(void)
{
    uint32  letter;
    int     mk;
    int     composed = 0;

    CHECK(lengthof(st_compose) == 28, "composition table has %d rows",
          (int) lengthof(st_compose));
    for (letter = 0xFF66; letter <= 0xFF9D; letter++)
        for (mk = 0; mk < 2; mk++)
        {
            uint32          mark = mk ? 0xFF9F : 0xFF9E;
            uint32          want = 0;
            unsigned char   b[8];
            unsigned char   wb[4];
            int             len;
            int             wlen;
            int             r;
            int             i;
            BM25CjkUnit     u;

            for (i = 0; i < (int) lengthof(st_compose); i++)
                if (st_compose[i][0] == letter && st_compose[i][1] == mark)
                    want = st_compose[i][2];
            len = st_encode(letter, b);
            len += st_encode(mark, b + len);
            r = st_unit(b, len, &u);
            if (want != 0)
            {
                wlen = st_encode(want, wb);
                CHECK(r == 6 && u.src_len == 6 && u.cp == want && u.folded_len == wlen &&
                      memcmp(u.folded, wb, wlen) == 0 && u.cls == BM25_CJK_CLASS_CJK,
                      "U+%04X U+%04X should compose to U+%04X (got %d bytes, U+%04X)",
                      (unsigned) letter, (unsigned) mark, (unsigned) want, r,
                      (unsigned) u.cp);
                composed++;
            }
            else
            {
                /* Two units: the folded letter, then the mark folded alone. */
                BM25CjkUnit     u2;
                int             r2 = bm25_cjk_next_unit((const char *) b, len, 3, &u2);

                CHECK(r == 3 && u.cp == bm25_cjk_fold(letter) &&
                      r2 == 3 && u2.cp == (mk ? 0x309A : 0x3099) &&
                      u2.cls == BM25_CJK_CLASS_CJK,
                      "U+%04X U+%04X should stay two characters", (unsigned) letter,
                      (unsigned) mark);
            }
        }
    CHECK(composed == 28, "%d pairs composed, want 28", composed);
}

/* ---- every code point, against a reference built from the restated tables ---- */
static BM25CjkClass
st_reference_class(uint32 cp)
{
    int     i;

    if (cp >= 0xFF01 && cp <= 0xFF5E)
        cp -= 0xFEE0;
    else
        for (i = 0; i < (int) lengthof(st_halfwidth); i++)
            if (st_halfwidth[i][0] == cp)
            {
                cp = st_halfwidth[i][1];
                break;
            }
    if (cp < 0x80)
        return ((cp >= '0' && cp <= '9') || (cp >= 'A' && cp <= 'Z') ||
                (cp >= 'a' && cp <= 'z')) ? BM25_CJK_CLASS_WORD : BM25_CJK_CLASS_SEP;
    for (i = 0; i < (int) lengthof(st_ranges); i++)
        if (cp >= st_ranges[i].lo && cp <= st_ranges[i].hi)
            return st_ranges[i].cls;
    return BM25_CJK_CLASS_WORD;
}

/* Boundaries alone leave a range's interior unchecked; this covers it, and every code
 * point between ranges, for the whole Unicode space plus one past it. */
static void
test_exhaustive(void)
{
    uint32  cp;
    int     bad = 0;

    for (cp = 1; cp <= 0x110000; cp++)
        if (bm25_cjk_classify(cp) != st_reference_class(cp))
        {
            if (bad++ < 10)
                CHECK(false, "classify(U+%04X) = %d, reference says %d", (unsigned) cp,
                      (int) bm25_cjk_classify(cp), (int) st_reference_class(cp));
        }
    CHECK(bad == 0, "%d code points disagree with the reference", bad);
}

/* ---- run segmentation with spans ---- */
typedef struct
{
    int             run_start;
    BM25CjkClass    cls;
    int             src_off;
    int             src_len;
    const char     *folded;
    int             folded_len;
} StUnit;

typedef struct
{
    const char     *bytes;
    int             nbytes;     /* bytes present in the literal */
    int             textlen;    /* the length handed to the segmenter */
    int             trunc_off;  /* -1, or where the cut character starts */
    int             nunits;
    StUnit          units[14];
} StCase;

static const StCase st_cases[] = {
    /* ASCII, CJK, ASCII: a class change is a run boundary */
    {"ab\xE4\xB8\xAD\xE6\x96\x87" "cd", 10, 10, -1, 6,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 1, "a", 1},
        {0, BM25_CJK_CLASS_WORD, 1, 1, "b", 1},
        {1, BM25_CJK_CLASS_CJK, 2, 3, "\xE4\xB8\xAD", 3},
        {0, BM25_CJK_CLASS_CJK, 5, 3, "\xE6\x96\x87", 3},
        {1, BM25_CJK_CLASS_WORD, 8, 1, "c", 1},
        {0, BM25_CJK_CLASS_WORD, 9, 1, "d", 1},
     }},
    /* fullwidth ASCII folds into a WORD run (R4) */
    {"\xEF\xBC\xB0\xEF\xBD\x8F\xEF\xBD\x93\xEF\xBD\x94\xEF\xBD\x87\xEF\xBD\x92"
     "\xEF\xBD\x85\xEF\xBC\xB3\xEF\xBC\xB1\xEF\xBC\xAC\xE3\x81\xAF\xE4\xBE\xBF"
     "\xE5\x88\xA9",
     39, 39, -1, 13,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 3, "P", 1},
        {0, BM25_CJK_CLASS_WORD, 3, 3, "o", 1},
        {0, BM25_CJK_CLASS_WORD, 6, 3, "s", 1},
        {0, BM25_CJK_CLASS_WORD, 9, 3, "t", 1},
        {0, BM25_CJK_CLASS_WORD, 12, 3, "g", 1},
        {0, BM25_CJK_CLASS_WORD, 15, 3, "r", 1},
        {0, BM25_CJK_CLASS_WORD, 18, 3, "e", 1},
        {0, BM25_CJK_CLASS_WORD, 21, 3, "S", 1},
        {0, BM25_CJK_CLASS_WORD, 24, 3, "Q", 1},
        {0, BM25_CJK_CLASS_WORD, 27, 3, "L", 1},
        {1, BM25_CJK_CLASS_CJK, 30, 3, "\xE3\x81\xAF", 3},
        {0, BM25_CJK_CLASS_CJK, 33, 3, "\xE4\xBE\xBF", 3},
        {0, BM25_CJK_CLASS_CJK, 36, 3, "\xE5\x88\xA9", 3},
     }},
    /* halfwidth katakana with composition; spans cover both characters (R5) */
    {"\xEF\xBD\xB6\xEF\xBE\x9E\xEF\xBD\xB2\xEF\xBE\x84\xEF\xBE\x9E", 15, 15, -1, 3,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 6, "\xE3\x82\xAC", 3},
        {0, BM25_CJK_CLASS_CJK, 6, 3, "\xE3\x82\xA4", 3},
        {0, BM25_CJK_CLASS_CJK, 9, 6, "\xE3\x83\x89", 3},
     }},
    /* halfwidth ideographic full stop is a separator (FF61) */
    {"\xEF\xBD\xB1\xEF\xBD\xB2\xEF\xBD\xB3\xEF\xBD\xA1\xEF\xBD\xB4\xEF\xBD\xB5", 18, 18, -1, 5,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE3\x82\xA2", 3},
        {0, BM25_CJK_CLASS_CJK, 3, 3, "\xE3\x82\xA4", 3},
        {0, BM25_CJK_CLASS_CJK, 6, 3, "\xE3\x82\xA6", 3},
        {1, BM25_CJK_CLASS_CJK, 12, 3, "\xE3\x82\xA8", 3},
        {0, BM25_CJK_CLASS_CJK, 15, 3, "\xE3\x82\xAA", 3},
     }},
    /* ideographic comma separates two CJK runs */
    {"\xE6\x9D\xB1\xE4\xBA\xAC\xE3\x80\x81\xE4\xBA\xAC\xE9\x83\xBD", 15, 15, -1, 4,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE6\x9D\xB1", 3},
        {0, BM25_CJK_CLASS_CJK, 3, 3, "\xE4\xBA\xAC", 3},
        {1, BM25_CJK_CLASS_CJK, 9, 3, "\xE4\xBA\xAC", 3},
        {0, BM25_CJK_CLASS_CJK, 12, 3, "\xE9\x83\xBD", 3},
     }},
    /* ideographic space separates two WORD runs */
    {"hello\xE3\x80\x80world", 13, 13, -1, 10,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 1, "h", 1},
        {0, BM25_CJK_CLASS_WORD, 1, 1, "e", 1},
        {0, BM25_CJK_CLASS_WORD, 2, 1, "l", 1},
        {0, BM25_CJK_CLASS_WORD, 3, 1, "l", 1},
        {0, BM25_CJK_CLASS_WORD, 4, 1, "o", 1},
        {1, BM25_CJK_CLASS_WORD, 8, 1, "w", 1},
        {0, BM25_CJK_CLASS_WORD, 9, 1, "o", 1},
        {0, BM25_CJK_CLASS_WORD, 10, 1, "r", 1},
        {0, BM25_CJK_CLASS_WORD, 11, 1, "l", 1},
        {0, BM25_CJK_CLASS_WORD, 12, 1, "d", 1},
     }},
    /* digit between ideographs is its own WORD run */
    {"\xE7\xAC\xAC" "3\xE5\x9B\x9E", 7, 7, -1, 3,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE7\xAC\xAC", 3},
        {1, BM25_CJK_CLASS_WORD, 3, 1, "3", 1},
        {1, BM25_CJK_CLASS_CJK, 4, 3, "\xE5\x9B\x9E", 3},
     }},
    /* general punctuation separates inside non-CJK text */
    {"\xE2\x80\x9Cquoted\xE2\x80\x9D word\xE2\x80\x94" "dash", 24, 24, -1, 14,
     {
        {1, BM25_CJK_CLASS_WORD, 3, 1, "q", 1},
        {0, BM25_CJK_CLASS_WORD, 4, 1, "u", 1},
        {0, BM25_CJK_CLASS_WORD, 5, 1, "o", 1},
        {0, BM25_CJK_CLASS_WORD, 6, 1, "t", 1},
        {0, BM25_CJK_CLASS_WORD, 7, 1, "e", 1},
        {0, BM25_CJK_CLASS_WORD, 8, 1, "d", 1},
        {1, BM25_CJK_CLASS_WORD, 13, 1, "w", 1},
        {0, BM25_CJK_CLASS_WORD, 14, 1, "o", 1},
        {0, BM25_CJK_CLASS_WORD, 15, 1, "r", 1},
        {0, BM25_CJK_CLASS_WORD, 16, 1, "d", 1},
        {1, BM25_CJK_CLASS_WORD, 20, 1, "d", 1},
        {0, BM25_CJK_CLASS_WORD, 21, 1, "a", 1},
        {0, BM25_CJK_CLASS_WORD, 22, 1, "s", 1},
        {0, BM25_CJK_CLASS_WORD, 23, 1, "h", 1},
     }},
    /* plane 2 ideographs are CJK, four bytes each */
    {"\xF0\xA0\x80\x80\xF0\xA0\x80\x81", 8, 8, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 4, "\xF0\xA0\x80\x80", 4},
        {0, BM25_CJK_CLASS_CJK, 4, 4, "\xF0\xA0\x80\x81", 4},
     }},
    /* a mark with no precomposed form stays a separate CJK unit */
    {"\xEF\xBD\xB1\xEF\xBE\x9E\xEF\xBD\xB0\xEF\xBE\x9F", 12, 12, -1, 4,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE3\x82\xA2", 3},
        {0, BM25_CJK_CLASS_CJK, 3, 3, "\xE3\x82\x99", 3},
        {0, BM25_CJK_CLASS_CJK, 6, 3, "\xE3\x83\xBC", 3},
        {0, BM25_CJK_CLASS_CJK, 9, 3, "\xE3\x82\x9A", 3},
     }},
    /* a fullwidth base does not compose with a halfwidth mark */
    {"\xE3\x82\xAB\xEF\xBE\x9E", 6, 6, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE3\x82\xAB", 3},
        {0, BM25_CJK_CLASS_CJK, 3, 3, "\xE3\x82\x99", 3},
     }},
    /* Latin-1 punctuation separates; a Latin-1 letter does not */
    {"\xC2\xAB" "a\xC2\xBB\xC2\xB7" "b\xC3\xA9", 10, 10, -1, 3,
     {
        {1, BM25_CJK_CLASS_WORD, 2, 1, "a", 1},
        {1, BM25_CJK_CLASS_WORD, 7, 1, "b", 1},
        {0, BM25_CJK_CLASS_WORD, 8, 2, "\xC3\xA9", 2},
     }},
    /* so it absorbs a selector: the copyright sign with its emoji presentation */
    {"a\xC2\xA9\xEF\xB8\x8F" "b", 7, 7, -1, 2,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 1, "a", 1},
        {1, BM25_CJK_CLASS_WORD, 6, 1, "b", 1},
     }},
    /* joiners are WORD, zero width space separates */
    {"a\xE2\x80\x8D" "b\xE2\x80\x8B" "c", 9, 9, -1, 4,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 1, "a", 1},
        {0, BM25_CJK_CLASS_WORD, 1, 3, "\xE2\x80\x8D", 3},
        {0, BM25_CJK_CLASS_WORD, 4, 1, "b", 1},
        {1, BM25_CJK_CLASS_WORD, 8, 1, "c", 1},
     }},
    /* fullwidth digits fold, fullwidth yen separates (R4, R6) */
    {"\xEF\xBC\x91\xEF\xBC\x92\xEF\xBC\x93 \xEF\xBF\xA5" "1000", 17, 17, -1, 7,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 3, "1", 1},
        {0, BM25_CJK_CLASS_WORD, 3, 3, "2", 1},
        {0, BM25_CJK_CLASS_WORD, 6, 3, "3", 1},
        {1, BM25_CJK_CLASS_WORD, 13, 1, "1", 1},
        {0, BM25_CJK_CLASS_WORD, 14, 1, "0", 1},
        {0, BM25_CJK_CLASS_WORD, 15, 1, "0", 1},
        {0, BM25_CJK_CLASS_WORD, 16, 1, "0", 1},
     }},
    /* a selector after a CJK character is in its span and not in its bytes; the run goes on */
    {"\xE8\x91\x9B\xF3\xA0\x84\x80\xE9\xA3\xBE\xEF\xB8\x80\xE5\x8C\xBA", 16, 16, -1, 3,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 7, "\xE8\x91\x9B", 3},
        {0, BM25_CJK_CLASS_CJK, 7, 6, "\xE9\xA3\xBE", 3},
        {0, BM25_CJK_CLASS_CJK, 13, 3, "\xE5\x8C\xBA", 3},
     }},
    /* several selectors in a row, from both ranges, the last one ending the text */
    {"\xE8\x91\x9B\xF3\xA0\x84\x80\xEF\xB8\x8F\xF3\xA0\x87\xAF", 14, 14, -1, 1,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 14, "\xE8\x91\x9B", 3},
     }},
    /* four in a row, the cap: all absorbed and the run goes on */
    {"\xE8\x91\x9B\xF3\xA0\x84\x80\xF3\xA0\x84\x80\xF3\xA0\x84\x80\xF3\xA0\x84\x80"
     "\xE9\xA3\xBE", 22, 22, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 19, "\xE8\x91\x9B", 3},
        {0, BM25_CJK_CLASS_CJK, 19, 3, "\xE9\xA3\xBE", 3},
     }},
    /* one past it: the fifth and sixth are a WORD run */
    {"\xE8\x91\x9B\xEF\xB8\x80\xEF\xB8\x80\xEF\xB8\x80\xEF\xB8\x80\xEF\xB8\x80\xEF\xB8\x81"
     "\xE9\xA3\xBE", 24, 24, -1, 4,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 15, "\xE8\x91\x9B", 3},
        {1, BM25_CJK_CLASS_WORD, 15, 3, "\xEF\xB8\x80", 3},
        {0, BM25_CJK_CLASS_WORD, 18, 3, "\xEF\xB8\x81", 3},
        {1, BM25_CJK_CLASS_CJK, 21, 3, "\xE9\xA3\xBE", 3},
     }},
    /* one past it after a separator */
    {"\xE3\x80\x81\xEF\xB8\x80\xEF\xB8\x80\xEF\xB8\x80\xEF\xB8\x80\xEF\xB8\x80", 18, 18, -1, 1,
     {
        {1, BM25_CJK_CLASS_WORD, 15, 3, "\xEF\xB8\x80", 3},
     }},
    /* a composed pair has a cap on each side of the mark: 38 bytes, the longest valid unit */
    {"\xEF\xBD\xB6\xF3\xA0\x84\x80\xF3\xA0\x84\x80\xF3\xA0\x84\x80\xF3\xA0\x84\x80"
     "\xEF\xBE\x9E\xF3\xA0\x84\x80\xF3\xA0\x84\x80\xF3\xA0\x84\x80\xF3\xA0\x84\x80"
     "\xF3\xA0\x84\x80", 42, 42, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 38, "\xE3\x82\xAC", 3},
        {1, BM25_CJK_CLASS_WORD, 38, 4, "\xF3\xA0\x84\x80", 4},
     }},
    /* after a separator: CJK, folded fullwidth and ASCII */
    {"\xE4\xBA\xAC\xE3\x80\x81\xEF\xB8\x81\xE9\x83\xBD\xEF\xBC\x81\xEF\xB8\x80" "a "
     "\xEF\xB8\x8F" "b", 24, 24, -1, 4,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE4\xBA\xAC", 3},
        {1, BM25_CJK_CLASS_CJK, 9, 3, "\xE9\x83\xBD", 3},
        {1, BM25_CJK_CLASS_WORD, 18, 1, "a", 1},
        {1, BM25_CJK_CLASS_WORD, 23, 1, "b", 1},
     }},
    /* after a WORD character (an emoji, a letter, a folded letter) it is a WORD unit */
    {"\xE2\x98\xBA\xEF\xB8\x8F" "a\xEF\xB8\x80\xEF\xBC\xA1\xF3\xA0\x84\x80", 17, 17, -1, 6,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 3, "\xE2\x98\xBA", 3},
        {0, BM25_CJK_CLASS_WORD, 3, 3, "\xEF\xB8\x8F", 3},
        {0, BM25_CJK_CLASS_WORD, 6, 1, "a", 1},
        {0, BM25_CJK_CLASS_WORD, 7, 3, "\xEF\xB8\x80", 3},
        {0, BM25_CJK_CLASS_WORD, 10, 3, "A", 1},
        {0, BM25_CJK_CLASS_WORD, 13, 4, "\xF3\xA0\x84\x80", 4},
     }},
    /* with nothing before it, likewise */
    {"\xF3\xA0\x84\x80\xE8\x91\x9B", 7, 7, -1, 2,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 4, "\xF3\xA0\x84\x80", 4},
        {1, BM25_CJK_CLASS_CJK, 4, 3, "\xE8\x91\x9B", 3},
     }},
    /* selectors on both sides of a mark: the pair still composes */
    {"\xEF\xBD\xB6\xEF\xB8\x80\xEF\xBE\x9E\xF3\xA0\x84\x80\xEF\xBD\xB2", 16, 16, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 13, "\xE3\x82\xAC", 3},
        {0, BM25_CJK_CLASS_CJK, 13, 3, "\xE3\x82\xA4", 3},
     }},
    /* and where no composed form exists the mark is its own unit, as without one */
    {"\xEF\xBD\xB1\xEF\xB8\x80\xEF\xBE\x9E", 9, 9, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 6, "\xE3\x82\xA2", 3},
        {0, BM25_CJK_CLASS_CJK, 6, 3, "\xE3\x82\x99", 3},
     }},
    /* selector cut short: not absorbed, then reported */
    {"\xE8\x91\x9B\xF3\xA0\x84\x80", 7, 6, 3, 1,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE8\x91\x9B", 3},
     }},
    /* mark cut short after a selector: same, with the selector kept in the span */
    {"\xEF\xBD\xB6\xEF\xB8\x80\xEF\xBE\x9E", 9, 8, 6, 1,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 6, "\xE3\x82\xAB", 3},
     }},
    /* iteration mark is CJK */
    {"\xE4\xBA\xBA\xE3\x80\x85", 6, 6, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE4\xBA\xBA", 3},
        {0, BM25_CJK_CLASS_CJK, 3, 3, "\xE3\x80\x85", 3},
     }},
    /* halfwidth Hangul is CJK and not folded */
    {"\xEF\xBE\xA1\xEF\xBE\xA4", 6, 6, -1, 2,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xEF\xBE\xA1", 3},
        {0, BM25_CJK_CLASS_CJK, 3, 3, "\xEF\xBE\xA4", 3},
     }},
    /* a stray byte is a one-byte unit, classed by its value: U+0080, then U+00B5 */
    {"a\x80" "b\xB5", 4, 4, -1, 3,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 1, "a", 1},
        {1, BM25_CJK_CLASS_WORD, 2, 1, "b", 1},
        {0, BM25_CJK_CLASS_WORD, 3, 1, "\xB5", 1},
     }},
    /* empty input */
    {"", 0, 0, -1, 0,
     {
        {0, BM25_CJK_CLASS_SEP, 0, 0, "", 0},
     }},
    /* cut mid-character: reported, not decoded */
    {"ab\xE4\xB8\xAD", 5, 4, 2, 2,
     {
        {1, BM25_CJK_CLASS_WORD, 0, 1, "a", 1},
        {0, BM25_CJK_CLASS_WORD, 1, 1, "b", 1},
     }},
    /* mark cut short: letter left uncomposed, then reported */
    {"\xEF\xBD\xB6\xEF\xBE\x9E", 6, 5, 3, 1,
     {
        {1, BM25_CJK_CLASS_CJK, 0, 3, "\xE3\x82\xAB", 3},
     }},
    /* four-byte character cut to one byte */
    {"\xF0\xA0\x80\x80", 4, 1, 0, 0,
     {
        {0, BM25_CJK_CLASS_SEP, 0, 0, "", 0},
     }},
};

/*
 * Segment one case from a buffer of the given size. The first pass keeps every byte of
 * the literal, so a decoder that read past textlen would decode the cut character and
 * fail the unit count; the second holds exactly textlen bytes on the heap, which is
 * where a sanitizer build sees the read itself.
 */
static void
st_segment(int k, const StCase *c, int bufsize)
{
    char       *buf = malloc(bufsize > 0 ? (size_t) bufsize : 1);
    BM25CjkSeg  seg;
    BM25CjkUnit u;
    bool        rs;
    int         i = 0;

    if (buf == NULL)
    {
        fprintf(stderr, "out of memory\n");
        exit(2);
    }
    memcpy(buf, c->bytes, bufsize);
    bm25_cjk_seg_init(&seg, buf, c->textlen);
    while (bm25_cjk_seg_next(&seg, &u, &rs))
    {
        const StUnit *w;

        if (i >= c->nunits)
        {
            CHECK(false, "case %d: unexpected unit at offset %d", k, u.src_off);
            break;
        }
        w = &c->units[i];
        CHECK((rs ? 1 : 0) == w->run_start && u.cls == w->cls && u.src_off == w->src_off &&
              u.src_len == w->src_len && u.folded_len == w->folded_len &&
              memcmp(u.folded, w->folded, w->folded_len) == 0,
              "case %d unit %d: got start %d class %d span %d+%d, want start %d class %d "
              "span %d+%d", k, i, rs ? 1 : 0, (int) u.cls, u.src_off, u.src_len,
              w->run_start, (int) w->cls, w->src_off, w->src_len);
        i++;
    }
    CHECK(i == c->nunits, "case %d: %d units, want %d", k, i, c->nunits);
    CHECK(seg.truncated == (c->trunc_off >= 0), "case %d: truncated = %d", k,
          (int) seg.truncated);
    if (c->trunc_off >= 0)
        CHECK(seg.off == c->trunc_off, "case %d: cut reported at %d, want %d", k, seg.off,
              c->trunc_off);
    /* Once finished, it stays finished. */
    CHECK(!bm25_cjk_seg_next(&seg, &u, &rs), "case %d: segmenter restarted", k);
    free(buf);
}

static void
test_segment(void)
{
    int     k;

    for (k = 0; k < (int) lengthof(st_cases); k++)
    {
        st_segment(k, &st_cases[k], st_cases[k].nbytes);
        st_segment(k, &st_cases[k], st_cases[k].textlen);
    }
}

/* ---- which characters a CJK base absorbs: the two selector ranges, nothing else ---- */
static void
test_selectors(void)
{
    uint32  cp;
    int     bad = 0;

    for (cp = 1; cp <= 0x10FFFF; cp++)
    {
        unsigned char   b[7] = {0xE8, 0x91, 0x9B};
        int             len = 3 + st_encode(cp, b + 3);
        bool            want = (cp >= 0xFE00 && cp <= 0xFE0F) ||
            (cp >= 0xE0100 && cp <= 0xE01EF);
        BM25CjkUnit     u;
        int             n = bm25_cjk_next_unit((const char *) b, len, 0, &u);

        if (n != (want ? len : 3) || u.cp != 0x845B || u.folded_len != 3)
            bad++;
    }
    CHECK(bad == 0, "%d code points absorbed or left wrongly after a CJK base", bad);
}

/* ---- the unit primitive's own bounds ---- */
static void
test_unit_bounds(void)
{
    /* A halfwidth letter followed by a three-byte lead with only two bytes left: the
     * look-ahead must decline, and the letter comes back alone. */
    static const unsigned char cut[] = {0xEF, 0xBD, 0xB6, 0xEF, 0xBE};
    BM25CjkUnit u;

    CHECK(st_unit(cut, 5, &u) == 3 && u.cp == 0x30AB && u.src_len == 3,
          "composition look-ahead read a cut mark");
    CHECK(bm25_cjk_next_unit((const char *) cut, 5, 3, &u) == -1,
          "cut mark not reported");
    /* Every possible lead byte with nothing after it: a one-byte unit or a report. */
    {
        int     b;

        for (b = 0; b < 256; b++)
        {
            unsigned char   one = (unsigned char) b;
            int             r = st_unit(&one, 1, &u);
            bool            single = (b < 0x80) || (b >= 0x80 && b < 0xC0) || b >= 0xF8;

            CHECK(single ? (r == 1 && u.src_len == 1) : r == -1,
                  "lead byte 0x%02X alone: %d", b, r);
        }
    }
}

/* ---- the fingerprint probe ---- */
static void
test_probe(void)
{
    /* The value a revision-3 binary stamps into every 'cjk' index (component 8). Any
     * change to the fold, the classifier, cjk_ranges[] or the selector cap moves it, and
     * that is a BM25_CJK_REVISION bump: re-pin this literal in the same change, with the
     * bump.
     * A move without a bump would leave existing 'cjk' indexes refused by the
     * fingerprint gate with no recorded reason. */
    CHECK(bm25_cjk_probe(3) == 1109603689u, "probe for revision 3 is %u, pinned 1109603689",
          bm25_cjk_probe(3));
    CHECK(bm25_cjk_probe(2) != bm25_cjk_probe(3), "the revision does not reach the probe");
}

int
main(void)
{
    test_ranges();
    test_ascii();
    test_fullwidth();
    test_halfwidth();
    test_compose();
    test_exhaustive();
    test_segment();
    test_selectors();
    test_unit_bounds();
    test_probe();
    printf("bm25_cjk selftest: %d checks, %d failures\n", st_checks, st_failures);
    return st_failures == 0 ? 0 : 1;
}
#endif                          /* BM25_CJK_SELFTEST */
