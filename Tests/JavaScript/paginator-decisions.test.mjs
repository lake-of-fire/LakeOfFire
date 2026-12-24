import assert from 'node:assert/strict'
import test from 'node:test'

import {
    MANABI_EXPANDED_SIZE_CACHE_MAX_ENTRIES,
    computeColumnPageCount,
    computeNodeLastColumnPage,
    cssPixelValuesMatch,
    expandedSizeCacheKey,
    findLastSubstantiveContentNode,
    lockedPageTurnQueueDecision,
    normalizeSingleMediaPageTarget,
    pageSummaryIsVisiblyBlank,
    pageTurnBoundaryDecision,
    paginatorAnchorForLocalPage,
    paginatorPageTurnMovementResult,
    paginatorRenderSignature,
    preparePaginatorLayoutMeasurement,
    readCachedExpandedSize,
    readerLoadPathsMatch,
    revealPaginatorDocument,
    scrolledPageTurnDecision,
    resolveBlankPageTarget,
    shouldSuppressPostPageTurnDuplicate,
    writeCachedExpandedSize,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/paginator-decisions.js'

test('reveals a document by removing its one-shot layout bootstrap', () => {
    let removalCount = 0
    const bootstrap = { remove: () => { removalCount += 1 } }
    const document = {
        getElementById: () => removalCount === 0 ? bootstrap : null,
    }

    assert.equal(revealPaginatorDocument(document), true)
    assert.equal(revealPaginatorDocument(document), false)
    assert.equal(removalCount, 1)
})

test('reader-load path matching normalizes encoding, queries, and relative prefixes', () => {
    assert.equal(readerLoadPathsMatch('item/xhtml/p-003.xhtml', 'item/xhtml/p-003.xhtml'), true)
    assert.equal(readerLoadPathsMatch('item%2Fxhtml%2Fp-003.xhtml', 'item/xhtml/p-003.xhtml'), true)
    assert.equal(readerLoadPathsMatch('item/xhtml/p-003.xhtml?cache=1#frag', 'item/xhtml/p-003.xhtml'), true)
    assert.equal(readerLoadPathsMatch('./item/xhtml/p-003.xhtml', 'item/xhtml/p-003.xhtml'), true)
    assert.equal(readerLoadPathsMatch('item/xhtml/p-003.xhtml', 'item/xhtml/p-004.xhtml'), false)
    assert.equal(readerLoadPathsMatch(null, 'item/xhtml/p-003.xhtml'), false)
})

test('vertical paginated layout is applied before measurement and invalidated once', () => {
    const classes = new Set()
    const top = {
        classList: {
            contains: value => classes.has(value),
            toggle(value, enabled) { enabled ? classes.add(value) : classes.delete(value) },
        },
        measuredHeight: () => classes.has('mnb-vertical-paginated') ? 747 : 711,
    }
    let invalidationCount = 0
    const before = top.measuredHeight()
    assert.equal(preparePaginatorLayoutMeasurement({
        top,
        vertical: true,
        flow: null,
        invalidateSizes: () => { invalidationCount += 1 },
    }), true)
    const after = top.measuredHeight()
    preparePaginatorLayoutMeasurement({
        top,
        vertical: true,
        flow: null,
        invalidateSizes: () => { invalidationCount += 1 },
    })

    assert.equal(before, 711)
    assert.equal(after, 747)
    assert.equal(invalidationCount, 1)
    assert.equal(preparePaginatorLayoutMeasurement({ top, vertical: true, flow: 'scrolled' }), false)
})

test('render signatures are stable for identical layout inputs', () => {
    const input = {
        layout: {
            flow: 'paginated', width: 390, height: 844, gap: 12,
            columnWidth: 390, divisor: 1, typographySignature: 'book-css-v1',
        },
        vertical: false,
        rtl: false,
    }
    assert.equal(paginatorRenderSignature(input), paginatorRenderSignature(input))
    assert.notEqual(
        paginatorRenderSignature(input),
        paginatorRenderSignature({ ...input, vertical: true }),
    )
})

test('blank-page correction remains within content sentinels', () => {
    const blank = { textCharCount: 0, mediaCount: 0 }
    const media = { textCharCount: 0, mediaCount: 1 }
    assert.equal(pageSummaryIsVisiblyBlank(blank), true)
    assert.equal(resolveBlankPageTarget({
        page: 13,
        pages: 25,
        direction: 1,
        summariesByPage: { 13: blank, 14: media },
    }), 14)
})

test('local anchors round-trip and clamp to available text pages', () => {
    const anchor = paginatorAnchorForLocalPage({ localPage: 1, textPageCount: 236 })
    assert.equal(anchor, 1 / 235)
    assert.equal(paginatorAnchorForLocalPage({ localPage: 999, textPageCount: 236 }), 1)
})

test('locked and boundary decisions do not queue across sections', () => {
    assert.equal(lockedPageTurnQueueDecision({
        pendingQueueAllowed: true,
        pendingRequestedPage: 3,
        pendingPageCount: 5,
        pendingDirection: 'forward',
        queuedDirection: 'forward',
        queuedStep: 1,
        lockedElapsedMs: 400,
        distance: null,
    }).shouldQueue, false)

    const boundary = pageTurnBoundaryDecision({ currentPage: 1, pageCount: 348, step: -1, adjacentIndex: 5 })
    assert.equal(boundary.shouldGoToAdjacentSection, true)
    assert.equal(boundary.shouldScrollWithinSection, false)
})

test('single-media and duplicate-turn decisions preserve hotfix policy', () => {
    assert.equal(normalizeSingleMediaPageTarget({ page: 0, pages: 3, isSingleMedia: true }), 1)
    assert.equal(normalizeSingleMediaPageTarget({ page: 2, pages: 5, isSingleMedia: true }), 2)
    assert.equal(shouldSuppressPostPageTurnDuplicate({
        lastDirection: 'backward',
        direction: 'backward',
        elapsedMs: 80,
    }), true)
    assert.equal(shouldSuppressPostPageTurnDuplicate({
        lastDirection: 'backward',
        direction: 'backward',
        navigationSource: 'keyboard',
        elapsedMs: 80,
    }), false)
})


test('scrolled page-turn decisions distinguish internal scroll, adjacent section, and terminal edge', () => {
    assert.deepEqual(scrolledPageTurnDecision({
        canScrollWithinSection: true,
        adjacentIndex: null,
    }), {
        shouldScrollWithinSection: true,
        shouldGoToAdjacentSection: false,
        isTerminal: false,
    })
    assert.deepEqual(scrolledPageTurnDecision({
        canScrollWithinSection: false,
        adjacentIndex: 4,
    }), {
        shouldScrollWithinSection: false,
        shouldGoToAdjacentSection: true,
        isTerminal: false,
    })
    assert.deepEqual(scrolledPageTurnDecision({
        canScrollWithinSection: false,
        adjacentIndex: null,
    }), {
        shouldScrollWithinSection: false,
        shouldGoToAdjacentSection: false,
        isTerminal: true,
    })
})


test('page-turn movement results preserve uncertainty after attempted motion loses final metrics', () => {
    assert.equal(paginatorPageTurnMovementResult({
        indexChanged: true,
        attemptedMovement: true,
        finalMetricsAvailable: false,
    }), true)
    assert.equal(paginatorPageTurnMovementResult({
        pageChanged: true,
        attemptedMovement: true,
        finalMetricsAvailable: true,
    }), true)
    assert.equal(paginatorPageTurnMovementResult({
        startChanged: true,
        attemptedMovement: true,
        finalMetricsAvailable: true,
    }), true)
    assert.equal(paginatorPageTurnMovementResult({
        authoritativeNoMove: true,
        attemptedMovement: false,
        finalMetricsAvailable: false,
    }), false)
    assert.deepEqual(paginatorPageTurnMovementResult({
        attemptedMovement: true,
        hasComparablePosition: true,
        finalMetricsAvailable: false,
    }), {
        movementDisposition: 'unknown',
        reason: 'pageTurnFinalMetricsUnavailable',
    })
    assert.equal(paginatorPageTurnMovementResult({
        attemptedMovement: true,
        hasComparablePosition: true,
        finalMetricsAvailable: true,
    }), false)
})

test('findLastSubstantiveContentNode skips trailing sentinels, whitespace, empty blocks, and invisible nodes', () => {
    const text = (value, visible = true) => ({ nodeType: 3, nodeValue: value, __visible: visible })
    const el = (tag, childNodes = [], { hidden = false, visible = true } = {}) => ({
        nodeType: 1,
        localName: tag,
        tagName: tag.toUpperCase(),
        hidden,
        childNodes,
        __visible: visible,
    })

    const lastRealText = text('最後の文。')
    const hiddenFootnoteText = text('脚注テキスト', false)
    const body = el('body', [
        el('reader-sentinel'),
        el('p', [lastRealText]),
        el('p', [el('br')]),
        el('p', [text('　 \n\t')]),
        el('aside', [hiddenFootnoteText]),
        el('script', [text('window.__x = 1')]),
        el('reader-sentinel'),
    ])

    const found = findLastSubstantiveContentNode(body, { hasVisibleBox: node => node.__visible === true })
    assert.equal(found, lastRealText)

    const trailingImage = el('img')
    const bodyWithMedia = el('body', [
        el('p', [lastRealText]),
        el('div', [trailingImage]),
        el('reader-sentinel'),
    ])
    assert.equal(
        findLastSubstantiveContentNode(bodyWithMedia, { hasVisibleBox: node => node.__visible === true }),
        trailingImage,
    )

    const emptyBody = el('body', [el('reader-sentinel'), el('p', [text('   ')]), el('reader-sentinel')])
    assert.equal(
        findLastSubstantiveContentNode(emptyBody, { hasVisibleBox: node => node.__visible === true }),
        null,
    )
})

test('findLastSubstantiveContentNode handles picture wrappers, display:contents spans, zero-width trails, and hidden subtrees', () => {
    const text = (value, visible = true) => ({ nodeType: 3, nodeValue: value, __visible: visible })
    const el = (tag, childNodes = [], { hidden = false, display = '', visible = true, subtreeHidden = false } = {}) => ({
        nodeType: 1,
        localName: tag,
        tagName: tag.toUpperCase(),
        hidden,
        style: display ? { display } : {},
        childNodes,
        __visible: visible,
        __subtreeHidden: subtreeHidden,
    })

    // <picture> with 0x0 wrapper box still resolves its visible <img> child.
    const innerImg = el('img', [], { visible: true })
    const pictureBody = el('body', [
        el('picture', [el('source'), innerImg], { visible: false }),
        el('p', [text('\u200B\uFEFF\u00A0　')]),
        el('reader-sentinel'),
    ])
    assert.equal(
        findLastSubstantiveContentNode(pictureBody, { hasVisibleBox: node => node.__visible === true }),
        innerImg,
    )

    // display:contents (<m-s>/<m-c>) wrappers with 0x0 own box still resolve visible text inside,
    // while CSS-hidden subtrees are skipped without descending into children.
    let inspectedHiddenChild = false
    const hiddenChildText = {
        nodeType: 3,
        get nodeValue() {
            inspectedHiddenChild = true
            return 'hidden footnote'
        },
        __visible: false,
    }
    const realText = text('本文')
    const contentsBody = el('body', [
        el('p', [el('m-s', [el('m-c', [realText], { visible: false })], { visible: false })]),
        el('aside', [hiddenChildText], { subtreeHidden: true }),
        el('div', [text('inline hidden')], { display: 'none' }),
        el('reader-sentinel'),
    ])
    assert.equal(
        findLastSubstantiveContentNode(contentsBody, {
            hasVisibleBox: node => node.__visible === true,
            isSubtreeHidden: node => node.__subtreeHidden === true,
        }),
        realText,
    )
    assert.equal(inspectedHiddenChild, false)
})

test('computeColumnPageCount absorbs subpixel overshoot without dropping real pages', () => {
    assert.equal(computeColumnPageCount({ contentSize: 390, pageSize: 390 }), 1)
    assert.equal(computeColumnPageCount({ contentSize: 390.6, pageSize: 390 }), 1)
    assert.equal(computeColumnPageCount({ contentSize: 780.9, pageSize: 390 }), 2)
    assert.equal(computeColumnPageCount({ contentSize: 404, pageSize: 390 }), 2)
    assert.equal(computeColumnPageCount({ contentSize: 0, pageSize: 390 }), 1)
})

test('computeColumnPageCount and computeNodeLastColumnPage prevent phantom blank trailing page from vertical hanging-punctuation overhang', () => {
    // Matches live vertical-rl iPhone measurement: sz=720, gap=12, last text on page 42 (29526..29726),
    // while an earlier vertical line on page 42 overhangs 11px into the bottom margin (cSize=30245).
    const lastPage = computeNodeLastColumnPage({
        rects: [{ left: 72, right: 187, top: 29526, bottom: 29726, width: 115, height: 200 }],
        rootStart: 0,
        rootEnd: 720,
        side: 'height',
        rtl: false,
        pageSize: 720,
        gap: 12,
    })
    assert.equal(lastPage, 42)
    assert.equal(
        computeColumnPageCount({
            contentSize: 30245,
            pageSize: 720,
            lastSubstantivePage: lastPage,
            maxTrailingOverhangPx: 48,
        }),
        42,
    )

    // Hanging punctuation on the last text node itself (starts inside page 42, overhangs 11px past 30240).
    const lastPageWithOverhang = computeNodeLastColumnPage({
        rects: [{ left: 72, right: 97, top: 29526, bottom: 30251, width: 25, height: 725 }],
        rootStart: 0,
        rootEnd: 720,
        side: 'height',
        rtl: false,
        pageSize: 720,
        gap: 12,
    })
    assert.equal(lastPageWithOverhang, 42)

    // Real 1-character text on page 43 must NOT be dropped.
    const realPage43 = computeNodeLastColumnPage({
        rects: [{ left: 380, right: 405, top: 30246, bottom: 30271, width: 25, height: 25 }],
        rootStart: 0,
        rootEnd: 720,
        side: 'height',
        rtl: false,
        pageSize: 720,
        gap: 12,
    })
    assert.equal(realPage43, 43)
    assert.equal(
        computeColumnPageCount({
            contentSize: 30265,
            pageSize: 720,
            lastSubstantivePage: realPage43,
            maxTrailingOverhangPx: 48,
        }),
        43,
    )

    // Large overshoot beyond overhang tolerance (e.g. floated content) must NOT be dropped.
    assert.equal(
        computeColumnPageCount({
            contentSize: 30400,
            pageSize: 720,
            lastSubstantivePage: 42,
            maxTrailingOverhangPx: 48,
        }),
        43,
    )
})

test('computeNodeLastColumnPage handles horizontal LTR/RTL, 2-column spreads, vertical-lr, tall rects, and empty rects', () => {
    // Horizontal-tb LTR 2-column spread (divisor=2, pageSize=1000, gap=20):
    // Line in right column of spread 1 overhangs 8px past 1000.
    assert.equal(
        computeNodeLastColumnPage({
            rects: [{ left: 510, right: 1008, top: 40, bottom: 64, width: 498, height: 24 }],
            rootStart: 0,
            rootEnd: 1000,
            side: 'width',
            rtl: false,
            pageSize: 1000,
            gap: 20,
        }),
        1,
    )
    assert.equal(
        computeColumnPageCount({
            contentSize: 1008,
            pageSize: 1000,
            lastSubstantivePage: 1,
            maxTrailingOverhangPx: 48,
        }),
        1,
    )
    // Text wrapping from spread 1 col 2 into spread 2 col 1 must keep spread 2.
    assert.equal(
        computeNodeLastColumnPage({
            rects: [
                { left: 510, right: 990, top: 40, bottom: 64, width: 480, height: 24 },
                { left: 1010, right: 1060, top: 40, bottom: 64, width: 50, height: 24 },
            ],
            rootStart: 0,
            rootEnd: 1000,
            side: 'width',
            rtl: false,
            pageSize: 1000,
            gap: 20,
        }),
        2,
    )

    // Horizontal-tb RTL (rootEnd = 390, pages progress leftward into negative X):
    // Page 2 spans rootEnd - x in [390, 780) => x in (-390, 0].
    assert.equal(
        computeNodeLastColumnPage({
            rects: [{ left: -395, right: -6, top: 20, bottom: 44, width: 389, height: 24 }],
            rootStart: 0,
            rootEnd: 390,
            side: 'width',
            rtl: true,
            pageSize: 390,
            gap: 12,
        }),
        2,
    )
    // Real RTL character on page 3 (x = -420..-396 => rootEnd - right = 786).
    assert.equal(
        computeNodeLastColumnPage({
            rects: [{ left: -420, right: -396, top: 20, bottom: 44, width: 24, height: 24 }],
            rootStart: 0,
            rootEnd: 390,
            side: 'width',
            rtl: true,
            pageSize: 390,
            gap: 12,
        }),
        3,
    )

    // Single-media / tall rect spanning more than 1.15x pageSize falls back to rectEnd.
    assert.equal(
        computeNodeLastColumnPage({
            rects: [{ left: 0, right: 390, top: 6, bottom: 1500, width: 390, height: 1494 }],
            rootStart: 0,
            rootEnd: 720,
            side: 'height',
            rtl: false,
            pageSize: 720,
            gap: 12,
        }),
        3,
    )

    // Zero-sized, empty, and non-finite inputs safely return null.
    assert.equal(
        computeNodeLastColumnPage({
            rects: [{ left: 0, right: 0, top: 0, bottom: 0, width: 0, height: 0 }],
            side: 'height',
            pageSize: 720,
        }),
        null,
    )
    assert.equal(computeNodeLastColumnPage({ rects: [], side: 'width', pageSize: 390 }), null)
    assert.equal(computeNodeLastColumnPage({ rects: [{ left: 0, right: 10, width: 10, height: 10 }], pageSize: 0 }), null)
})

test('expandedSizeCacheKey tracks real EbookSectionPresentationPolicy attributes and styles', () => {
    const makeDoc = (overrides = {}) => {
        const styleMap = new Map([
            ['--mnb-content-font', overrides.hFont ?? 'Hiragino'],
            ['--mnb-content-vertical-font', overrides.vFont ?? 'YuKyokasho'],
        ])
        return {
            location: { href: overrides.href ?? 'ebook://ebook/processed-section?sourceURL=book.epub&subpath=ch1.xhtml' },
            body: {
                dataset: {
                    mnbNativeContentFingerprint: overrides.fingerprint ?? 'fp1',
                    mnbPresentationRevision: overrides.rev ?? 'rev1',
                    mnbFuriganaEnabled: overrides.furigana ?? 'true',
                    mnbRomajiModeEnabled: overrides.romaji ?? 'false',
                    mnbFontInjected: overrides.fontInjected ?? '1',
                },
                style: {
                    fontSize: overrides.fontSize ?? '18px',
                    fontWeight: overrides.fontWeight ?? '400',
                    getPropertyValue: name => styleMap.get(name) ?? '',
                },
            },
            documentElement: {
                dataset: {
                    mnbFontInjected: overrides.fontInjected ?? '1',
                },
            },
            fonts: {
                status: overrides.fontsStatus ?? 'loaded',
            },
        }
    }
    const layout = { width: 390, height: 720, columnWidth: 390, gap: 20, divisor: 1 }
    const base = expandedSizeCacheKey(makeDoc(), layout, true, true)
    assert.ok(base)
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ rev: 'rev2' }), layout, true, true))
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ vFont: 'Klee' }), layout, true, true))
    assert.equal(base, expandedSizeCacheKey(makeDoc({ hFont: 'OtherFont' }), layout, true, true))
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ fontSize: '20px' }), layout, true, true))
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ fontWeight: '600' }), layout, true, true))
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ furigana: 'false' }), layout, true, true))
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ romaji: 'true' }), layout, true, true))
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ fontInjected: '0' }), layout, true, true))
    assert.notEqual(base, expandedSizeCacheKey(makeDoc({ fontsStatus: 'loading' }), layout, true, true))
    assert.equal(expandedSizeCacheKey(makeDoc({ fingerprint: '' }), layout, true, true), null)
    assert.equal(expandedSizeCacheKey(makeDoc({ href: 'ebook://ebook/processed-section?sourceURL=book.epub' }), layout, true, true), null)
})

