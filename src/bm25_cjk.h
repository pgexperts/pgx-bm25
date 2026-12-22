/* bm25_cjk.h -- interface of bm25_cjk.c, the character layer of tokenizer = 'cjk'.
 *
 * Role in the system: declares the width fold, the script classifier and the run
 * segmenter that turn UTF-8 text into classified, folded units with source spans.
 * Bigram assembly, positions, the term cap and interrupt checks belong to the caller;
 * this layer only says what each character is and where runs begin. The 'standard'
 * tokenizer also calls bm25_cjk_classify in a UTF-8 database, for the separator answer
 * alone (bm25_next_char, #375, ADR 0130).
 *
 * Like every header in src/, this assumes its includer has already included
 * postgres.h (c.h's uint32 and bool). bm25_cjk.c itself reads no PostgreSQL state, which
 * is what lets it build standalone under -DBM25_CJK_SELFTEST.
 */
#ifndef BM25_CJK_H
#define BM25_CJK_H

/* The three classes a folded character can have. SEP characters end runs and are
 * dropped; WORD runs go through the dictionary pipeline as under 'standard'; CJK runs
 * are emitted as overlapping bigrams. The numeric values feed nothing on disk. */
typedef enum BM25CjkClass
{
    BM25_CJK_CLASS_SEP = 0,
    BM25_CJK_CLASS_WORD = 1,
    BM25_CJK_CLASS_CJK = 2
} BM25CjkClass;

/* One folded character is one code point, so at most four UTF-8 bytes. */
#define BM25_CJK_MAX_FOLDED 4

/* Most variation selectors absorbed after one character. Unicode defines at most one per
 * character; the cap is what keeps a unit, and so a snippet's highlighted hit, short
 * whatever the document holds. It decides terms: changing it is a BM25_CJK_REVISION bump. */
#define BM25_CJK_MAX_SELECTORS 4

/*
 * One unit: a single source character after the width fold, or a halfwidth katakana
 * letter and the voiced or semi-voiced mark that composed with it; a CJK or SEP unit
 * also covers the variation selectors that follow it, up to BM25_CJK_MAX_SELECTORS after
 * the letter and as many after the mark. src_off/src_len always describe ORIGINAL bytes,
 * so they include the mark and the selectors. folded[] holds the folded character's UTF-8
 * bytes, not NUL-terminated and without any selector. A unit no fold touched carries the
 * character's source bytes unchanged in folded[], so the WORD path hands the dictionary
 * exactly what 'standard' would.
 */
typedef struct BM25CjkUnit
{
    uint32          cp;             /* folded code point */
    BM25CjkClass    cls;
    int             src_off;        /* offset of the first original byte */
    int             src_len;        /* original bytes: 1..38, or up to 40 if malformed */
    int             folded_len;     /* 1..BM25_CJK_MAX_FOLDED */
    char            folded[BM25_CJK_MAX_FOLDED];
} BM25CjkUnit;

/*
 * Segmenter state over one text value. Callers treat it as opaque apart from two
 * fields read after bm25_cjk_seg_next returns false: truncated, and off, which is
 * then the offset of the character whose encoded length overran textlen (what the
 * caller reports, as bm25_mblen_bounded does).
 */
typedef struct BM25CjkSeg
{
    const char     *text;
    int             textlen;
    int             off;            /* next byte to decode */
    int             prev_end;       /* end of the last unit returned; -1 before the first */
    BM25CjkClass    prev_cls;       /* class of the last unit returned */
    bool            truncated;
} BM25CjkSeg;

extern uint32 bm25_cjk_fold(uint32 cp);
extern BM25CjkClass bm25_cjk_classify(uint32 cp);
extern int bm25_cjk_next_unit(const char *text, int textlen, int off, BM25CjkUnit *u);
extern void bm25_cjk_seg_init(BM25CjkSeg *seg, const char *text, int textlen);
extern bool bm25_cjk_seg_next(BM25CjkSeg *seg, BM25CjkUnit *u, bool *run_start);

/* Fingerprint component 8 (tokenizer != 'standard'): FNV-1a over LE32(revision) and the
 * fold-and-classify output for a fixed probe list. A pure function of this file and
 * the revision passed (BM25_CJK_REVISION), so callers may cache it for the backend's
 * life. */
extern uint32 bm25_cjk_probe(uint32 revision);

#endif                          /* BM25_CJK_H */
