import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'

const source = readFileSync(
    new URL('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url),
    'utf8',
)

function loadOrderedSeedWindow() {
    const start = source.indexOf('const orderedSeedWindowForVisibleBounds =')
    const end = source.indexOf('\nconst collectExpandedRangeSegments =', start)
    assert.ok(start > 0 && end > start, 'expected orderedSeedWindowForVisibleBounds in ebook-viewer.js')
    const snippet = source.slice(start, end)
    const context = vm.createContext({
        Map,
        Number,
        Math,
        Array,
        performance: { now: () => 0 },
        positiveBoundingClientRectForNode: node => node.rect,
    })
    return vm.runInContext(`(() => {\n${snippet}\nreturn orderedSeedWindowForVisibleBounds;\n})()`, context)
}

function loadReaderForHarvest() {
    const classStart = source.indexOf('class Reader {')
    const classEnd = source.indexOf('\n}\n', classStart)
    assert.ok(classStart > 0 && classEnd > classStart, 'expected Reader class in ebook-viewer.js')
    const readerClass = source.slice(classStart, classEnd + 3)

    const doc = {
        body: {
            dataset: { mnbTrackingEnabled: 'true' },
            style: {},
            getAttribute: () => null,
        },
        defaultView: {
            getSelection: () => ({ isCollapsed: true }),
        },
        manabi_trackedWordsInitialized: true,
        manabi_ebookTrackingInitialized: true,
        manabi_trackingModelVersion: 1,
        manabi_visibleTrackingPaintVersion: 0,
        manabi_articleReadingProgress: { readSegmentIdentifiers: [], sentenceIdentifiersRead: [] },
    }
    const renderer = {
        scrolled: false,
        pageTurnPreviewActive: false,
        navigationInFlight: false,
        snapshotPeekActive: false,
        settledSlideMetricsSnapshot: { index: 1, page: 2, pages: 6 },
        getAttribute: name => (name === 'page-turn' ? 'slide' : null),
        getContents: () => [{ doc }],
    }
    const posted = []
    const context = vm.createContext({
        Map,
        Set,
        Number,
        String,
        Array,
        Boolean,
        Promise,
        __manabiVisibleStatusHydrationActiveCount: 0,
        manabiLoadEBookURL: 'ebook://ebook/load/icloud/Books/test.epub',
        document: {
            body: {
                dataset: {},
                style: { getPropertyValue: () => '' },
                classList: { contains: () => false },
                getAttribute: () => null,
            },
            documentElement: {
                dataset: { mnbReaderRenderReady: '1' },
                style: { getPropertyValue: () => '' },
            },
            getElementById: () => null,
            querySelector: () => null,
        },
        getComputedStyle: () => ({ backgroundColor: 'rgb(255, 255, 255)' }),
        $: () => null,
        screen: { orientation: {} },
        debounce: fn => { const wrapped = (...args) => fn(...args); wrapped.cancel = () => {}; return wrapped },
        NavigationHUD: class { refreshAuxiliaryLayout() {} },
        normalizeArticleReadingProgress: v => ({ readSegmentIdentifiers: [], sentenceIdentifiersRead: [], ...v }),
        applyStoredChromeInsets() {},
        presentNativeMarkReadPending() {},
        refreshNativeMarkReadBookStateForRecovery() {},
        createNativeMarkReadRequestCoordinator: () => ({ cancelAll() {} }),
        addEventListener() {},
        removeEventListener() {},
        isDocumentLike: value => value === doc,
        getPrimaryRendererContent: () => ({ doc }),
        getNativeSlideControllerBridge: () => ({ postMessage: msg => posted.push(msg) }),
    })
    context.window = context
    const Reader = vm.runInContext(`(() => {\n${readerClass}\nreturn Reader;\n})()`, context)
    const reader = new Reader()
    reader.view = { renderer }
    reader.navHUD = { hideNavigationDueToScroll: false }
    reader.bookEndcap = { visible: false }
    return { reader, doc, context, posted }
}

test('orderedSeedWindowForVisibleBounds finds first and last vertical-rl segments across columns', () => {
    const orderedSeedWindowForVisibleBounds = loadOrderedSeedWindow()
    // Simulate a 3-page vertical-rl chapter where pages progress right-to-left:
    // Page 1 (before): x in [400, 800]
    // Page 2 (visible): x in [0, 400], 5 columns running right-to-left (x=360 down to x=20)
    // Page 3 (after): x in [-400, 0]
    const segments = []
    for (let i = 0; i < 10; i++) {
        segments.push({ id: `p1-${i}`, rect: { left: 780 - i * 35, right: 795 - i * 35, top: 60, bottom: 120 } })
    }
    // Page 2: first segment at right edge (x=370), overhanging ruby segment in col 2 (bottom/top),
    // last segment at left edge (x=10)
    segments.push({ id: 'p2-first', rect: { left: 370, right: 390, top: 60, bottom: 120 } })
    segments.push({ id: 'p2-ruby-overhang-bottom', rect: { left: 300, right: 320, top: 820, bottom: 860 } })
    segments.push({ id: 'p2-mid', rect: { left: 200, right: 220, top: 200, bottom: 260 } })
    segments.push({ id: 'p2-ruby-overhang-top', rect: { left: 100, right: 120, top: -10, bottom: 10 } })
    segments.push({ id: 'p2-last', rect: { left: 10, right: 30, top: 650, bottom: 720 } })
    for (let i = 0; i < 10; i++) {
        segments.push({ id: `p3-${i}`, rect: { left: -30 - i * 35, right: -15 - i * 35, top: 60, bottom: 120 } })
    }

    const visibleBounds = { left: 0, top: 20, right: 400, bottom: 800 }
    const result = orderedSeedWindowForVisibleBounds(segments, visibleBounds, {
        margin: 0,
        horizontalRTL: true,
        horizontalAxisPrimary: true,
    })

    const ids = result.segmentNodes.map(node => node.id)
    assert.ok(ids.includes('p2-first'), 'must include first vertical-rl sentence on page')
    assert.ok(ids.includes('p2-mid'), 'must include middle vertical-rl sentence on page')
    assert.ok(ids.includes('p2-last'), 'must include last vertical-rl sentence on page')
})

test('canRunSilentSnapshotHarvest blocks while hydrationInFlight and updates signature on paint version bump', () => {
    const { reader, doc, context, posted } = loadReaderForHarvest()

    context.__manabiVisibleStatusHydrationActiveCount = 1
    const blocked = reader.canRunSilentSnapshotHarvest()
    assert.equal(blocked.ok, false)
    assert.equal(blocked.reason, 'hydrationInFlight')
    reader.notifyNativeSlideStateReady('relocate')
    assert.equal(posted.length, 0, 'stateReady must not post while visible status hydration is in flight')

    context.__manabiVisibleStatusHydrationActiveCount = 0
    const before = reader.canRunSilentSnapshotHarvest()
    assert.equal(before.ok, true)

    doc.manabi_visibleTrackingPaintVersion = 1
    const after = reader.canRunSilentSnapshotHarvest()
    assert.equal(after.ok, true)
    assert.notEqual(
        after.trackingSignature,
        before.trackingSignature,
        'visibleTrackingPaintVersion bump must invalidate previous snapshot trackingSignature',
    )

    reader.notifyNativeSlideStateReady('visibleStatusHydrated')
    assert.equal(posted.length, 1)
    assert.equal(posted[0].trackingSignature, after.trackingSignature)

    // Per-document active count isolates a new chapter even if a leaked global counter is non-zero.
    context.__manabiVisibleStatusHydrationActiveCount = 2
    doc.__manabiVisibleStatusHydrationActiveCount = 0
    assert.equal(reader.canRunSilentSnapshotHarvest().ok, true)
    doc.__manabiVisibleStatusHydrationActiveCount = 1
    assert.equal(reader.canRunSilentSnapshotHarvest().reason, 'hydrationInFlight')
})

test('server-prepainted ebook keeps stable snapshot signature across no-op tracking init until paint version bumps', () => {
    const { reader, doc } = loadReaderForHarvest()
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.body.dataset.mnbTrackingEnabled = ''
    doc.manabi_trackedWordsInitialized = false
    doc.manabi_ebookTrackingInitialized = false
    doc.manabi_trackingModelVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0

    const initial = reader.canRunSilentSnapshotHarvest()
    assert.equal(initial.ok, true)

    // Initial JS bootstrap (0 -> 1) with zero visual diff must not invalidate slide snapshots.
    doc.body.dataset.mnbTrackingEnabled = 'true'
    doc.manabi_trackedWordsInitialized = true
    doc.manabi_ebookTrackingInitialized = true
    doc.manabi_trackingModelVersion = 1
    const afterNoopPrime = reader.canRunSilentSnapshotHarvest()
    assert.equal(afterNoopPrime.trackingSignature, initial.trackingSignature)

    // Subsequent model mutation (1 -> 2) must invalidate even when current page paint version is unchanged.
    doc.manabi_trackingModelVersion = 2
    const afterModelChange = reader.canRunSilentSnapshotHarvest()
    assert.notEqual(afterModelChange.trackingSignature, initial.trackingSignature)

    // Explicitly disabling tracking must not be masked by server prepaint.
    doc.manabi_trackingModelVersion = 1
    doc.body.dataset.mnbTrackingEnabled = 'false'
    const afterTrackingDisabled = reader.canRunSilentSnapshotHarvest()
    assert.notEqual(afterTrackingDisabled.trackingSignature, initial.trackingSignature)

    // Actual visual highlight change must still invalidate slide snapshots.
    doc.body.dataset.mnbTrackingEnabled = 'true'
    doc.manabi_visibleTrackingPaintVersion = 1
    const afterPaintChange = reader.canRunSilentSnapshotHarvest()
    assert.notEqual(afterPaintChange.trackingSignature, initial.trackingSignature)

    // Presentation signature must track highlights enabled, status filter, and subscription preview page.
    const basePres = reader.canRunSilentSnapshotHarvest().presentationSignature
    doc.body.dataset.mnbTrackingHighlightsEnabled = 'false'
    assert.notEqual(reader.canRunSilentSnapshotHarvest().presentationSignature, basePres)
    doc.body.dataset.mnbTrackingHighlightsEnabled = ''
    doc.body.dataset.mnbStatusFilter = 'learning'
    assert.notEqual(reader.canRunSilentSnapshotHarvest().presentationSignature, basePres)
    doc.body.dataset.mnbStatusFilter = ''
    doc.body.dataset.mnbEbookSubscriptionPreviewPage = 'true'
    assert.notEqual(reader.canRunSilentSnapshotHarvest().presentationSignature, basePres)
})

test('beginSilentSnapshotPeek clears stale suppression on early failure and endSilentSnapshotPeek restores all tracking segment sets', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const attrs = new Map()
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
    doc.body.removeAttribute = name => attrs.delete(name)
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    doc.querySelectorAll = () => []
    doc.body.querySelectorAll = () => []

    const initialStatusSet = new Set(['seg-status-1'])
    const initialVisualSet = new Set(['seg-visual-1'])
    const initialJLPTSet = new Set(['seg-jlpt-1'])
    const refreshCalls = []
    doc.defaultView = {
        Set,
        getSelection: () => ({ isCollapsed: true }),
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: (navHidden, opts) => {
            refreshCalls.push({ navHidden, opts })
            return { previousTransitionSuppressed: false }
        },
    }
    doc.defaultView.__manabiVisibleTrackingStatusSegments = initialStatusSet
    doc.defaultView.__manabiVisibleTrackingVisualStatusSegments = initialVisualSet
    doc.defaultView.__manabiVisibleJLPTLevelSegments = initialJLPTSet

    const pendingRafs = []
    let pauseRafs = false
    context.requestAnimationFrame = cb => {
        if (pauseRafs) {
            pendingRafs.push(cb)
            return pendingRafs.length
        }
        queueMicrotask(cb)
        return 1
    }
    context.setTimeout = fn => { fn(); return 1 }
    context.clearTimeout = () => {}
    context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [{ id: 'seg-peek' }] })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {
        doc.defaultView.__manabiVisibleTrackingStatusSegments = new Set(['seg-peek-status'])
        doc.defaultView.__manabiVisibleTrackingVisualStatusSegments = new Set(['seg-peek-visual'])
        doc.defaultView.__manabiVisibleJLPTLevelSegments = new Set(['seg-peek-jlpt'])
    }

    let finishSuppressionCalls = 0
    let failNextPeek = false
    reader.view.renderer.beginSnapshotPeek = page => {
        if (failNextPeek) return { ok: false, reason: 'invalidPage' }
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 6 }
    }
    reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
        if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        finishSuppressionCalls += 1
        reader.view.renderer.snapshotPeekActive = false
    }

    // 1. Run a full peek -> end cycle and verify all 3 segment sets are restored.
    const beginResult = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(beginResult.ok, true)
    // Simulate peek hydration mutating all three segment sets.
    doc.defaultView.__manabiVisibleTrackingStatusSegments = new Set(['seg-peek-status'])
    doc.defaultView.__manabiVisibleTrackingVisualStatusSegments = new Set(['seg-peek-visual'])
    doc.defaultView.__manabiVisibleJLPTLevelSegments = new Set(['seg-peek-jlpt'])

    // Start endSilentSnapshotPeek, which pauses across 2 rAFs with snapshotPeekSavedState == null.
    pauseRafs = true
    const endPromise = reader.endSilentSnapshotPeek()
    assert.deepEqual([...doc.defaultView.__manabiVisibleTrackingStatusSegments], ['seg-status-1'])
    assert.deepEqual([...doc.defaultView.__manabiVisibleTrackingVisualStatusSegments], ['seg-visual-1'])
    assert.deepEqual([...doc.defaultView.__manabiVisibleJLPTLevelSegments], ['seg-jlpt-1'])
    assert.equal(reader.view.renderer.snapshotPeekActive, true)

    // 2. While endSilentSnapshotPeek is still inside its 2-rAF tail, a failing beginSilentSnapshotPeek
    // bumps generation (cancelling endSilentSnapshotPeek's tail) and MUST still clear suppression.
    failNextPeek = true
    const failedBegin = await reader.beginSilentSnapshotPeek({ page: 99, simulatedNavHidden: true })
    assert.equal(failedBegin.ok, false)
    assert.equal(finishSuppressionCalls, 1)
    assert.equal(reader.view.renderer.snapshotPeekActive, false)
    assert.equal(refreshCalls.at(-1)?.opts?.source, 'snapshot-peek-restore-flag')
    assert.equal(refreshCalls.at(-1)?.opts?.suppressTransition, false)

    pauseRafs = false
    while (pendingRafs.length > 0) {
        pendingRafs.shift()()
        await Promise.resolve()
    }
    await endPromise
})

