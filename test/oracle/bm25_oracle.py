#!/usr/bin/env python3
"""Reference BM25 (Lucene variant) for cross-checking bm25_native.

Reads JSON {"docs": ["text", ...], "queries": ["q", ...], "k1":1.2, "b":0.75,
"tokenizer": "standard" | "cjk"} on stdin; writes JSON
{"q": [[ [docidx, score], ... ], ...]} ranked desc by score, ties broken by
ascending document index (matching the C side's heap TID order when rows are
inserted in id order with no updates).

Tokenization, "standard" (the default): lowercase then keep ASCII alnum runs,
mirroring the C bm25_tokenize. t/001_oracle.pl feeds it text the index's own
analyzer already produced, so it only has to split on spaces.

Tokenization, "cjk": an INDEPENDENT restatement of the 'cjk' tokenizer as the
design (docs/superpowers/specs/2026-12-17-cjk-bigram-tokenizer-design.md,
sections 1.2-1.4) specifies it, plus ADR 0130's rules for variation selectors and
U+0080-U+00FF, for t/040_cjk_oracle.pl. Nothing is imported or transcribed from
src/bm25_cjk.c: the classification ranges are copied from the design's tables, and
the letters of U+0080-U+00FF, the halfwidth fold and the kana compositions come from
Python's own Unicode data. A WORD run is lowercased ASCII and NOT
stemmed, so the corpora that use it must hold only words the english stemmer
leaves intact and no stopwords.

BM25 formula: Lucene "+1" IDF, k1=1.2, b=0.75 by default.
  idf   = ln(1 + (N - df + 0.5) / (df + 0.5))
  score = sum_t idf_t * tf*(k1+1) / (tf + k1*(1 - b + b*dl/avgdl))
dl is the document's token count, which equals the index's max(position)+1 for
both tokenizers on these corpora (one token per position, no stopwords).
"""
import sys
import json
import math
import re
import unicodedata


def tokenize(s):
    """Lowercase then extract ASCII alphanumeric runs, matching bm25_tokenize.c."""
    return re.findall(r"[a-z0-9]+", s.lower())


# ---------------------------------------------------------------- 'cjk'
# Design R7: CJK-class code point ranges.
CJK_RANGES = [
    (0x1100, 0x11FF), (0x2E80, 0x2FDF), (0x3005, 0x3007), (0x3021, 0x3029),
    (0x3038, 0x303C), (0x3031, 0x3035), (0x3041, 0x3096), (0x3099, 0x309F),
    (0x30A1, 0x30FA), (0x30FC, 0x30FF), (0x3131, 0x318E), (0x31F0, 0x31FF),
    (0x3400, 0x4DBF), (0x4E00, 0x9FFF), (0xA960, 0xA97F), (0xAC00, 0xD7FF),
    (0xF900, 0xFAFF), (0xFFA0, 0xFFDC), (0x1AFF0, 0x1B16F), (0x20000, 0x3FFFF),
]
# Design R8: non-ASCII separator ranges.
SEP_RANGES = [
    (0x2000, 0x200B), (0x200E, 0x206F), (0x2E00, 0x2E7F), (0x3000, 0x3004),
    (0x3008, 0x3020), (0x302A, 0x3030), (0x3036, 0x3037), (0x303D, 0x303F),
    (0x30A0, 0x30A0), (0x30FB, 0x30FB), (0xFE10, 0xFE1F), (0xFE30, 0xFE6F),
    (0xFF00, 0xFF00), (0xFF5F, 0xFF60), (0xFFDD, 0xFFEF),
]


def in_ranges(cp, ranges):
    return any(lo <= cp <= hi for lo, hi in ranges)


def cjk_class(cp):
    """Design R7-R9 over a folded code point: 'cjk', 'sep' or 'word'. In U+0080-U+00FF
    only a letter is 'word' (ADR 0130's addendum, which the design predates)."""
    if cp < 0x80:
        c = chr(cp)
        return "word" if ("0" <= c <= "9" or "a" <= c.lower() <= "z") else "sep"
    if cp <= 0xFF:
        return "word" if chr(cp).isalpha() else "sep"
    if in_ranges(cp, CJK_RANGES):
        return "cjk"
    if in_ranges(cp, SEP_RANGES):
        return "sep"
    return "word"


