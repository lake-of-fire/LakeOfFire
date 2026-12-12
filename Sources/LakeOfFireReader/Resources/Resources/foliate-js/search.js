import { getDocumentLanguage } from './content-language.js'

// length for context in excerpts
const CONTEXT_LENGTH = 50

const normalizeWhitespace = str => str.replace(/\s+/g, ' ')

// Older engines lack word segmentation. Keep the original UTF-16 span of
// each code point and its combining marks even there: lowercasing a whole
// chapter can change its length and invalidate every subsequent DOM offset.
const fallbackGraphemes = {
    *segment(text) {
        for (const { 0: segment, index } of text.matchAll(/\P{Mark}\p{Mark}*|\p{Mark}+/gu))
            yield { segment, index }
    },
}

const segmentAt = (segments, offset) => {
    if (segments.containing) return segments.containing(offset)
    for (const part of segments)
        if (part.index + part.segment.length > offset) return part
}

const clipContext = (text, suffix, graphemes) => {
    if (text.length <= CONTEXT_LENGTH) return text
    // The fallback walks forward. One extra code unit exposes any split
    // surrogate pair or combining sequence at the start of the suffix.
    if (suffix && graphemes === fallbackGraphemes) text = text.slice(-CONTEXT_LENGTH - 1)
    let cut = suffix ? text.length - CONTEXT_LENGTH : CONTEXT_LENGTH
    const { index, segment } = segmentAt(graphemes.segment(text), cut)
    if (index < cut) cut = suffix ? index + segment.length : index
    return suffix ? '…' + text.slice(cut) : text.slice(0, cut) + '…'
}

const makeExcerpt = (strs, { startIndex, startOffset, endIndex, endOffset }, graphemes) => {
    const start = strs[startIndex]
    const end = strs[endIndex]
    const match = startIndex === endIndex
        ? start.slice(startOffset, endOffset)
        : start.slice(startOffset)
            + strs.slice(startIndex + 1, endIndex).join('')
            + end.slice(0, endOffset)
    const trimmedStart = normalizeWhitespace(start.slice(0, startOffset)).trimStart()
    const trimmedEnd = normalizeWhitespace(end.slice(endOffset)).trimEnd()
    const pre = clipContext(trimmedStart, true, graphemes)
    const post = clipContext(trimmedEnd, false, graphemes)
    return { pre, match, post }
}

// Every comparison unit keeps the complete original grapheme span. This
// preserves UTF-16 offsets through omitted format tokens, whitespace runs and
// length-changing Unicode folds.
const mapSearchText = (text, segmenter, transform, collapseWhitespace = false) => {
    const values = [], starts = [], ends = []
    let previousValue
    for (const { index, segment } of segmenter.segment(text)) {
        const value = transform(segment)
        if (!value) continue
        const end = index + segment.length
        if (collapseWhitespace && value === ' ' && previousValue === ' ') {
            ends[ends.length - 1] = end
            continue
        }
        values.push(value)
        for (let i = 0; i < value.length; i++) {
            starts.push(index)
            ends.push(end)
        }
        previousValue = value
    }
    return { text: values.join(''), starts, ends }
}

const normalizeSearchSegment = segment => !/[^\p{Format}]/u.test(segment)
    ? '' : /^\s+$/u.test(segment) ? ' ' : segment

const segmentedCandidates = function* (text, query, segments, queryLength, collator, boundaries) {
    for (let i = 0; i + queryLength <= segments.length; i++) {
        const start = segments[i].index
        const last = segments[i + queryLength - 1]
        const end = last.index + last.segment.length
        if (boundaries && (!boundaries.has(start) || !boundaries.has(end))) continue
        if (collator.compare(query, text.slice(start, end)) === 0) yield { start, end }
    }
}

const foldedCandidates = function* (text, query, graphemes, collator, boundaries) {
    const locale = collator.resolvedOptions().locale
    const ignoresMarks = ['base', 'case'].includes(collator.resolvedOptions().sensitivity)
    // Locale digraphs must be expanded before marks are removed. Admit only
    // equivalences supported by this search's actual collation settings.
    const expansions = [['A\u030A', 'AA'], ['A\u0308', 'AE'], ['O\u0308', 'OE'], ['U\u0308', 'UE']]
        .filter(([source, target]) => collator.compare(source, target) === 0
            || collator.compare(source.toLocaleLowerCase(locale), target.toLocaleLowerCase(locale)) === 0)
    // A chapter repeats most graphemes. Keep locale casing/decomposition
    // bounded by distinct graphemes, with no cache surviving this search.
    const foldedSegments = new Map()
    const fold = segment => {
        if (foldedSegments.has(segment)) return foldedSegments.get(segment)
        let value = segment.normalize('NFKD').toLocaleLowerCase(locale)
            .toLocaleUpperCase(locale).normalize('NFKD')
        for (const [source, target] of expansions) value = value.replaceAll(source, target)
        // These collation expansions have no Unicode decomposition.
        // Original spans and the final collator still decide each match.
        value = value.replace(/Æ/g, 'AE').replace(/Œ/g, 'OE')
        const folded = ignoresMarks ? value.replace(/\p{Mark}/gu, '') : value
        foldedSegments.set(segment, folded)
        return folded
    }
    const needle = mapSearchText(query, graphemes, fold).text
    if (!needle) return
    const key = mapSearchText(text, graphemes, fold)
    let index = -1
    while ((index = key.text.indexOf(needle, index + 1)) !== -1) {
        const start = key.starts[index], end = key.ends[index + needle.length - 1]
        if (boundaries && (!boundaries.has(start) || !boundaries.has(end))) continue
        // Unicode folds discover candidates, not collation keys. Verify the
        // complete original spelling, including sensitivity and locale; half
        // an expansion ("s" inside "ß") must never become a match.
        if (collator.compare(query, text.slice(start, end)) === 0) yield { start, end }
    }
}

