import test from 'node:test'
import { SectionProgress } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/progress.js'
import assert from 'node:assert/strict'
import {
    authoredCodePointOffsetForPoint,
    captureKOSyncLocation,
    navigateKOSyncLocation,
    rangeForAuthoredCodePointOffset,
    resolveOPFSpineIndex,
    resolveSectionIndexForOPFSpine,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/kosync-location-bridge.js'

const TEXT_NODE = 3
const ELEMENT_NODE = 1

function makeText(text) {
    return { nodeType: TEXT_NODE, nodeValue: text, childNodes: [] }
}

function makeEl(tagName, { id = '', classes = [], attrs = {}, children = [] } = {}) {
    return {
        nodeType: ELEMENT_NODE,
        tagName: tagName.toUpperCase(),
        localName: tagName.toLowerCase(),
        id,
        classList: { contains: name => classes.includes(name) },
        getAttribute: name => attrs[name] ?? null,
        hasAttribute: name => Object.prototype.hasOwnProperty.call(attrs, name),
        childNodes: children,
    }
}

function makeDoc(body) {
    const boundaryOrder = new WeakMap()
    let position = 0
    const doc = {
        body,
        createRange() {
            return {
                startContainer: null,
                startOffset: 0,
                endContainer: null,
                endOffset: 0,
                setStart(node, offset) {
                    this.startContainer = node
                    this.startOffset = offset
                },
                setEnd(node, offset) {
                    this.endContainer = node
                    this.endOffset = offset
                },
                collapse() {
                    this.setEnd(this.startContainer, this.startOffset)
                },
                get collapsed() {
                    return this.startContainer === this.endContainer && this.startOffset === this.endOffset
                },
                comparePoint(node, offset) {
                    const point = boundaryOrder.get(node)[offset]
                    const start = boundaryOrder.get(this.startContainer)[this.startOffset]
                    const end = boundaryOrder.get(this.endContainer)[this.endOffset]
                    if (point < start) return -1
                    if (point > end) return 1
                    return 0
                },
            }
        },
    }
    const orderBoundaries = (node, parentElement = null) => {
        node.ownerDocument = doc
        node.parentElement = parentElement
        const offsets = [position++]
        if (node.nodeType === ELEMENT_NODE) {
            for (const child of node.childNodes) {
                orderBoundaries(child, node)
                offsets.push(position++)
            }
        } else {
            for (let i = 0; i < node.nodeValue.length; i += 1) {
                offsets.push(position++)
            }
        }
        boundaryOrder.set(node, offsets)
    }
    orderBoundaries(body)
    body.contains = node => boundaryOrder.has(node)
    return doc
}

function makeRange(doc, startNode, startOffset, endNode, endOffset) {
    const range = doc.createRange()
    range.setStart(startNode, startOffset)
    range.setEnd(endNode, endOffset)
    return range
}

function makeView(doc) {
    const renderer = {
        currentIndex: 1,
        displayedIndex: 0,
        displayedDocument: doc,
        getContents() {
            return [{ index: this.displayedIndex, doc: this.displayedDocument }]
        },
    }
    return {
        renderer,
        book: { sections: [{}, {}] },
        lastLocation: { index: 0, fractionInSection: 0.02, fraction: 0.25 },
    }
}

test('unwraps Manabi tags and skips ruby annotations and tracking chrome', () => {
    const tFirst = makeText('最初')
    const tSecond = makeText('の文。')
    const tKanji = makeText('漢字')
    const tPublisherRT = makeText('かんじ')
    const tAfter = makeText('です。')
    const tNonBMP = makeText('𠮟る')

    const body = makeEl('body', {
        children: [
            makeText('\n  '),
            makeEl('div', {
                id: 'reader-content',
                children: [
                    makeEl('p', {
                        children: [
                            makeEl('m-s', {
                                children: [
                                    makeEl('m-m', { children: [makeEl('m-t', { children: [tFirst] })] }),
                                    makeEl('m-m', { children: [makeEl('m-t', { children: [tSecond] })] }),
                                ],
                            }),
                        ],
                    }),
                    makeEl('div', {
                        classes: ['mnb-tracking-container'],
                        children: [makeText('TRACKING UI')],
                    }),
                    makeEl('p', {
                        children: [
                            makeEl('ruby', {
                                children: [
                                    makeEl('rb', { children: [tKanji] }),
                                    makeEl('rt', { children: [tPublisherRT] }),
                                ],
                            }),
                            tAfter,
                        ],
                    }),
                    makeEl('p', { children: [tNonBMP] }),
                ],
            }),
            makeText('\n'),
        ],
    })

    const doc = makeDoc(body)
    // "最初" = 2, "の文。" = 3, "漢字" = 2, "です。" = 3, "𠮟" = 1 (2 UTF-16 units!), "る" = 1
    assert.equal(authoredCodePointOffsetForPoint(doc, tFirst, 0), 0)
    assert.equal(authoredCodePointOffsetForPoint(doc, tSecond, 1), 3)
    assert.equal(authoredCodePointOffsetForPoint(doc, tKanji, 0), 5)
    assert.equal(authoredCodePointOffsetForPoint(doc, tAfter, 0), 7)
    assert.equal(authoredCodePointOffsetForPoint(doc, tNonBMP, 2), 11) // after 2-unit surrogate pair `𠮟`

    const rangeKanji = rangeForAuthoredCodePointOffset(doc, 5)
    assert.equal(rangeKanji.startContainer, tKanji)
    assert.equal(rangeKanji.startOffset, 0)

    const rangeAfter = rangeForAuthoredCodePointOffset(doc, 7)
    assert.equal(rangeAfter.startContainer, tAfter)
    assert.equal(rangeAfter.startOffset, 0)

    const rangeRu = rangeForAuthoredCodePointOffset(doc, 11)
    assert.equal(rangeRu.startContainer, tNonBMP)
    assert.equal(rangeRu.startOffset, 2) // UTF-16 offset 2 right after surrogate pair
})

test('maps OPF spine index independently of filtered foliate-js sections', () => {
    const view = {
        book: {
            resources: {
                cfis: ['epubcfi(/6/2)', 'epubcfi(/6/4)', 'epubcfi(/6/6)'],
            },
            sections: [
                { cfi: 'epubcfi(/6/2)' },
                { cfi: 'epubcfi(/6/6)' }, // spine index 1 omitted!
            ],
        },
        lastLocation: { index: 1 },
    }
    assert.equal(resolveOPFSpineIndex(view, view.book.sections[1]), 2)
    assert.equal(resolveSectionIndexForOPFSpine(view, 2), 1)
    assert.equal(resolveSectionIndexForOPFSpine(view, 0), 0)
    assert.equal(resolveSectionIndexForOPFSpine(view, 1), -1)
    view.book.sections[1].cfi = 'epubcfi(/6/8)'
    assert.equal(resolveOPFSpineIndex(view, view.book.sections[1]), null)
})

test('a missing OPF slot cannot silently select another chapter', async () => {
    const view = makeView(null)
    view.book = {
        resources: { cfis: ['epubcfi(/6/2)', 'epubcfi(/6/4)', 'epubcfi(/6/6)'] },
        sections: [{ cfi: 'epubcfi(/6/2)' }, { cfi: 'epubcfi(/6/6)' }],
    }
    view.renderer.goTo = () => assert.fail('An omitted spine item has no rendered chapter')
    view.goToFraction = () => assert.fail('A missing slot has no safe percentage destination')
    view.book.sections[0].size = 100
    view.resolveNavigation = () => ({ index: 0, anchor: 0.25 })
    const location = { spineIndex: 1, authoredCodePointOffset: 4, fallbackFraction: 0.25 }
    assert.deepEqual(await navigateKOSyncLocation(() => view, location), { ok: false, mode: 'unresolved' })
})

test('an authored jump confirms the rendered range with its own relocation', async () => {
    const text = makeText('A𠮟B')
    const doc = makeDoc(makeEl('body', { children: [text] }))
    const view = makeView(doc)
    view.renderer.goTo = async ({ index, anchor }, { relocationID }) => {
        const range = anchor(doc)
        assert.equal(range.startContainer, text)
        assert.equal(range.startOffset, 1)
        assert.equal(range.endOffset, 3)
        view.lastLocation = { index, relocationID }
        return true
    }
    view.goToFraction = () => assert.fail('The exact range confirmed the destination')

    const capture = await captureKOSyncLocation(() => view)
    const location = {
        spineIndex: 0,
        authoredCodePointOffset: 1,
        fallbackFraction: 0.25,
        expectedLocationID: capture.locationID,
    }
    assert.deepEqual(await navigateKOSyncLocation(() => view, location), { ok: true, mode: 'range' })
})

test('a new relocation invalidates the captured location before any jump', async () => {
    const view = makeView(null)
    const capture = await captureKOSyncLocation(() => view)
    assert.ok(Number.isSafeInteger(capture.locationID) && capture.locationID > 0)
    assert.equal((await captureKOSyncLocation(() => view)).locationID, capture.locationID)

    view.lastLocation = { ...view.lastLocation }
    view.renderer.goTo = () => assert.fail('The captured relocation is no longer current')
    view.goToFraction = () => assert.fail('The fallback also requires the captured relocation')
    const location = {
        spineIndex: 0,
        authoredCodePointOffset: 4,
        fallbackFraction: 0.25,
        expectedLocationID: capture.locationID,
    }
    assert.deepEqual(await navigateKOSyncLocation(() => view, location), { ok: false, mode: 'superseded' })
    assert.ok((await captureKOSyncLocation(() => view)).locationID > capture.locationID)
})

test('fixed layout confirms the selected page without claiming an authored range', async () => {
    const view = makeView(null)
    view.isFixedLayout = true
    view.renderer.goTo = async (target, { requireNavigationReceipt, relocationID }) => {
        assert.deepEqual(target, { index: 0, anchor: 0 })
        assert.equal(requireNavigationReceipt, true)
        view.lastLocation = { index: 0, relocationID }
        return true
    }
    view.goToFraction = () => assert.fail('The selected page confirmed the destination')

    const location = { spineIndex: 0, authoredCodePointOffset: 4, fallbackFraction: 0.25 }
    assert.deepEqual(await navigateKOSyncLocation(() => view, location), { ok: true, mode: 'section' })
})

test('a fractional navigation without a relocation cannot complete a pull', async () => {
    const view = makeView(null)
    view.book.sections[0].size = 100
    view.resolveNavigation = () => ({ index: 0, anchor: 0.5 })
    view.goToFraction = async () => true

    const result = await navigateKOSyncLocation(() => view, { fallbackFraction: 0.25 })
    assert.deepEqual(result, { ok: false, mode: 'fraction' })
})

test('a superseded authored jump cannot start a fraction fallback', async () => {
    const view = makeView(null)
    view.renderer.goTo = async () => ({ ignored: true, reason: 'rendererNavigationSuperseded' })
    view.goToFraction = () => assert.fail('The fallback would supersede the newer navigation')

    const location = { spineIndex: 0, authoredCodePointOffset: 4, fallbackFraction: 0.25 }
    assert.deepEqual(await navigateKOSyncLocation(() => view, location), { ok: false, mode: 'superseded' })
})

test('an outgoing EPUB cannot confirm a pending pull', async () => {
    const view = makeView(null)
    let activeView = view
    const finish = Promise.withResolvers()
    view.renderer.goTo = async (_target, { relocationID }) => {
        await finish.promise
        view.lastLocation = { index: 0, relocationID }
        return true
    }
    view.goToFraction = () => assert.fail('The fallback would target the outgoing EPUB')

    const pull = navigateKOSyncLocation(() => activeView, { spineIndex: 0, fallbackFraction: 0.25 })
    activeView = makeView(null)
    finish.resolve()
    assert.deepEqual(await pull, { ok: false, mode: 'superseded' })
})

test('rejects capture during a displayed section and relocation mismatch', async () => {
    const text = makeText('Displayed chapter')
    const doc = makeDoc(makeEl('body', { children: [text] }))
    const view = makeView(doc)
    view.lastLocation = { index: 1, range: makeRange(doc, text, 0, text, 3) }

    assert.equal(await captureKOSyncLocation(() => view), null)
})

test('incomplete metrics cannot upload an invented beginning of book', async () => {
    const view = makeView(null)
    for (const fraction of [undefined, null, NaN, Infinity]) {
        view.lastLocation.fraction = fraction
        assert.equal(await captureKOSyncLocation(() => view), null)
    }
    view.lastLocation.fraction = 0
    assert.equal((await captureKOSyncLocation(() => view)).fractionalCompletion, 0)
})

test('an active reader turn blocks both capture and an incoming jump', async () => {
    const view = makeView(null)
    view.renderer.navigationInFlight = true
    view.renderer.goTo = () => assert.fail('the existing turn owns the renderer')
    view.goToFraction = () => assert.fail('no second navigation during the turn')
    assert.equal(await captureKOSyncLocation(() => view), null)
    assert.deepEqual(await navigateKOSyncLocation(() => view, { spineIndex: 0, fallbackFraction: 0.2 }),
        { ok: false, mode: 'superseded' })
})

test('captures offsets from the renderer fallback for the displayed section', async () => {
    const text = makeText('A𠮟B')
    const doc = makeDoc(makeEl('body', { children: [text] }))
    const view = makeView(doc)
    view.renderer.getVisibleRange = async () => makeRange(doc, text, 1, text, 3)

    const { locationID, ...position } = await captureKOSyncLocation(() => view)
    assert.ok(Number.isSafeInteger(locationID))
    assert.deepEqual(position, {
        spineIndex: 0,
        authoredCodePointStartOffset: 1,
        authoredCodePointEndOffset: 2,
        fractionInSection: 0.02,
        fractionalCompletion: 0.25,
    })
})

test('rejects a renderer fallback that finishes after the displayed chapter changes', async () => {
    const text = makeText('First chapter')
    const doc = makeDoc(makeEl('body', { children: [text] }))
    const view = makeView(doc)
    let resolveRange
    view.renderer.getVisibleRange = () => new Promise(resolve => { resolveRange = resolve })

    const capture = captureKOSyncLocation(() => view)
    view.renderer.displayedIndex = 1
    view.renderer.displayedDocument = makeDoc(makeEl('body', { children: [makeText('Next chapter')] }))
    resolveRange(makeRange(doc, text, 0, text, 3))

    assert.equal(await capture, null)
})

test('rejects a renderer fallback that finishes after a relocation within the chapter', async () => {
    const text = makeText('Current chapter')
    const doc = makeDoc(makeEl('body', { children: [text] }))
    const view = makeView(doc)
    let resolveRange
    view.renderer.getVisibleRange = () => new Promise(resolve => { resolveRange = resolve })

    const capture = captureKOSyncLocation(() => view)
    view.lastLocation = { ...view.lastLocation, fractionInSection: 0.5 }
    resolveRange(makeRange(doc, text, 0, text, 3))

    assert.equal(await capture, null)
})

test('chapter bookends cannot mark the whole chapter visible across multiple pages', async () => {
    const body = makeEl('body', { children: [
        makeEl('reader-sentinel', { id: 'reader-sentinel-0' }),
        makeEl('p', { children: [makeText('A𠮟B')] }),
        makeEl('reader-sentinel', { id: 'reader-sentinel-1' }),
    ] })
    const doc = makeDoc(body)
    const view = makeView(doc)
    const bookends = makeRange(doc, body, 1, body, 2)
    view.renderer.getVisibleRange = async () => bookends

    for (const metrics of [
        { fractionInSection: 0.75, pageFraction: 0.25, range: bookends },
        { fractionInSection: 0, pageFraction: 0.25 },
        { fractionInSection: 0.8, maxScrollFraction: 0.8 },
    ]) {
        view.lastLocation = { index: 0, fraction: 0.35, ...metrics }
        const capture = await captureKOSyncLocation(() => view)
        assert.equal(capture.authoredCodePointStartOffset, null)
        assert.equal(capture.authoredCodePointEndOffset, null)
        assert.equal(capture.fractionInSection, metrics.fractionInSection)
        assert.equal(capture.fractionalCompletion, 0.35)
    }

    view.lastLocation = { index: 0, fraction: 0.25, fractionInSection: 0, pageFraction: 1 }
    const single = await captureKOSyncLocation(() => view)
    assert.equal(single.authoredCodePointStartOffset, 0)
    assert.equal(single.authoredCodePointEndOffset, 3)
})

test('a collapsed body-start sentinel preserves fractional progress without exact offsets', async () => {
    const body = makeEl('body', { children: [makeText('Some text')] })
    const doc = makeDoc(body)
    const view = makeView(doc)
    const sentinel = makeRange(doc, body, 0, body, 0)
    view.lastLocation.range = sentinel
    view.renderer.getVisibleRange = async () => sentinel

    const { locationID, ...position } = await captureKOSyncLocation(() => view)
    assert.ok(Number.isSafeInteger(locationID))
    assert.deepEqual(position, {
        spineIndex: 0,
        authoredCodePointStartOffset: null,
        authoredCodePointEndOffset: null,
        fractionInSection: 0.02,
        fractionalCompletion: 0.25,
    })
})

test('counts authored code points before element boundaries and skipped publisher text', () => {
    const firstParagraph = makeEl('p', { children: [makeText('A')] })
    const secondParagraph = makeEl('p', { children: [makeText('B')] })
    const ignored = makeText('publisher script')
    const body = makeEl('body', {
        children: [firstParagraph, secondParagraph, makeEl('script', { children: [ignored] })],
    })
    const doc = makeDoc(body)

    assert.equal(authoredCodePointOffsetForPoint(doc, firstParagraph, 1), 1)
    assert.equal(authoredCodePointOffsetForPoint(doc, body, 1), 1)
    assert.equal(authoredCodePointOffsetForPoint(doc, ignored, 0), 2)
})

test('publisher structure affects edge whitespace while reader-only nodes are omitted', () => {
    const publisherText = makeText('B')
    const readerText = makeText('C')
    const body = makeEl('body', {
        children: [
            makeEl('p', {
                children: [
                    makeEl('script', { children: [makeText('ignored')] }),
                    makeText(' '),
                    makeEl('span', { children: [publisherText] }),
                ],
            }),
            makeEl('p', {
                children: [
                    makeEl('reader-sentinel', { children: [makeText('ignored')] }),
                    makeEl('ruby', {
                        classes: ['mnb-gen'],
                        children: [
                            makeEl('m-t', { children: [makeText(' ')] }),
                            makeEl('rt', { children: [makeText('ignored')] }),
                        ],
                    }),
                    makeText(' '),
                    makeEl('span', { children: [readerText] }),
                ],
            }),
        ],
    })
    const doc = makeDoc(body)

    assert.equal(authoredCodePointOffsetForPoint(doc, publisherText, 0), 1)
    assert.equal(authoredCodePointOffsetForPoint(doc, readerText, 0), 2)
})

test('handles reader-sentinel, empty mnb-kern, CDATA, rtc, mnb-gen ruby, and non-BMP ranges', () => {
    const tLead = makeText('  ')
    const tA = makeText('あ')
    const tCDATA = { nodeType: 4, nodeValue: 'い', childNodes: [] }
    const tGenBase = makeText('漢字')
    const tGenRT = makeText('かんじ')
    const tRTC = makeText('注釈')
    const tEmoji = makeText('𠮟')
    const tTrail = makeText('  ')

    const genRuby = makeEl('ruby', {
        classes: ['mnb-gen'],
        children: [
            makeEl('m-t', { children: [tGenBase] }),
            makeEl('rt', { children: [tGenRT] }),
        ],
    })
    const body = makeEl('body', {
        children: [
            makeEl('p', {
                children: [
                    tLead,
                    makeEl('reader-sentinel', { children: [makeText('SENTINEL')] }),
                    genRuby,
                    makeEl('mnb-kern'),
                    tA,
                    makeEl('rtc', { children: [tRTC] }),
                    tCDATA,
                    tEmoji,
                    tTrail,
                ],
            }),
        ],
    })
    const doc = makeDoc(body)
    // The publisher `<rtc>` contributes no text. The transparent wrappers
    // leave the initial spaces in a logical run with the generated ruby base.
    // tLead('  ') = 0..2, tGenBase('漢字') = 2..4, tA('あ') = 4..5, tCDATA('い') = 5..6, tEmoji('𠮟') = 6..7.
    assert.equal(authoredCodePointOffsetForPoint(doc, tGenBase, 0), 2)
    assert.equal(authoredCodePointOffsetForPoint(doc, tA, 0), 4)
    assert.equal(authoredCodePointOffsetForPoint(doc, tCDATA, 0), 5)
    assert.equal(authoredCodePointOffsetForPoint(doc, tEmoji, 0), 6)

    // Non-BMP surrogate pair range MUST span both UTF-16 code units (not collapsed!)
    const emojiRange = rangeForAuthoredCodePointOffset(doc, 6)
    assert.equal(emojiRange.startContainer, tEmoji)
    assert.equal(emojiRange.startOffset, 0)
    assert.equal(emojiRange.endContainer, tEmoji)
    assert.equal(emojiRange.endOffset, 2)

    // The chapter end anchors to the last authored code point.
    const endRange = rangeForAuthoredCodePointOffset(doc, 9)
    assert.equal(endRange.startContainer, tTrail)
    assert.equal(endRange.startOffset, 1)
    assert.equal(endRange.endContainer, tTrail)
    assert.equal(endRange.endOffset, 2)
    assert.equal(rangeForAuthoredCodePointOffset(doc, 10), null)
})

test('fraction fallback checks section sizes, direction and known chapter before moving', async () => {
    for (const [sizes, spine, fraction, direction, expected] of [
        [[100, 100, 100], 2, 0.2, 1, 'unresolved'],
        [[100, 100, 100], 1, 2 / 3, 1, 'unresolved'],
        [[0, 0, 0], null, 0.85, 1, 'unresolved'],
        [[100, 0, 100], 1, 0.5, 1, 'unresolved'],
        [[100, 100, 100], 1, 0.35, 1, 'direction'],
        [[100, 100, 100], 2, 0.8, 1, 'fraction'],
        [[100, 100, 100], null, 0.2, -1, 'fraction'],
    ]) {
        const view = makeView(null)
        view.renderer.displayedIndex = 1
        view.lastLocation = { index: 1, fraction: 0.4, fractionInSection: 0.1 }
        view.book.sections = sizes.map(size => ({ size }))
        const progress = new SectionProgress(view.book.sections, 1500, 1600)
        view.resolveNavigation = ({ fraction }) => {
            const [index, anchor] = progress.getSection(fraction)
            return { index, anchor }
        }
        view.renderer.goTo = async ({ anchor }, { signal }) => {
            anchor(null)
            assert.ok(signal.aborted)
            return { ignored: true, reason: 'rendererNavigationAborted' }
        }
        const calls = []
        view.goToFraction = async (f, { relocationID }) => {
            calls.push(f)
            const [index] = progress.getSection(f)
            view.lastLocation = { index, relocationID }
            view.renderer.displayedIndex = index
            return true
        }
        const result = await navigateKOSyncLocation(() => view, {
            spineIndex: spine, authoredCodePointOffset: 12, fallbackFraction: fraction,
            fallbackDirection: direction, commitID: 'fixture',
        })
        assert.deepEqual(result, { ok: expected === 'fraction', mode: expected })
        assert.deepEqual(calls, result.ok ? [fraction] : [])
        if (result.ok) assert.equal(view.lastLocation.relocationID, 'kosync-fixture')
    }
})