def cjk_fold(text):
    """Design R4-R6: the width fold, as a list of folded characters.

    Fullwidth ASCII subtracts 0xFEE0. A halfwidth form (FF61-FF9F) takes its NFKC
    image, and a halfwidth letter followed by a halfwidth voiced or semi-voiced
    mark becomes one character exactly when NFKC composes the pair to one.
    """
    out = []
    i = 0
    while i < len(text):
        cp = ord(text[i])
        if 0xFF01 <= cp <= 0xFF5E:
            out.append(chr(cp - 0xFEE0))
            i += 1
            continue
        if 0xFF61 <= cp <= 0xFF9F:
            if (0xFF66 <= cp <= 0xFF9D and i + 1 < len(text)
                    and ord(text[i + 1]) in (0xFF9E, 0xFF9F)):
                pair = unicodedata.normalize("NFKC", text[i:i + 2])
                if len(pair) == 1:
                    out.append(pair)
                    i += 2
                    continue
            out.append(unicodedata.normalize("NFKC", text[i]))
            i += 1
            continue
        out.append(text[i])
        i += 1
    return out


def is_selector(ch):
    return 0xFE00 <= ord(ch) <= 0xFE0F or 0xE0100 <= ord(ch) <= 0xE01EF


def drop_selectors(text):
    """#375: remove up to four variation selectors in a row after a CJK character or a
    separator. Any past the fourth, and any after a word character or with nothing
    before it, stay and are themselves word characters."""
    out = []
    base_cls = "word"
    dropped = 0
    for ch in text:
        if is_selector(ch):
            if base_cls != "word" and dropped < 4:
                dropped += 1
                continue
        else:
            base_cls = cjk_class(ord(cjk_fold(ch)[0]))
            dropped = 0
        out.append(ch)
    return "".join(out)


def cjk_tokenize(text):
    """Design R11: maximal one-class runs; separators dropped; a WORD run is one
    lowercased term; a CJK run of n characters is its n-1 bigrams, or itself when
    n == 1."""
    tokens = []
    run = []
    run_cls = None

    def flush():
        if run_cls == "word":
            tokens.append("".join(run).lower())
        elif run_cls == "cjk":
            if len(run) == 1:
                tokens.append(run[0])
            else:
                tokens.extend(run[i] + run[i + 1] for i in range(len(run) - 1))

    for ch in cjk_fold(drop_selectors(text)):
        cls = cjk_class(ord(ch))
        if cls != run_cls:
            flush()
            run = []
            run_cls = cls
        if cls != "sep":
            run.append(ch)
    flush()
    return tokens


def main():
    inp = json.load(sys.stdin)
    tok = cjk_tokenize if inp.get("tokenizer", "standard") == "cjk" else tokenize
    docs = [tok(d) for d in inp["docs"]]
    k1 = inp.get("k1", 1.2)
    b = inp.get("b", 0.75)
    N = len(docs)
    avgdl = sum(len(d) for d in docs) / N if N else 1.0

    # document frequency per term
    df = {}
    for d in docs:
        for t in set(d):
            df[t] = df.get(t, 0) + 1

    out = []
    for q in inp["queries"]:
        query_terms = set(tok(q))
        scores = []
        for i, d in enumerate(docs):
            dl = len(d)
            s = 0.0
            for qt in query_terms:
                if qt not in df:
                    continue
                tf = d.count(qt)
                if tf == 0:
                    continue
                idf = math.log(1.0 + (N - df[qt] + 0.5) / (df[qt] + 0.5))
                s += idf * (tf * (k1 + 1.0)) / (tf + k1 * (1.0 - b + b * dl / avgdl))
            if s > 0:
                scores.append([i, s])
        # sort descending by score, then ascending by doc index (tie-break)
        scores.sort(key=lambda x: (-x[1], x[0]))
        out.append(scores)

    json.dump({"q": out}, sys.stdout)


if __name__ == "__main__":
    main()