const mergeCandidates = function* (first, second) {
    let a = first.next(), b = second.next(), previous
    while (!a.done || !b.done) {
        const useFirst = b.done || !a.done && (a.value.start < b.value.start
            || a.value.start === b.value.start && a.value.end <= b.value.end)
        const value = useFirst ? a.value : b.value
        if (useFirst) a = first.next()
        else b = second.next()
        if (value.start === previous?.start && value.end === previous?.end) continue
        previous = value
        yield value
    }
}

const collatedRanges = function* (text, query, { segmenter, graphemes, collator, granularity }) {
    if (!text.length || !query.length) return
    const normalized = mapSearchText(text, graphemes, normalizeSearchSegment, true)
    const needle = mapSearchText(query, graphemes, normalizeSearchSegment, true).text
    if (!normalized.text || !needle) return
    // Equivalent spellings can have different word counts (スーパー /
    // すーぱー) or different grapheme counts (œ / oe). Check both windows,
    // enforcing document word boundaries on every substring candidate.
    const segments = Array.from(segmenter.segment(normalized.text))
    const boundaries = granularity === 'grapheme' ? null
        : new Set([...segments.map(({ index }) => index), normalized.text.length])
    const windows = (units, parts, limits) => segmentedCandidates(normalized.text, needle,
        parts, Array.from(units.segment(needle)).length, collator, limits)
    let candidates = mergeCandidates(windows(segmenter, segments),
        foldedCandidates(normalized.text, needle, graphemes, collator, boundaries))
    if (granularity === 'word')
        candidates = mergeCandidates(candidates, windows(graphemes,
            Array.from(graphemes.segment(normalized.text)), boundaries))
    else if (granularity === 'grapheme' && Intl.Segmenter) {
        const words = new Intl.Segmenter(segmenter.resolvedOptions().locale, { granularity: 'word' })
        candidates = mergeCandidates(candidates, windows(words, Array.from(words.segment(normalized.text))))
    }
    for (const { start, end } of candidates) {
        yield { startOffset: normalized.starts[start], endOffset: normalized.ends[end - 1] }
    }
}

// Collation keeps case-folding expansions out of DOM offsets. Segment the
// joined text so graphemes and words split across inline nodes stay intact,
// then map the original UTF-16 offsets back to those nodes.
const searchUnits = (locales, granularity, sensitivity) => {
    const collator = new Intl.Collator(locales, { sensitivity })
    if (!Intl.Segmenter) return {
        segmenter: fallbackGraphemes, graphemes: fallbackGraphemes, collator, granularity: 'grapheme',
    }
    const segmenter = new Intl.Segmenter(locales, { granularity })
    const graphemes = granularity === 'grapheme' ? segmenter
        : new Intl.Segmenter(locales, { granularity: 'grapheme' })
    return { segmenter, graphemes, collator, granularity }
}

export const search = function* (strs, query, options = {}) {
    const { locales = 'en', granularity = 'grapheme', sensitivity = 'base' } = options
    let units
    try {
        units = searchUnits(locales, granularity, sensitivity)
    } catch (error) {
        console.warn(error)
        units = searchUnits('en', granularity, sensitivity)
    }
    let startIndex = 0, startSum = 0
    for (const { startOffset: start, endOffset: end } of collatedRanges(strs.join(''), query, units)) {
        while (startSum + strs[startIndex].length <= start) {
            startSum += strs[startIndex++].length
        }
        let endIndex = startIndex, endSum = startSum
        while (endSum + strs[endIndex].length < end) {
            endSum += strs[endIndex++].length
        }
        const range = { startIndex, startOffset: start - startSum,
            endIndex, endOffset: end - endSum }
        yield { range, excerpt: makeExcerpt(strs, range, units.graphemes) }
    }
}

export const searchMatcher = (textWalker, opts) => {
    const { defaultLocale, matchCase, matchDiacritics, matchWholeWords } = opts
    return function* (doc, query) {
        const iter = textWalker(doc, function* (strs, makeRange) {
            for (const result of search(strs, query, {
                locales: (getDocumentLanguage(doc) ?? defaultLocale) || 'en',
                granularity: matchWholeWords ? 'word' : 'grapheme',
                sensitivity: matchDiacritics && matchCase ? 'variant'
                : matchDiacritics && !matchCase ? 'accent'
                : !matchDiacritics && matchCase ? 'case'
                : 'base',
            })) {
                const { startIndex, startOffset, endIndex, endOffset } = result.range
                result.range = makeRange(startIndex, startOffset, endIndex, endOffset)
                yield result
            }
        })
        for (const result of iter) yield result
    }
}
