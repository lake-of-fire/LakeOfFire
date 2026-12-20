import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'
import { visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-mark-read-selection.js'

// Execute the complete production page-state builder. Visibility and the native
// sidecar are explicit inputs; no second read-coverage algorithm is modeled.
const source = readFileSync(new URL(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url
), 'utf8')
const normalizationStart = source.indexOf('const normalizeArticleReadingProgress = ')
const normalizationEnd = source.indexOf('const sentenceIdentifierForNode = ', normalizationStart)
const builderStart = source.indexOf('const buildVisiblePageTrackingStates = ')
const builderEnd = source.indexOf('const isZip = ', builderStart)
if (normalizationStart < 0 || normalizationEnd < 0 || builderStart < 0 || builderEnd < 0) {
    throw new Error('Missing production page-state declarations')
}
const buildStates = vm.runInNewContext(
    source.slice(normalizationStart, normalizationEnd)
        + source.slice(builderStart, builderEnd)
        + '\nbuildVisiblePageTrackingStates', {
        visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead,
        stableEbookSegmentIdentityVersion: 1,
        segmentEntryIDsForMetadata: (metadata, lexicon) =>
            lexicon === 'jmdict' ? metadata.j : metadata.n,
        collectVisibleSegmentNodesFromRange() { throw new Error('Unexpected DOM visibility scan') },
        segmentMetadataBootstrap() { throw new Error('Unexpected sidecar reconstruction') },
    }
)

const nameA = { i: 'runtime-a', sid: 'stable-a', sentenceID: 'sentence-name', j: [], n: [456], ns: '名前', x: '名前' }
const nameB = { i: 'runtime-b', sid: 'stable-b', sentenceID: 'sentence-name', j: [], n: [789], ns: '氏名', x: '氏名' }
const word = { i: 'runtime-c', sid: 'stable-c', sentenceID: 'sentence-word', j: [123], n: [], s: '言葉', x: '言葉' }

function page(visibleMetadata, progress, { renderedSentenceID = null, offer = null } = {}) {
    const metadata = [nameA, nameB, word]
    const bootstrap = {
        byID: new Map(metadata.flatMap(item => [[item.i, item], [item.sid, item]])),
        segmentIDsBySentenceID: new Map([
            ['sentence-name', [nameA.i, nameB.i]],
            ['sentence-word', [word.i]],
        ]),
        sentenceArchive: new Map(),
    }
    const doc = { body: { dataset: { mnbNativeSidecarContentFingerprint: 'native-fingerprint' } },
        location: { href: 'ebook://fixture/chapter.xhtml' } }
    return buildStates(doc, progress, null, {
        segmentMetadataBootstrap: bootstrap,
        visibleSegments: visibleMetadata.map(item => ({
            segmentIdentifier: item.sid,
            segmentIdentifierAliases: [item.sid, item.i],
            sentenceIdentifier: renderedSentenceID ?? item.sentenceID,
        })),
        viewportWidth: 600, viewportHeight: 800,
        totalSegmentCount: metadata.length, hiddenTooltipCount: 0,
        missingIdentifierCount: 0, outOfViewportCount: 0,
    }, offer?.(doc)).states[0]
}

test('native sentence-only name support presents Read without inventing segment support', () => {
    // The native Book presentation intentionally publishes this shape after a
    // format-1 JMnedict-only Mark: sentence support with no vocabulary segments.
    const progress = { readSegmentIdentifiers: [], sentenceIdentifiersRead: ['sentence-name'] }
    const state = page([nameA, nameB], progress)
    assert.equal(state.isRead, true)
    assert.equal(state.shortLabel, 'Read')
    assert.equal(state.unreadVisibleSegmentCount, 0)
    assert.equal(state.hasAnyMarkedReadContent, true)
    assert.equal(state.payload.segments.length, 0)
    assert.equal(state.payload.sentenceIdentifiers.length, 0)
    assert.deepEqual(progress.readSegmentIdentifiers, [])
})

test('sentence and segment support jointly cover the visible page', () => {
    const state = page([nameA, word], {
        readSegmentIdentifiers: [word.sid], sentenceIdentifiersRead: ['sentence-name'],
    })
    assert.equal(state.isRead, true)
    assert.equal(state.unreadVisibleSegmentCount, 0)
})

test('a split sentence remains Read on either page fragment', () => {
    const progress = { readSegmentIdentifiers: [], sentenceIdentifiersRead: ['sentence-name'] }
    for (const fragment of [[nameA], [nameB]]) {
        const state = page(fragment, progress)
        assert.equal(state.isRead, true)
        assert.equal(state.visibleSegmentCount, 1)
        assert.equal(state.payload.segments.length, 0)
    }
})

test('unrelated sentence support cannot mark the visible sentence read', () => {
    const state = page([nameA], {
        readSegmentIdentifiers: [], sentenceIdentifiersRead: ['sentence-word'],
    })
    assert.equal(state.isRead, false)
    assert.equal(state.unreadVisibleSegmentCount, 1)
    assert.deepEqual(Array.from(state.payload.segments, segment => segment.stableSegmentID), [nameA.sid])
    assert.equal(state.payload.sentenceIdentifiers.length, 0)
})

test('native sidecar sentence identity owns coverage rather than rendered sentence attributes', () => {
    const progress = { readSegmentIdentifiers: [], sentenceIdentifiersRead: ['sentence-name'] }
    assert.equal(page([nameA], progress, { renderedSentenceID: 'unrelated-rendered-sentence' }).isRead, true)
    assert.equal(page([word], progress, { renderedSentenceID: 'sentence-name' }).isRead, false)
})

test('a read segment does not invent completion for the unseen sentence remainder', () => {
    const progress = { readSegmentIdentifiers: [nameA.sid], sentenceIdentifiersRead: [] }
    assert.equal(page([nameA], progress).isRead, true)
    const remainder = page([nameB], progress)
    assert.equal(remainder.isRead, false)
    assert.deepEqual(Array.from(remainder.payload.segments, segment => segment.stableSegmentID), [nameB.sid])
    assert.equal(remainder.payload.sentenceIdentifiers.length, 0)
})

test('withdrawn sentence support restores Mark Read on the next native projection', () => {
    const marked = page([nameA], { readSegmentIdentifiers: [], sentenceIdentifiersRead: ['sentence-name'] })
    assert.equal(marked.isRead, true)
    const unmarked = page([nameA], { readSegmentIdentifiers: [], sentenceIdentifiersRead: [] })
    assert.equal(unmarked.isRead, false)
    assert.equal(unmarked.shortLabel, 'Mark Read')
    assert.equal(unmarked.hasAnyMarkedReadContent, false)
    assert.equal(unmarked.payload.segments.length, 1)
})

test('a partially read page submits only uncovered sidecar segments', () => {
    for (const [progress, expected] of [
        [{ readSegmentIdentifiers: [nameA.i] }, [nameB.sid, word.sid]],
        [{ readSegmentIdentifiers: [word.sid] }, [nameA.sid, nameB.sid]],
        [{ sentenceIdentifiersRead: ['sentence-name'] }, [word.sid]],
    ]) {
        const state = page([nameA, nameB, word], progress)
        assert.equal(state.isRead, false)
        assert.equal(state.unreadVisibleSegmentCount, expected.length)
        assert.deepEqual(Array.from(state.payload.segments, segment => segment.stableSegmentID), expected)
        assert.equal(state.payload.sentenceIdentifiers.length, 0)
    }
})

test('Unmark matches the exact native page, owner, fingerprint, revision and deadline', () => {
    const progress = { readSegmentIdentifiers: [nameA.sid, nameB.sid],
        manualSupportRevision: 'r', manualOverlayUnmarkEnabled: true }
    const offer = doc => ({ document: doc, stableIdentityVersion: 1,
        nativeSidecarContentFingerprint: 'native-fingerprint', manualSupportRevision: 'r',
        segments: [{ stableSegmentID: nameA.sid }], stableSegmentIDSet: new Set([nameA.sid]),
        sentenceIdentifiers: [], expiresAtMs: Date.now() + 60000 })
    const allowed = page([nameA], progress, { offer })
    assert.equal(allowed.canUnmark, true)
    assert.equal(allowed.unmarkPayload.desiredState, 'unmarked')
    assert.equal(allowed.unmarkPayload.expectedManualSupportRevision, 'r')
    assert.deepEqual(allowed.unmarkPayload.segments, [{ stableSegmentID: nameA.sid }])
    for (const unavailable of [
        page([nameA], progress),
        page([nameB], progress, { offer }),
        page([nameA, nameB], progress, { offer }),
        page([nameA], { ...progress, articleMarkedAsFinished: true }, { offer }),
        page([nameA], { ...progress, manualOverlayUnmarkEnabled: false }, { offer }),
        page([nameA], { ...progress, manualSupportRevision: 'successor' }, { offer }),
        page([nameA], progress, { offer: () => offer({}) }),
        page([nameA], progress, { offer: doc => ({ ...offer(doc), expiresAtMs: 0 }) }),
        page([nameA], progress, { offer: doc => ({ ...offer(doc), nativeSidecarContentFingerprint: 'other' }) }),
    ]) {
        assert.equal(unavailable.canUnmark, false)
        assert.equal(unavailable.unmarkPayload, null)
    }
})

test('a partial page matches all its visible subjects while Undo targets only the new mark', () => {
    const mixed = page([nameA, nameB], { readSegmentIdentifiers: [nameA.sid] })
    assert.deepEqual(Array.from(mixed.visibleStableSegmentIDs), [nameA.sid, nameB.sid])
    const offer = doc => ({
        ...mixed.payload, document: doc, manualSupportRevision: 'r', expiresAtMs: Date.now() + 60000,
        stableSegmentIDSet: new Set(mixed.visibleStableSegmentIDs),
    })
    const progress = { readSegmentIdentifiers: [nameA.sid, nameB.sid],
        manualSupportRevision: 'r', manualOverlayUnmarkEnabled: true }
    const state = page([nameA, nameB], progress, { offer })
    assert.equal(state.canUnmark, true)
    assert.deepEqual(Array.from(state.unmarkPayload.segments, item => item.stableSegmentID), [nameB.sid])
    assert.equal(page([nameB], progress, { offer }).canUnmark, false)
})

// A Foliate range or expanded seed can span several columns. Run the actual
// window measurement and state builder with each of those columns in view.
const measureWindow = vm.runInNewContext(
    source.slice(source.indexOf('const rectHasPositiveFiniteSize = '), source.indexOf('const viewportBoundsForReaderDocument = '))
        + source.slice(source.indexOf('const measureVisibleSegmentsInWindow = '), source.indexOf('const mergeMeasuredVisibleSegments = '))
        + '\nmeasureVisibleSegmentsInWindow', {
        performance, manabiReaderSentenceSelector: 'm-s',
        segmentMetadataForNode: node => node.metadata,
        segmentIdentifierForNode: node => node.metadata.sid,
        segmentIdentifierAliasesForNode: node => [node.metadata.i, node.metadata.sid],
        sentenceIdentifierForNode: () => null,
    }
)
const box = (left, width = 20) => ({ left, right: left + width, top: 20, bottom: 40, width, height: 20 })
const fragment = (metadata, ...rects) => ({
    metadata, closest: () => null,
    getClientRects: () => rects,
    getBoundingClientRect: () => box(rects[0].left, rects.at(-1).right - rects[0].left),
})
const column = left => ({ left, right: left + 320, top: 0, bottom: 400 })

for (const includeClientRects of [true, false]) {
    test(`page Mark excludes expanded neighbors and leaves the next column unread (rects ${includeClientRects})`, () => {
        const nodes = [fragment(nameA, box(10)), fragment(nameB, box(50)), fragment(word, box(330))]
        const visible = left => Array.from(measureWindow(nodes, null, column(left), {
            assumeInVisibleRange: true, includeClientRects,
        }).visibleSegments, item => item.segmentMetadata)
        assert.deepEqual(visible(0), [nameA, nameB])
        assert.deepEqual(visible(320), [word])
        assert.deepEqual(visible(-320), [])
        const marked = page(visible(0), {})
        const progress = { readSegmentIdentifiers: Array.from(marked.payload.segments, segment => segment.stableSegmentID) }
        assert.equal(page(visible(320), progress).isRead, false)
        assert.equal(page(visible(0), progress).isRead, true)
    })
    test(`a split inline cannot mark the empty column between its fragments (rects ${includeClientRects})`, () => {
        const node = fragment(word, box(-60), box(350))
        const visible = bounds => measureWindow([node], null, bounds, {
            assumeInVisibleRange: true, includeClientRects,
        }).visibleSegments
        assert.equal(visible(column(0)).length, 0)
        assert.equal(visible(column(320))[0].rect.left, 350)
        assert.equal(visible(null).length, 0)
    })
}