test('prepareVisibleSegmentsResult replaces renderabilityOnly bootstrap with real segment metadata', () => {
    const start = source.indexOf('const prepareVisibleSegmentsResult =')
    const end = source.indexOf('\nconst visibleSegmentPreparedEntrySignature =', start)
    assert.ok(start > 0 && end > start, 'expected prepareVisibleSegmentsResult in ebook-viewer.js')
    const snippet = source.slice(start, end)
    const realBootstrap = {
        renderabilityOnly: false,
        byID: new Map([['seg-1', { j: [12345] }]]),
    }
    const preparedCalls = []
    const context = vm.createContext({
        Array,
        Boolean,
        segmentMetadataBootstrap: () => realBootstrap,
        prepareVisibleSegmentItem: (item, bootstrap) => {
            preparedCalls.push(bootstrap)
            item.primaryEntryIDs = bootstrap.byID.get(item.node.id)?.j ?? []
        },
    })
    const prepareVisibleSegmentsResult = vm.runInContext(
        `(() => {\n${snippet}\nreturn prepareVisibleSegmentsResult;\n})()`,
        context,
    )
    const result = {
        visibleSegments: [{ node: { id: 'seg-1', ownerDocument: {} } }],
        segmentMetadataBootstrap: { renderabilityOnly: true, byID: new Map() },
        preparedVisiblePayload: true,
    }
    prepareVisibleSegmentsResult(result, {})
    assert.equal(result.segmentMetadataBootstrap, realBootstrap)
    assert.deepEqual(result.visibleSegments[0].primaryEntryIDs, [12345])
    assert.equal(preparedCalls.length, 1)
})