test('expanded size cache round trips, rejects side mismatches, and evicts oldest entries past max LRU size', () => {
    const store = new Map()
    const storage = {
        getItem: k => store.has(k) ? store.get(k) : null,
        setItem: (k, v) => { store.set(k, v) },
    }
    writeCachedExpandedSize('k0', 1440.4, 'height', storage)
    assert.equal(readCachedExpandedSize('k0', 720, 'height', storage), 1440.4)
    assert.equal(readCachedExpandedSize('k0', 720, 'width', storage), null)
    assert.equal(readCachedExpandedSize('k0', 2000, 'height', storage), null)

    const fractional3x = 23 * (1220 / 3)
    writeCachedExpandedSize('k3x', fractional3x, 'height', storage)
    assert.ok(Math.abs(readCachedExpandedSize('k3x', 400, 'height', storage) - fractional3x) < 0.001)

    for (let i = 1; i <= MANABI_EXPANDED_SIZE_CACHE_MAX_ENTRIES; i += 1) {
        writeCachedExpandedSize(`k${i}`, 1000 + i, 'height', storage)
    }
    assert.equal(readCachedExpandedSize('k0', 720, 'height', storage), null)
    assert.equal(readCachedExpandedSize(`k${MANABI_EXPANDED_SIZE_CACHE_MAX_ENTRIES}`, 720, 'height', storage), 1000 + MANABI_EXPANDED_SIZE_CACHE_MAX_ENTRIES)
})

test('cssPixelValuesMatch tolerates tiny CSSOM float32 drift without relaxing non-px comparisons', () => {
    assert.equal(cssPixelValuesMatch('773.333313px', '773.3333333333334px'), true)
    assert.equal(cssPixelValuesMatch('0px', '0.005px'), true)
    assert.equal(cssPixelValuesMatch('-12.001px', '-12px'), true)
    assert.equal(cssPixelValuesMatch('773px', '774px'), false)
    assert.equal(cssPixelValuesMatch('0', '0px'), false)
    assert.equal(cssPixelValuesMatch('100%', '100%'), true)
    assert.equal(cssPixelValuesMatch('100%', '99.99%'), false)
    assert.equal(cssPixelValuesMatch('auto', 'auto'), true)
    assert.equal(cssPixelValuesMatch('0px 1px', '0px 1.001px'), false)
    assert.equal(cssPixelValuesMatch('1', '1'), true)
    assert.equal(cssPixelValuesMatch('1', '1.001'), false)
})
