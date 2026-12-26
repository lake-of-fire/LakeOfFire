import { PageMarkAdvance } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-page-mark-advance.js'
import { NativeSlidePaintGate } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-slide-paint.js'
import { statusHydrationRadius } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-status-hydration.js'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'
import { NavigationHUD } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer-nav.js'
import { visibleMarkReadSegmentIsRead, visibleMarkReadSidecarSelection } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-mark-read-selection.js'
import { isLookupPresented } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/lookup-interaction-state.js'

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
    const readerClass = source.slice(classStart, classEnd) + `
        setUndoOffer(offer) { this.#recentPageMarkUndoOffer = offer }
        queuePageProgress(message) { this.#postUpdateReadingProgressMessage(message) }
        advanceRelocation() { this.#relocateSequence++ }
        publishLiveReadMarker(isRead) { this.#updatePageReadMarker('producer-ready', { isRead }) }
    }`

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
        NativeSlidePaintGate, statusHydrationRadius, PageMarkAdvance, isLookupPresented,
        Map,
        Set,
        Number,
        String,
        Array,
        Boolean,
        Promise,
        MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS: false,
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
        visibleMarkReadSegmentIsRead, visibleMarkReadSidecarSelection,
        orderedSegmentNodesForDocument: () => ({ nodes: [{}] }),
        viewportBoundsForReaderDocument: () => ({ visibleBounds: { left: 0, top: 0, right: 390, bottom: 844 } }),
        rectHasPositiveFiniteSize: rect => rect.width > 0 && rect.height > 0,
        rectIntersectsBounds: (rect, bounds) => rect.left < bounds.right && rect.right > bounds.left
            && rect.top < bounds.bottom && rect.bottom > bounds.top,
        segmentMetadataBootstrap: () => null,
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
    vm.runInContext(source.slice(source.indexOf('const matchesVisiblePageUndoOffer ='), source.indexOf('const isZip =')), context)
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

test('idle capture follows live marker and highlight paint, not the nominal end of the fade', () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const before = reader.canRunSilentSnapshotHarvest()
    assert.equal(before.ok, true)
    const marker = { playState: 'running', transitionProperty: 'opacity' }
    for (const axis of ['top', 'side']) {
        context.document.getElementById = id => id === 'page-read-marker-' + axis
            ? { getAnimations: () => [marker] } : null
        assert.equal(reader.canRunSilentSnapshotHarvest().reason, 'paintInFlight')
    }
    marker.playState = 'finished'
    const fade = { playState: 'running', transitionProperty: '--mnb-seg-nav-color' }
    doc.getAnimations = () => [fade, { playState: 'running', transitionProperty: 'transform' }]
    assert.equal(reader.canRunSilentSnapshotHarvest().reason, 'paintInFlight')
    fade.playState = 'finished'
    assert.equal(reader.canRunSilentSnapshotHarvest().ok, true, 'unrelated animations must not starve the cache')
    context.document.body.getAttribute = key => key === 'data-page-read-marker-read' ? 'true' : null
    const marked = reader.canRunSilentSnapshotHarvest()
    assert.notEqual(marked.stationaryPaint, before.stationaryPaint)
    assert.equal(reader.canRunSilentSnapshotHarvest().stationaryPaint, marked.stationaryPaint)
    reader.advanceRelocation()
    assert.notEqual(reader.canRunSilentSnapshotHarvest().stationaryPaint, marked.stationaryPaint)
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
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0

    const initial = reader.canRunSilentSnapshotHarvest()
    assert.equal(initial.ok, true)

    // Multi-step cold-open JS bootstrap (0 -> 1 -> 2 -> 3 across prime, tracked-words batch, and kanji init)
    // with zero non-bootstrap mutations must not invalidate slide snapshots.
    doc.body.dataset.mnbTrackingEnabled = 'true'
    doc.manabi_trackedWordsInitialized = true
    doc.manabi_ebookTrackingInitialized = true
    doc.manabi_trackingModelVersion = 1
    assert.equal(reader.canRunSilentSnapshotHarvest().trackingSignature, initial.trackingSignature)
    doc.manabi_trackingModelVersion = 2
    assert.equal(reader.canRunSilentSnapshotHarvest().trackingSignature, initial.trackingSignature)
    doc.manabi_trackingModelVersion = 3
    assert.equal(reader.canRunSilentSnapshotHarvest().trackingSignature, initial.trackingSignature)

    // First real non-bootstrap mutation (0 -> 1) must invalidate immediately even when paint version is unchanged.
    doc.manabi_trackingMutationVersion = 1
    const afterMutation = reader.canRunSilentSnapshotHarvest()
    assert.notEqual(afterMutation.trackingSignature, initial.trackingSignature)

    // Explicitly disabling tracking must not be masked by server prepaint.
    doc.manabi_trackingMutationVersion = 0
    doc.body.dataset.mnbTrackingEnabled = 'false'
    const afterTrackingDisabled = reader.canRunSilentSnapshotHarvest()
    assert.notEqual(afterTrackingDisabled.trackingSignature, initial.trackingSignature)

    // Actual visual highlight change must still invalidate slide snapshots.
    doc.body.dataset.mnbTrackingEnabled = 'true'
    doc.manabi_visibleTrackingPaintVersion = 1
    const afterPaintChange = reader.canRunSilentSnapshotHarvest()
    assert.notEqual(afterPaintChange.trackingSignature, initial.trackingSignature)

    // Without server prepaint, trackingModelVersion remains authoritative.
    doc.getElementById = () => null
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.manabi_trackingModelVersion = 1
    const nonPrepaintBase = reader.canRunSilentSnapshotHarvest().trackingSignature
    doc.manabi_trackingModelVersion = 2
    assert.notEqual(reader.canRunSilentSnapshotHarvest().trackingSignature, nonPrepaintBase)
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)

    // Presentation signature must track highlights enabled, status filter, and subscription active state,
    // while ignoring per-page mnbEbookSubscriptionPreviewPage so unsubscribed users don't purge on page 1 <-> 2 turns.
    const bodyAttrs = new Map()
    doc.body.getAttribute = name => bodyAttrs.get(name) ?? null
    const basePres = reader.canRunSilentSnapshotHarvest().presentationSignature
    doc.body.dataset.mnbTrackingHighlightsEnabled = 'false'
    assert.notEqual(reader.canRunSilentSnapshotHarvest().presentationSignature, basePres)
    doc.body.dataset.mnbTrackingHighlightsEnabled = ''
    doc.body.dataset.mnbStatusFilter = 'learning'
    assert.notEqual(reader.canRunSilentSnapshotHarvest().presentationSignature, basePres)
    doc.body.dataset.mnbStatusFilter = ''
    doc.body.dataset.mnbEbookSubscriptionPreviewPage = 'true'
    assert.equal(reader.canRunSilentSnapshotHarvest().presentationSignature, basePres)
    doc.body.dataset.mnbEbookSubscriptionPreviewPage = ''
    bodyAttrs.set('data-mnb-subscription-is-active', 'true')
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

    // 0. When pre-peek tracking segment sets are undefined, endSilentSnapshotPeek must delete
    // peek-populated sets instead of leaving peeked-page IDs leaked on docWin.
    delete doc.defaultView.__manabiVisibleTrackingStatusSegments
    delete doc.defaultView.__manabiVisibleTrackingVisualStatusSegments
    delete doc.defaultView.__manabiVisibleJLPTLevelSegments
    const coldBegin = await reader.beginSilentSnapshotPeek({ page: 2, simulatedNavHidden: true })
    assert.equal(coldBegin.ok, true)
    assert.deepEqual([...doc.defaultView.__manabiVisibleTrackingStatusSegments], ['seg-peek-status'])
    assert.deepEqual([...doc.defaultView.__manabiVisibleTrackingVisualStatusSegments], ['seg-peek-visual'])
    assert.deepEqual([...doc.defaultView.__manabiVisibleJLPTLevelSegments], ['seg-peek-jlpt'])
    await reader.endSilentSnapshotPeek()
    assert.equal(doc.defaultView.__manabiVisibleTrackingStatusSegments, undefined)
    assert.equal(doc.defaultView.__manabiVisibleTrackingVisualStatusSegments, undefined)
    assert.equal(doc.defaultView.__manabiVisibleJLPTLevelSegments, undefined)
    assert.equal('__manabiVisibleTrackingStatusSegments' in doc.defaultView, false)
    assert.equal('__manabiVisibleTrackingVisualStatusSegments' in doc.defaultView, false)
    assert.equal('__manabiVisibleJLPTLevelSegments' in doc.defaultView, false)
    finishSuppressionCalls = 0
    refreshCalls.length = 0

    // 1. Run a full peek -> end cycle with pre-existing sets and verify all 3 are restored.
    doc.defaultView.__manabiVisibleTrackingStatusSegments = initialStatusSet
    doc.defaultView.__manabiVisibleTrackingVisualStatusSegments = initialVisualSet
    doc.defaultView.__manabiVisibleJLPTLevelSegments = initialJLPTSet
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

    // 2. While endSilentSnapshotPeek is still inside its 2-rAF paint fence, a failing
    // beginSilentSnapshotPeek MUST NOT prematurely clear suppression or re-enable transitions;
    // endSilentSnapshotPeek's own 2-rAF tail finishes and flushes deferred work cleanly.
    const invalidated = []
    context.manabiInvalidateEBookSlideSnapshots = (reason, reschedule) => {
        invalidated.push({ reason, reschedule })
    }
    context.__manabiDeferredEBookSlideInvalidation = { reason: 'tracking-change', reschedule: true }
    failNextPeek = true
    const failedBegin = await reader.beginSilentSnapshotPeek({ page: 99, simulatedNavHidden: true })
    assert.equal(failedBegin.ok, false)
    assert.equal(finishSuppressionCalls, 0)
    assert.equal(reader.view.renderer.snapshotPeekActive, true)
    assert.equal(refreshCalls.at(-1)?.opts?.source, 'snapshot-peek-restore')
    assert.equal(refreshCalls.at(-1)?.opts?.suppressTransition, true)

    pauseRafs = false
    while (pendingRafs.length > 0) {
        pendingRafs.shift()()
        await Promise.resolve()
    }
    await endPromise
    assert.equal(finishSuppressionCalls, 1)
    assert.equal(reader.view.renderer.snapshotPeekActive, false)
    assert.equal(refreshCalls.at(-1)?.opts?.source, 'snapshot-peek-restore-flag')
    assert.equal(refreshCalls.at(-1)?.opts?.suppressTransition, false)
    assert.equal(context.__manabiDeferredEBookSlideInvalidation, null)
    assert.deepEqual(invalidated, [{ reason: 'tracking-change', reschedule: true }])

    // 3. When no endSilentSnapshotPeek tail is pending, an orphaned stale suppression is still
    // cleared immediately on a failing beginSilentSnapshotPeek.
    reader.view.renderer.snapshotPeekActive = true
    const orphanedFailedBegin = await reader.beginSilentSnapshotPeek({ page: 99, simulatedNavHidden: true })
    assert.equal(orphanedFailedBegin.ok, false)
    assert.equal(finishSuppressionCalls, 2)
    assert.equal(reader.view.renderer.snapshotPeekActive, false)

    // 4. Overlapping back-to-back endSilentSnapshotPeek() calls must still restore transition
    // suppression via the primary renderer content window even though the second call sees saved === null.
    failNextPeek = false
    finishSuppressionCalls = 0
    refreshCalls.length = 0
    const overlapBegin = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(overlapBegin.ok, true)
    assert.equal(refreshCalls.at(-1)?.opts?.suppressTransition, true)

    pauseRafs = true
    const firstEnd = reader.endSilentSnapshotPeek()
    const secondEnd = reader.endSilentSnapshotPeek()
    pauseRafs = false
    while (pendingRafs.length > 0) {
        pendingRafs.shift()()
        await Promise.resolve()
    }
    await Promise.all([firstEnd, secondEnd])
    assert.equal(finishSuppressionCalls, 1)
    assert.equal(reader.view.renderer.snapshotPeekActive, false)
    assert.equal(refreshCalls.at(-1)?.opts?.source, 'snapshot-peek-restore-flag')
    assert.equal(refreshCalls.at(-1)?.opts?.suppressTransition, false)
})

test('beginSilentSnapshotPeek temporarily simulates nav-hidden-due-to-scroll on #nav-bar without mutating live HUD state', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const attrs = new Map()
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
    doc.body.removeAttribute = name => attrs.delete(name)
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    doc.querySelectorAll = () => []
    doc.body.querySelectorAll = () => []
    doc.defaultView = {
        Set,
        getSelection: () => ({ isCollapsed: true }),
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }
    const makeClassList = (initial = []) => {
        const names = new Set(initial)
        return {
            add: (...xs) => xs.forEach(x => names.add(x)),
            remove: (...xs) => xs.forEach(x => names.delete(x)),
            contains: x => names.has(x),
            toggle: (x, force) => {
                const next = force === undefined ? !names.has(x) : Boolean(force)
                if (next) names.add(x)
                else names.delete(x)
                return next
            },
        }
    }
    const navBar = { classList: makeClassList([]) }
    context.document.documentElement.classList = makeClassList([])
    context.document.getElementById = id => (id === 'nav-bar' ? navBar : null)
    reader.navHUD = { hideNavigationDueToScroll: false, navBar }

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
    context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [] })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {}

    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 6 }
    }
    reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
        if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        reader.view.renderer.snapshotPeekActive = false
    }

    // Forward peek simulates nav-hidden-due-to-scroll on #nav-bar with transitions suppressed.
    const fwd = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(fwd.ok, true)
    assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)
    assert.equal(reader.navHUD.hideNavigationDueToScroll, false, 'live navHUD state must remain untouched during peek')

    // Subsequent backward peek switches #nav-bar back to visible while keeping no-transition active.
    let frameRequests = 0
    const requestFrame = context.requestAnimationFrame
    context.requestAnimationFrame = cb => { frameRequests++; return requestFrame(cb) }
    const bwd = await reader.beginSilentSnapshotPeek({
        page: 1, simulatedNavHidden: false, nativeCaptureAfterScreenUpdates: true,
    })
    assert.equal(frameRequests, 0, 'native capture owns the frame wait')
    context.requestAnimationFrame = requestFrame
    assert.equal(bwd.ok, true)
    assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), false)
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)

    // Restore: #nav-bar returns to original (false) before 2-rAF fence; no-transition stays set until fence completes.
    pauseRafs = true
    const endPromise = reader.endSilentSnapshotPeek()
    assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), false)
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)
    pauseRafs = false
    while (pendingRafs.length > 0) {
        pendingRafs.shift()()
        await Promise.resolve()
    }
    await endPromise
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false)
    assert.equal(typeof reader.getNativeSlideTrackingSignature(), 'string')
})

test('a progress timer during neighbor capture publishes only the latest still-current page after restore', async () => {
    const { reader, context } = loadReaderForHarvest()
    const renderer = reader.view.renderer
    const messages = []
    reader.hasLoadedLastPosition = true
    context.location = context.document.location = { href: 'ebook://viewer' }
    context.parent = context
    context.isDocumentLike = () => false
    context.getVisibleJapaneseTextStateForRenderer = () => ({ hasVisibleJapaneseText: true })
    context.readerDocumentStartedAtMs = () => 10
    context.carryReaderArticleProducerOwner = message => message
    context.webkit = { messageHandlers: { updateReadingProgress: { postMessage: m => messages.push(m.cfi) } } }
    renderer.endSnapshotPeek = () => { renderer.snapshotPeekActive = false }
    const restore = () => reader.endSilentSnapshotPeek({ skipScrollRestore: true })
    renderer.snapshotPeekActive = true
    reader.queuePageProgress({ cfi: 'first' })
    reader.queuePageProgress({ cfi: 'second' })
    assert.deepEqual(messages, [])
    await restore()
    assert.deepEqual(messages, ['second'])
    renderer.snapshotPeekActive = true
    reader.queuePageProgress({ cfi: 'obsolete' })
    reader.advanceRelocation()
    await restore()
    assert.deepEqual(messages, ['second'])
})

test('notifyNativeSlideStateReady during snapshotPeekActive is deferred and flushed with bumped trackingSignature on endSilentSnapshotPeek', async () => {
    const { reader, doc, context, posted } = loadReaderForHarvest()
    const attrs = new Map()
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
    doc.body.removeAttribute = name => attrs.delete(name)
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    doc.querySelectorAll = () => []
    doc.body.querySelectorAll = () => []
    doc.defaultView = {
        Set,
        getSelection: () => ({ isCollapsed: true }),
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }
    context.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
    context.setTimeout = fn => { fn(); return 1 }
    context.clearTimeout = () => {}
    context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [] })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {}

    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 6 }
    }
    reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
        if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        reader.view.renderer.snapshotPeekActive = false
    }

    const beforeSig = reader.getNativeSlideTrackingSignature()
    const peek = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(peek.ok, true)
    assert.equal(reader.view.renderer.snapshotPeekActive, true)

    // Off-page tracked word/kanji mutation fires while snapshot peek is active.
    doc.manabi_trackingModelVersion = 2
    reader.notifyNativeSlideStateReady('trackedWordsUpdated')
    assert.equal(
        posted.filter(m => m.action === 'stateReady').length,
        0,
        'stateReady must not post while snapshotPeekActive is true'
    )

    await reader.endSilentSnapshotPeek()
    const stateReadyMessages = posted.filter(m => m.action === 'stateReady')
    assert.equal(stateReadyMessages.length, 1, 'deferred stateReady must flush after peek suppression ends')
    assert.equal(stateReadyMessages[0].reason, 'deferred:trackedWordsUpdated')
    assert.notEqual(stateReadyMessages[0].trackingSignature, beforeSig)
    assert.equal(stateReadyMessages[0].trackingSignature, reader.getNativeSlideTrackingSignature())
})

test('reader.close() during active peek and endSilentSnapshotPeek() body error both restore #nav-bar and clear no-transition', async () => {
    const makeClassList = (initial = []) => {
        const names = new Set(initial)
        return {
            add: (...xs) => xs.forEach(x => names.add(x)),
            remove: (...xs) => xs.forEach(x => names.delete(x)),
            contains: x => names.has(x),
            toggle: (x, force) => {
                const next = force === undefined ? !names.has(x) : Boolean(force)
                if (next) names.add(x)
                else names.delete(x)
                return next
            },
        }
    }

    // 1. close() while peek is active restores #nav-bar and removes mnb-snapshot-peek-no-transition.
    {
        const { reader, doc, context } = loadReaderForHarvest()
        const attrs = new Map()
        doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
        doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
        doc.body.removeAttribute = name => attrs.delete(name)
        doc.documentElement = { getBoundingClientRect: () => ({}) }
        doc.querySelectorAll = () => []
        doc.body.querySelectorAll = () => []
        doc.defaultView = {
            Set,
            getSelection: () => ({ isCollapsed: true }),
            requestAnimationFrame: cb => { cb(); return 1 },
            manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
        }
        const navBar = { classList: makeClassList([]) }
        context.document.documentElement.classList = makeClassList([])
        context.document.getElementById = id => (id === 'nav-bar' ? navBar : null)
        context.lastPositionRestoreCoordinator = { current: null }
        context.resetReaderTransientState = () => {}
        reader.bookEndcap = { visible: false, destroy() {} }
        reader.navHUD = { hideNavigationDueToScroll: false, navBar }
        context.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
        context.setTimeout = fn => { fn(); return 1 }
        context.clearTimeout = () => {}
        context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [] })
        context.prepareVisibleSegmentsResult = result => result
        context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {}
        reader.view.renderer.beginSnapshotPeek = page => {
            reader.view.renderer.snapshotPeekActive = true
            return { ok: true, page, totalPages: 6 }
        }

        const peek = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
        assert.equal(peek.ok, true)
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
        assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)

        reader.close('test-close')
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), false)
        assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false)
    }

    // 2. endSilentSnapshotPeek() still restores #nav-bar to live navHUD state even if saved.body throws.
    {
        const { reader, doc, context } = loadReaderForHarvest()
        const attrs = new Map()
        doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
        doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
        doc.body.removeAttribute = name => attrs.delete(name)
        doc.documentElement = { getBoundingClientRect: () => ({}) }
        doc.querySelectorAll = () => []
        doc.body.querySelectorAll = () => []
        doc.defaultView = {
            Set,
            getSelection: () => ({ isCollapsed: true }),
            requestAnimationFrame: cb => { cb(); return 1 },
            manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
        }
        const navBar = { classList: makeClassList([]) }
        context.document.documentElement.classList = makeClassList([])
        context.document.getElementById = id => (id === 'nav-bar' ? navBar : null)
        reader.navHUD = { hideNavigationDueToScroll: false, navBar }
        context.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
        context.setTimeout = fn => { fn(); return 1 }
        context.clearTimeout = () => {}
        context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [] })
        context.prepareVisibleSegmentsResult = result => result
        context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {}
        reader.view.renderer.beginSnapshotPeek = page => {
            reader.view.renderer.snapshotPeekActive = true
            return { ok: true, page, totalPages: 6 }
        }
        reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
            if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
            return { ok: true, restored: true }
        }
        reader.view.renderer.finishSnapshotPeekSuppression = () => {
            reader.view.renderer.snapshotPeekActive = false
        }

        const peek = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
        assert.equal(peek.ok, true)
        // Simulate detached iframe body throwing on attribute restore + live HUD toggling mid-peek.
        doc.body.removeAttribute = () => { throw new Error('detached iframe') }
        doc.body.setAttribute = () => { throw new Error('detached iframe') }
        reader.navHUD.hideNavigationDueToScroll = true

        await reader.endSilentSnapshotPeek()
        assert.equal(
            navBar.classList.contains('nav-hidden-due-to-scroll'),
            true,
            '#nav-bar must still restore to live navHUD state when saved.body throws'
        )
        assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false)
    }
})

test('deferred navHiddenChanged during snapshotPeekActive does not downgrade a deferred full invalidation', () => {
    const start = source.indexOf('window.manabiInvalidateEBookSlideSnapshots =')
    const end = source.indexOf('\nclass Reader {', start)
    assert.ok(start > 0 && end > start, 'expected manabiInvalidateEBookSlideSnapshots in ebook-viewer.js')
    const snippet = source.slice(start, end)
    const posted = []
    const context = vm.createContext({
        String,
        Boolean,
        window: {},
        getNativeSlideControllerBridge: () => ({ postMessage: msg => posted.push(msg) }),
    })
    context.globalThis = context
    context.reader = { view: { renderer: { snapshotPeekActive: true } } }
    vm.runInContext(snippet, context)

    assert.equal(context.window.manabiInvalidateEBookSlideSnapshots('themeChanged', true), false)
    assert.equal(context.window.manabiInvalidateEBookSlideSnapshots('navHiddenChanged', false), false)
    assert.equal(context.__manabiDeferredEBookSlideInvalidation.reason, 'themeChanged')
    assert.equal(context.__manabiDeferredEBookSlideInvalidation.reschedule, true)

    // Conversely, a full invalidation arriving after navHiddenChanged DOES upgrade it.
    context.__manabiDeferredEBookSlideInvalidation = null
    assert.equal(context.window.manabiInvalidateEBookSlideSnapshots('navHiddenChanged', false), false)
    assert.equal(context.window.manabiInvalidateEBookSlideSnapshots('fontSizeChanged', true), false)
    assert.equal(context.__manabiDeferredEBookSlideInvalidation.reason, 'fontSizeChanged')
    assert.equal(context.__manabiDeferredEBookSlideInvalidation.reschedule, true)
    assert.equal(posted.length, 0)
})

test('beginSilentSnapshotPeek uses server-prepaint fast path and deduplicates same-navHidden wave toggles under strict guards', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const attrs = new Map([['data-mnb-subscription-is-active', 'true']])
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
    doc.body.removeAttribute = name => attrs.delete(name)
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbJlptLevelsEnabled: 'false',
        mnbStatusFilter: '',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    doc.querySelectorAll = () => []
    doc.body.querySelectorAll = () => []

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
    let navToggleCount = 0
    const navBarNames = new Set()
    const navBar = {
        classList: {
            contains: x => navBarNames.has(x),
            toggle: (x, force) => {
                navToggleCount += 1
                const next = force === undefined ? !navBarNames.has(x) : Boolean(force)
                if (next) navBarNames.add(x)
                else navBarNames.delete(x)
                return next
            },
        },
    }
    const htmlNames = new Set()
    context.document.documentElement.classList = {
        add: (...xs) => xs.forEach(x => htmlNames.add(x)),
        remove: (...xs) => xs.forEach(x => htmlNames.delete(x)),
        contains: x => htmlNames.has(x),
    }
    context.document.getElementById = id => (id === 'nav-bar' ? navBar : null)
    reader.navHUD = { hideNavigationDueToScroll: false, navBar }

    let hydrationCalls = 0
    context.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
    context.setTimeout = fn => { fn(); return 1 }
    context.clearTimeout = () => {}
    context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [{ id: 'seg-1' }] })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {
        hydrationCalls += 1
    }
    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
        if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        reader.view.renderer.snapshotPeekActive = false
    }

    // Fast path: server-prepainted chapter with clean versions + default flags skips hydration.
    // Peek #1 applies navHidden = true once.
    assert.equal((await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })).ok, true)
    assert.equal(hydrationCalls, 0)
    assert.equal(refreshCalls.length, 1)
    assert.equal(navToggleCount, 1)
    assert.equal(navBarNames.has('nav-hidden-due-to-scroll'), true)

    // Peek #2 with identical simulatedNavHidden = true skips BOTH hydration and redundant paint/navBar toggles.
    assert.equal((await reader.beginSilentSnapshotPeek({ page: 4, simulatedNavHidden: true })).ok, true)
    assert.equal(hydrationCalls, 0)
    assert.equal(refreshCalls.length, 1)
    assert.equal(navToggleCount, 1)

    // Peek #3 switching simulatedNavHidden -> false applies the new nav state without running hydration.
    assert.equal((await reader.beginSilentSnapshotPeek({ page: 1, simulatedNavHidden: false })).ok, true)
    assert.equal(hydrationCalls, 0)
    assert.equal(refreshCalls.length, 2)
    assert.equal(refreshCalls[1].navHidden, false)
    assert.equal(navToggleCount, 2)
    assert.equal(navBarNames.has('nav-hidden-due-to-scroll'), false)
    await reader.endSilentSnapshotPeek()

    // Guard check: ANY active JS-only feature or mutation disables the fast path and runs hydration.
    for (const mutateGuard of [
        () => { doc.body.dataset.mnbJlptLevelsEnabled = 'true' },
        () => { doc.body.dataset.mnbStatusFilter = 'learning' },
        () => { doc.body.dataset.mnbShowKnown = 'true' },
        () => { doc.body.dataset.mnbShowFamiliar = 'true' },
        () => { doc.manabi_trackingMutationVersion = 1 },
        () => { doc.manabi_visibleTrackingPaintVersion = 1 },
        () => { attrs.set('data-mnb-subscription-is-active', 'false') },
    ]) {
        doc.body.dataset.mnbJlptLevelsEnabled = 'false'
        doc.body.dataset.mnbStatusFilter = ''
        doc.body.dataset.mnbShowKnown = 'false'
        doc.body.dataset.mnbShowFamiliar = 'false'
        doc.manabi_trackingMutationVersion = 0
        doc.manabi_visibleTrackingPaintVersion = 0
        attrs.set('data-mnb-subscription-is-active', 'true')
        hydrationCalls = 0

        mutateGuard()
        assert.equal((await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })).ok, true)
        assert.equal(hydrationCalls, 1, 'guard violation must fall back to synchronous hydration')
        await reader.endSilentSnapshotPeek()
    }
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

test('commitNativeChainedTurn refuses while bookEndcap is visible, includes snapshot fields on early returns, and triggers neighbor prefetch on same-section commit', async () => {
    const savedGlobals = {
        NodeFilter: globalThis.NodeFilter,
        Range: globalThis.Range,
        HTMLElement: globalThis.HTMLElement,
        ResizeObserver: globalThis.ResizeObserver,
        IntersectionObserver: globalThis.IntersectionObserver,
        MutationObserver: globalThis.MutationObserver,
        customElements: globalThis.customElements,
        document: globalThis.document,
        window: globalThis.window,
        getComputedStyle: globalThis.getComputedStyle,
        requestAnimationFrame: globalThis.requestAnimationFrame,
        cancelAnimationFrame: globalThis.cancelAnimationFrame,
        CSS: globalThis.CSS,
        __manabiEnableNeighborPrefetchForTest: globalThis.__manabiEnableNeighborPrefetchForTest,
    }
    class FakeClassList {
        constructor() { this.names = new Set() }
        add(...names) { for (const name of names) this.names.add(name) }
        remove(...names) { for (const name of names) this.names.delete(name) }
        contains(name) { return this.names.has(name) }
        toggle(name, force) {
            const next = force === undefined ? !this.names.has(name) : !!force
            if (next) this.names.add(name)
            else this.names.delete(name)
            return next
        }
    }
    class FakeNode extends EventTarget {
        constructor() {
            super()
            this.style = { setProperty() {}, removeProperty() {}, getPropertyValue: () => '', getPropertyPriority: () => '' }
            this.classList = new FakeClassList()
            this.children = []
            this.dataset = {}
            this.scrollLeft = 0
            this.scrollTop = 0
            this.scrollWidth = 4800
            this.scrollHeight = 1000
            this.clientWidth = 800
            this.clientHeight = 1000
            this.attributes = new Map()
            this.isConnected = true
        }
        setAttribute(name, value) { this.attributes.set(name, String(value)) }
        getAttribute(name) { return this.attributes.get(name) ?? null }
        hasAttribute(name) { return this.attributes.has(name) }
        removeAttribute(name) { this.attributes.delete(name) }
        cloneNode() { return new FakeNode() }
        append(...nodes) { this.children.push(...nodes) }
        appendChild(node) { this.children.push(node); return node }
        replaceChildren(...nodes) { this.children = [...nodes] }
        prepend(node) { this.children.unshift(node); return node }
        remove() {}
        matches() { return false }
        getElementsByTagName() { return [] }
        querySelector() { return null }
        querySelectorAll() { return [] }
        getBoundingClientRect() { return { width: 800, height: 1000, top: 0, left: 0 } }
    }
    class FakeShadowRoot extends FakeNode {
        constructor() {
            super()
            this.nodes = new Map([
                ['top', new FakeNode()],
                ['container', new FakeNode()],
                ['header', new FakeNode()],
                ['footer', new FakeNode()],
            ])
        }
        set innerHTML(_value) {}
        getElementById(id) { return this.nodes.get(id) ?? null }
    }
    class FakeHTMLElement extends FakeNode {
        attachShadow() {
            this.shadowRoot = new FakeShadowRoot()
            return this.shadowRoot
        }
    }
    const contentDoc = new EventTarget()
    contentDoc.body = new FakeHTMLElement()
    contentDoc.documentElement = new FakeHTMLElement()
    contentDoc.body.setAttribute('data-mnb-writing-direction', 'horizontal')
    contentDoc.location = { href: 'ebook://ebook/processed-section?subpath=ch1.xhtml' }
    contentDoc.querySelector = () => null
    contentDoc.querySelectorAll = () => []
    contentDoc.getElementById = () => null
    contentDoc.hasFocus = () => false
    contentDoc.defaultView = {
        getComputedStyle: () => ({ getPropertyValue: () => '', direction: 'ltr', writingMode: 'horizontal-tb' }),
    }
    contentDoc.createRange = () => ({
        selectNodeContents() {},
        getBoundingClientRect: () => ({ width: 3200, height: 1000, left: 0, top: 0 }),
    })

    globalThis.NodeFilter = { SHOW_ELEMENT: 1, SHOW_TEXT: 4, SHOW_CDATA_SECTION: 8, FILTER_ACCEPT: 1, FILTER_REJECT: 2, FILTER_SKIP: 3 }
    globalThis.Range = class {}
    globalThis.HTMLElement = FakeHTMLElement
    globalThis.ResizeObserver = class { observe() {} unobserve() {} disconnect() {} }
    globalThis.IntersectionObserver = class { observe() {} unobserve() {} disconnect() {} }
    globalThis.MutationObserver = class { observe() {} disconnect() {} }
    globalThis.customElements = { define() {} }
    globalThis.document = Object.assign(new EventTarget(), {
        body: new FakeNode(),
        documentElement: new FakeNode(),
        visibilityState: 'visible',
        createRange: contentDoc.createRange,
        implementation: { createHTMLDocument: () => ({}) },
        createElement: name => {
            const node = new FakeHTMLElement()
            if (name === 'iframe') {
                node.contentDocument = contentDoc
                Object.defineProperty(node, 'src', {
                    set() { setImmediate(() => node.dispatchEvent(new Event('load'))) },
                })
            }
            return node
        },
    })
    globalThis.window = globalThis
    globalThis.getComputedStyle = contentDoc.defaultView.getComputedStyle
    globalThis.requestAnimationFrame = callback => setTimeout(() => callback(performance.now()), 0)
    globalThis.cancelAnimationFrame = clearTimeout
    globalThis.CSS = { escape: value => String(value) }
    globalThis.__manabiEnableNeighborPrefetchForTest = true

    const { Paginator } = await import(
        '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/paginator.js'
    )
    const paginator = new Paginator()
    const container = paginator.shadowRoot.nodes.get('container')
    container.clientWidth = 800
    container.clientHeight = 1000
    container.scrollWidth = 4800 // 6 pages: 0 sentinel, 1..4 readable, 5 sentinel

    let prefetchedNextSectionCalls = 0
    let failCh3Load = false
    paginator.open({
        dir: 'ltr',
        sections: [
            { id: 'ch1.xhtml', linear: 'yes', load: async () => 'ch1-doc', unload() {} },
            {
                id: 'ch2.xhtml',
                linear: 'yes',
                load: async () => {
                    prefetchedNextSectionCalls += 1
                    return 'ch2-doc'
                },
                unload() {},
            },
            {
                id: 'ch3.xhtml',
                linear: 'yes',
                load: async () => {
                    if (failCh3Load) throw new Error('ch3LoadFailed')
                    return 'ch3-doc'
                },
                unload() {},
            },
        ],
    })

    try {
        // Early unavailable return (before initial load) must include snapshot fields.
        const unavailable = await paginator.commitNativeChainedTurn({ sectionIndex: 0, targetPage: 2, direction: 1 })
        assert.equal(unavailable.ok, false)
        assert.equal(unavailable.reason, 'unavailable')
        assert.equal(unavailable.reading, 'ltr')
        assert.equal(typeof unavailable.hasNextSection, 'boolean')
        assert.equal(typeof unavailable.hasPrevSection, 'boolean')

        assert.equal(await paginator.goTo({ index: 0, anchor: 0 }), true)
        await new Promise(resolve => setTimeout(resolve, 20))
        prefetchedNextSectionCalls = 0

        // Endcap visible guard must refuse without moving.
        paginator.bookEndcap = { visible: true, leave() {}, enter() { return true } }
        const scrollBeforeEndcap = container.scrollLeft
        const endcapBlocked = await paginator.commitNativeChainedTurn({ sectionIndex: 0, targetPage: 2, direction: 1 })
        assert.equal(endcapBlocked.ok, false)
        assert.equal(endcapBlocked.moved, false)
        assert.equal(endcapBlocked.reason, 'endcap')
        assert.equal(endcapBlocked.sectionIndex, 0)
        assert.equal(endcapBlocked.hasNextSection, true)
        assert.equal(endcapBlocked.hasPrevSection, false)
        assert.equal(container.scrollLeft, scrollBeforeEndcap)

        // Same-section chained commit succeeds when endcap is hidden and triggers neighbor prefetch.
        paginator.bookEndcap.visible = false
        // Active snapshot peek must cause commitNativeChainedTurn to refuse as busy.
        assert.equal(paginator.beginSnapshotPeek(3).ok, true)
        const peekBusy = await paginator.commitNativeChainedTurn({ sectionIndex: 0, targetPage: 2, direction: 1 })
        assert.equal(peekBusy.ok, false)
        assert.equal(peekBusy.moved, false)
        assert.equal(peekBusy.reason, 'busy')
        assert.equal(paginator.preparePageTurnSync(1), null)
        assert.equal(await paginator.preparePageTurn(1), null)
        assert.equal(paginator.snapshotPeekActive, true)
        paginator.endSnapshotPeek({ keepSuppressedUntilCleared: false })

        // Active slide preview must also cause commitNativeChainedTurn to refuse as busy.
        let nativeBegin
        const previousScrollDocument = document.__swiftUIWebViewNavigationScrollDocument
        document.__swiftUIWebViewNavigationScrollDocument = 'doc-chained-turn-busy'
        globalThis.webkit = { messageHandlers: { ebookSlideController: {
            postMessage(message) { if (message.action === 'begin') nativeBegin = message },
        } } }
        const activeTurn = paginator.preparePageTurnSync(1, {
            deferredTouchFlick: true, touchStartEpochMs: 1_800_000_000_000, progress: 0.1,
        })
        assert.equal(nativeBegin.deferredTouchFlick, true)
        assert.equal(nativeBegin.touchStartEpochMs, 1_800_000_000_000)
        assert.ok(activeTurn)
        const previewBusy = await paginator.commitNativeChainedTurn({ sectionIndex: 0, targetPage: 2, direction: 1 })
        assert.equal(previewBusy.ok, false)
        assert.equal(previewBusy.moved, false)
        assert.equal(previewBusy.reason, 'busy')
        activeTurn.cancel()
        delete globalThis.webkit
        if (previousScrollDocument === undefined) delete document.__swiftUIWebViewNavigationScrollDocument
        else document.__swiftUIWebViewNavigationScrollDocument = previousScrollDocument

        const committed = await paginator.commitNativeChainedTurn({ sectionIndex: 0, targetPage: 2, direction: 1 })
        assert.equal(committed.ok, true)
        assert.equal(committed.committed, true)
        assert.equal(committed.moved, true)
        assert.equal(committed.sectionIndex, 0)
        assert.equal(committed.pageIndex, 2)
        await new Promise(resolve => setTimeout(resolve, 25))
        assert.ok(prefetchedNextSectionCalls >= 1, 'same-section chained commit must schedule neighbor prefetch')

        // Cancelled chained live-jump rollback: #container jumped to page 3 for seq=-7 while settled metrics
        // remain on page 2; rolling back to targetPage=2 must NOT short-circuit and must scroll back to page 2.
        const page2ScrollLeft = container.scrollLeft
        assert.equal(paginator.beginSnapshotPeek(3, { allowDuringCovering: true, liveSlideJumpSeq: -7 }).ok, true)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(1, 'sameSection'), true)
        const jumpedScrollLeft = container.scrollLeft
        assert.notEqual(jumpedScrollLeft, page2ScrollLeft, 'live jump must move #container to page 3')
        paginator.endSnapshotPeek({ keepSuppressedUntilCleared: false, skipScrollRestore: true })
        const rollback = await paginator.commitNativeChainedTurn({
            sectionIndex: 0,
            targetPage: 2,
            direction: 1,
            kind: 'sameSection',
            seq: -7,
        })
        assert.equal(rollback.ok, true)
        assert.equal(rollback.committed, true)
        assert.equal(rollback.moved, true, 'rollback after live jump must scroll #container back to targetPage=2')
        assert.equal(rollback.pageIndex, 2)
        assert.equal(container.scrollLeft, page2ScrollLeft)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(1, 'sameSection'), false)

        // Normal endSnapshotPeek({ skipScrollRestore: false }) must clear any liveSlideJumpTarget.
        assert.equal(paginator.beginSnapshotPeek(3, { allowDuringCovering: true, liveSlideJumpSeq: -8 }).ok, true)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(1, 'sameSection'), true)
        paginator.endSnapshotPeek({ keepSuppressedUntilCleared: false, skipScrollRestore: false })
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(1, 'sameSection'), false)

        // A stale native reply must leave the newer jump intact. A later
        // turn, however, must actually move back even with matching metrics.
        assert.equal(paginator.beginSnapshotPeek(3, { liveSlideJumpSeq: -9 }).ok, true)
        paginator.endSnapshotPeek({ skipScrollRestore: true })
        const back = { sectionIndex: 0, targetPage: 2, direction: -1 }
        const older = await paginator.commitNativeChainedTurn({ ...back, seq: -8 })
        assert.equal(older.supersededByChainedJump, true)
        assert.equal(older.pageIndex, 3)
        const foreign = await paginator.commitNativeChainedTurn({ ...back, seq: -10, sectionIndex: 1 })
        assert.equal(foreign.reason, 'sectionChanged')
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(-8), true)
        const newer = await paginator.commitNativeChainedTurn({ ...back, seq: -10 })
        assert.equal(newer.moved, true)
        assert.equal(container.scrollLeft, page2ScrollLeft)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(-8), false)

        // Native and JS sequence numbers do not share a clock. A jump
        // acknowledged twice across a JS turn's creation is still older.
        let jsSeq
        const previousScrollDocument2 = document.__swiftUIWebViewNavigationScrollDocument
        document.__swiftUIWebViewNavigationScrollDocument = 'doc-js-seq-superseded'
        globalThis.webkit = { messageHandlers: { ebookSlideController: {
            postMessage(message) { if (message.action === 'begin') jsSeq = message.seq },
        } } }
        paginator.setLiveSlideJumpTarget(1, 2)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(-11), false)
        paginator.setLiveSlideJumpTarget(-11, 2)
        assert.ok(paginator.preparePageTurnSync(1, { isTouch: true, progress: 0.1 }))
        assert.ok(jsSeq > 0)
        paginator.setLiveSlideJumpTarget(-11, 2)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(jsSeq), false)
        paginator.setLiveSlideJumpTarget(-12, 3)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(jsSeq), true)
        assert.equal((await paginator.completeNativeSlideTurn(jsSeq, true)).supersededByChainedJump, true)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(-11), true)
        assert.ok(paginator.preparePageTurnSync(1, { isTouch: true, progress: 0.1 }))
        assert.equal((await paginator.completeNativeSlideTurn(jsSeq, true)).moved, true)
        assert.equal(paginator.isNativeSlideTurnSupersededByLiveJump(-11), false)
        delete globalThis.webkit
        if (previousScrollDocument2 === undefined) delete document.__swiftUIWebViewNavigationScrollDocument
        else document.__swiftUIWebViewNavigationScrollDocument = previousScrollDocument2

        // Cross-chapter chained commit succeeding must report moved: true and updated sectionIndex.
        failCh3Load = true
        const crossMoved = await paginator.commitNativeChainedTurn({ sectionIndex: 0, direction: 1, kind: 'crossChapter' })
        assert.equal(crossMoved.ok, true)
        assert.equal(crossMoved.committed, true)
        assert.equal(crossMoved.moved, true)
        assert.equal(crossMoved.sectionIndex, 1)

        // Cross-chapter chained commit where #goTo fails to load must report moved: false and keep sectionIndex.
        const crossFailed = await paginator.commitNativeChainedTurn({ sectionIndex: 1, direction: 1, kind: 'crossChapter' })
        assert.equal(crossFailed.ok, false)
        assert.equal(crossFailed.moved, false)
        assert.equal(crossFailed.sectionIndex, 1)

        // Cross-chapter chained commit past the final section must cleanly report committed: false, moved: false.
        failCh3Load = false
        const crossToEnd = await paginator.commitNativeChainedTurn({ sectionIndex: 1, direction: 1, kind: 'crossChapter' })
        assert.equal(crossToEnd.ok, true)
        assert.equal(crossToEnd.committed, true)
        assert.equal(crossToEnd.moved, true)
        assert.equal(crossToEnd.sectionIndex, 2)
        const crossPastEnd = await paginator.commitNativeChainedTurn({ sectionIndex: 2, direction: 1, kind: 'crossChapter' })
        assert.equal(crossPastEnd.ok, true)
        assert.equal(crossPastEnd.committed, false)
        assert.equal(crossPastEnd.moved, false)
        assert.equal(crossPastEnd.sectionIndex, 2)
    } finally {
        paginator.destroy()
        for (const [key, value] of Object.entries(savedGlobals)) {
            if (value === undefined) delete globalThis[key]
            else globalThis[key] = value
        }
    }
})

test('NavHUD.setHideNavigationDueToScroll mid-peek wave preserves #nav-bar for subsequent peeks and reconciles on endSilentSnapshotPeek', async () => {
    const savedGlobals = {
        document: globalThis.document,
        window: globalThis.window,
        requestAnimationFrame: globalThis.requestAnimationFrame,
        cancelAnimationFrame: globalThis.cancelAnimationFrame,
    }
    class FakeClassList {
        constructor() { this.names = new Set() }
        add(...names) { for (const name of names) this.names.add(name) }
        remove(...names) { for (const name of names) this.names.delete(name) }
        contains(name) { return this.names.has(name) }
        toggle(name, force) {
            const next = force === undefined ? !this.names.has(name) : !!force
            if (next) this.names.add(name)
            else this.names.delete(name)
            return next
        }
    }
    const navBar = { classList: new FakeClassList() }
    const navPrimaryText = { dataset: { labelVariant: 'full' }, textContent: '' }
    const elementsById = new Map([
        ['nav-bar', navBar],
        ['nav-primary-text', navPrimaryText],
    ])
    globalThis.document = {
        body: { dataset: {}, classList: new FakeClassList(), getAttribute: () => null },
        documentElement: { classList: new FakeClassList() },
        getElementById: id => elementsById.get(id) ?? null,
    }
    globalThis.window = globalThis
    globalThis.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
    globalThis.cancelAnimationFrame = () => {}

    try {
        const { NavigationHUD } = await import(
            '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer-nav.js'
        )
        const { reader, doc, context } = loadReaderForHarvest()
        const attrs = new Map()
        doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
        doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
        doc.body.removeAttribute = name => attrs.delete(name)
        doc.documentElement = { getBoundingClientRect: () => ({}) }
        doc.querySelectorAll = () => []
        doc.body.querySelectorAll = () => []
        doc.defaultView = {
            Set,
            getSelection: () => ({ isCollapsed: true }),
            requestAnimationFrame: cb => { cb(); return 1 },
            manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
        }
        context.document.documentElement.classList = new FakeClassList()
        context.document.getElementById = id => elementsById.get(id) ?? null
        context.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
        context.setTimeout = fn => { fn(); return 1 }
        context.clearTimeout = () => {}
        context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [] })
        context.prepareVisibleSegmentsResult = result => result
        context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {}

        reader.view.renderer.beginSnapshotPeek = page => {
            reader.view.renderer.snapshotPeekActive = true
            return { ok: true, page, totalPages: 6 }
        }
        reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
            if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
            return { ok: true, restored: true }
        }
        reader.view.renderer.finishSnapshotPeekSuppression = () => {
            reader.view.renderer.snapshotPeekActive = false
        }

        const visibilityEvents = []
        const navHUD = new NavigationHUD({
            getRenderer: () => reader.view.renderer,
            onHideNavigationDueToScrollChange: (hidden, details) => visibilityEvents.push({ hidden, details }),
        })
        reader.navHUD = navHUD

        // Live nav is visible (false), peek page 3 simulates nav hidden (true).
        assert.equal(navHUD.hideNavigationDueToScroll, false)
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), false)
        assert.equal(navPrimaryText.dataset.labelVariant, 'full')

        const peek1 = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
        assert.equal(peek1.ok, true)
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
        assert.equal(navPrimaryText.dataset.labelVariant, 'compact')

        // 1. No-op call with false during active peek must NOT let peeked #nav-bar defeat noop guard
        //    or strip nav-hidden-due-to-scroll / peeked labelVariant from #nav-bar.
        navHUD.setHideNavigationDueToScroll(false, 'mid-peek-noop')
        assert.equal(visibilityEvents.at(-1)?.details?.context?.resyncReason, 'noop')
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
        assert.equal(navPrimaryText.dataset.labelVariant, 'compact')

        // 2. _syncLabelVariantFromDOM during active peek must NOT mutate labelVariant mid-peek.
        navHUD._syncLabelVariantFromDOM()
        assert.equal(navPrimaryText.dataset.labelVariant, 'compact')

        // 3. Even if something external mutates #nav-bar mid-wave while lastAppliedNavHidden === true,
        //    the next beginSilentSnapshotPeek in the wave checks DOM class state and restores targetNavHidden.
        navBar.classList.remove('nav-hidden-due-to-scroll')
        const peek2 = await reader.beginSilentSnapshotPeek({ page: 4, simulatedNavHidden: true })
        assert.equal(peek2.ok, true)
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
        assert.equal(navPrimaryText.dataset.labelVariant, 'compact')

        // 4. Genuine state flip (false -> true) during active peek updates logical state without
        //    mutating peeked DOM prematurely; peeking backward (simulatedNavHidden: false) updates
        //    #nav-bar + labelVariant to 'full' for the snapshot, and endSilentSnapshotPeek
        //    reconciles both #nav-bar and labelVariant to true ('compact').
        navHUD.setHideNavigationDueToScroll(true, 'mid-peek-user-hide')
        assert.equal(navHUD.hideNavigationDueToScroll, true)
        assert.equal(navPrimaryText.dataset.labelVariant, 'compact')
        const peek3 = await reader.beginSilentSnapshotPeek({ page: 2, simulatedNavHidden: false })
        assert.equal(peek3.ok, true)
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), false)
        assert.equal(navPrimaryText.dataset.labelVariant, 'full')

        await reader.endSilentSnapshotPeek()
        assert.equal(reader.view.renderer.snapshotPeekActive, false)
        assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
        assert.equal(navPrimaryText.dataset.labelVariant, 'compact')
    } finally {
        for (const [key, value] of Object.entries(savedGlobals)) {
            if (value === undefined) delete globalThis[key]
            else globalThis[key] = value
        }
    }
})

test('manabi_refreshVisibleTrackingStatusesForCurrentEbookFrame defers via top window during snapshotPeekActive and flushes after endSilentSnapshotPeek', async () => {
    const trackingUISource = readFileSync(
        new URL('../../../ManabiReaderCore/Sources/ManabiReaderCore/Resources/JS/manabi_reader_tracking_ui.js', import.meta.url),
        'utf8',
    )
    const start = trackingUISource.indexOf('window.manabi_refreshVisibleTrackingStatusesForCurrentEbookFrame = function(')
    const end = trackingUISource.indexOf('window.manabi_applyTrackedWord = function (', start)
    assert.ok(start > 0 && end > start, 'expected manabi_refreshVisibleTrackingStatusesForCurrentEbookFrame in manabi_reader_tracking_ui.js')
    const refreshFnSnippet = trackingUISource.slice(start, end)

    const { reader, doc, context, posted } = loadReaderForHarvest()
    const attrs = new Map()
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
    doc.body.removeAttribute = name => attrs.delete(name)
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    doc.querySelectorAll = () => []
    doc.body.querySelectorAll = () => []
    doc.defaultView = {
        Set,
        document: doc,
        getSelection: () => ({ isCollapsed: true }),
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }
    context.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
    context.setTimeout = fn => { fn(); return 1 }
    context.clearTimeout = () => {}
    context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [] })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {}
    context.reader = reader

    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 6 }
    }
    reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
        if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        reader.view.renderer.snapshotPeekActive = false
    }

    // Wrap Reader's real bound top-window manabiRefreshVisibleTrackingStatuses handler so we observe
    // both the deferred call during snapshotPeekActive and Reader's real #flushDeferredSnapshotPeekWork flush.
    const realTopRefresh = context.manabiRefreshVisibleTrackingStatuses
    assert.equal(typeof realTopRefresh, 'function')
    const observedTopRefreshCalls = []
    context.manabiRefreshVisibleTrackingStatuses = async reason => {
        observedTopRefreshCalls.push({ reason, peekActive: reader.view.renderer.snapshotPeekActive })
        if (reader.view.renderer.snapshotPeekActive === true) {
            return realTopRefresh(reason)
        }
        // When flushed after endSilentSnapshotPeek, let real handler run and post stateReady.
        return realTopRefresh(reason)
    }

    const iframeHydrateCalls = []
    const iframeWindow = {
        top: context,
        __manabiVisibleTrackingStatusSegments: new Set([{ id: 'peeked-seg-1', isConnected: true }]),
        manabi_hydrateVisibleTrackingStatuses: (segments, reason) => {
            iframeHydrateCalls.push({ segments, reason })
        },
    }
    const iframeContext = vm.createContext({ window: iframeWindow, Set, Array })
    vm.runInContext(refreshFnSnippet, iframeContext)

    // Enter snapshot peek: calling frame refresh must NOT hydrate the peeked page's segments;
    // it must delegate to topWindow.manabiRefreshVisibleTrackingStatuses so Reader defers it.
    const begin = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(begin.ok, true)
    assert.equal(reader.view.renderer.snapshotPeekActive, true)

    const handled = iframeWindow.manabi_refreshVisibleTrackingStatusesForCurrentEbookFrame('tracked-words-updated')
    assert.equal(handled, true)
    assert.equal(iframeHydrateCalls.length, 0, 'must not hydrate peeked page segments during snapshotPeekActive')
    assert.deepEqual(observedTopRefreshCalls, [{ reason: 'tracked-words-updated', peekActive: true }])
    assert.equal(posted.length, 0)

    // Ending the peek must flush Reader's #deferredTrackingStatusRefreshReason after snapshotPeekActive clears.
    await reader.endSilentSnapshotPeek()
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(reader.view.renderer.snapshotPeekActive, false)
    assert.deepEqual(observedTopRefreshCalls, [
        { reason: 'tracked-words-updated', peekActive: true },
        { reason: 'tracked-words-updated', peekActive: false },
    ])

    // Outside snapshot peek, frame refresh hydrates visible segments directly as usual.
    const handledIdle = iframeWindow.manabi_refreshVisibleTrackingStatusesForCurrentEbookFrame('tracked-words-updated')
    assert.equal(handledIdle, true)
    assert.equal(iframeHydrateCalls.length, 1)
    assert.equal(iframeHydrateCalls[0].reason, 'tracked-words-updated')
})

test('beginSilentSnapshotPeek server-prepaint fast path respects highlight visibility guards, suppresses transitions on matching first peek, and flushes outer rAF on #nav-bar change', async () => {
    const makeClassList = (initial = []) => {
        const names = new Set(initial)
        return {
            add: (...xs) => xs.forEach(x => names.add(x)),
            remove: (...xs) => xs.forEach(x => names.delete(x)),
            contains: x => names.has(x),
            toggle: (x, force) => {
                const next = force === undefined ? !names.has(x) : Boolean(force)
                if (next) names.add(x)
                else names.delete(x)
                return next
            },
        }
    }
    const { reader, doc, context } = loadReaderForHarvest()
    const attrs = new Map([
        ['data-mnb-subscription-is-active', 'true'],
        ['data-mnb-ebook-subscription-preview-page', 'false'],
        ['data-manabi-ebook-subscription-preview-page', 'false'],
    ])
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
    doc.body.removeAttribute = name => attrs.delete(name)
    let docRectReads = 0
    let docBodyOffsetReads = 0
    doc.documentElement = { getBoundingClientRect: () => { docRectReads += 1; return {} } }
    Object.defineProperty(doc.body, 'offsetHeight', {
        configurable: true,
        get() { docBodyOffsetReads += 1; return 800 },
    })
    doc.querySelectorAll = () => []
    doc.body.querySelectorAll = () => []

    const refreshCalls = []
    let docRafCalls = 0
    doc.defaultView = {
        Set,
        getSelection: () => ({ isCollapsed: true }),
        requestAnimationFrame: cb => { docRafCalls += 1; cb(); return docRafCalls },
        manabi_refreshEbookTrackingPaintNavigationState: (navHidden, opts) => {
            refreshCalls.push({ navHidden, opts })
            return { previousTransitionSuppressed: false }
        },
    }
    let navBarOffsetReads = 0
    const navBar = {
        classList: makeClassList([]),
        get offsetHeight() { navBarOffsetReads += 1; return 44 },
    }
    context.document.documentElement.classList = makeClassList([])
    context.document.getElementById = id => (id === 'nav-bar' ? navBar : null)
    reader.navHUD = { hideNavigationDueToScroll: false, navBar }

    let outerRafCalls = 0
    context.requestAnimationFrame = cb => { outerRafCalls += 1; queueMicrotask(cb); return outerRafCalls }
    context.setTimeout = fn => { fn(); return 1 }
    context.clearTimeout = () => {}
    let hydrateCalls = 0
    context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [{ id: 'seg-1' }] })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = () => { hydrateCalls += 1 }

    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 6 }
    }
    reader.view.renderer.endSnapshotPeek = ({ keepSuppressedUntilCleared = false } = {}) => {
        if (!keepSuppressedUntilCleared) reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        reader.view.renderer.snapshotPeekActive = false
    }

    // 1. Server-prepainted fast path skips JS hydration, skips redundant full-chapter navPaint
    //    style recalc when simulatedNavHidden === liveNavHidden === false, and skips outer rAF.
    const first = await reader.beginSilentSnapshotPeek({ page: 1, simulatedNavHidden: false })
    assert.equal(first.ok, true)
    assert.equal(hydrateCalls, 0, 'fast path must skip redundant JS hydration when server prepaint is valid')
    assert.equal(refreshCalls.length, 0, 'matching navHidden with zero hydration must skip full-chapter navPaint recalc')
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false)
    assert.equal(navBarOffsetReads, 0)
    assert.equal(outerRafCalls, 0)
    assert.equal(docRectReads, 0, 'unmutated fast-path peek must not force synchronous document rect flush')
    assert.equal(docBodyOffsetReads, 0, 'unmutated fast-path peek must not force synchronous body layout flush')

    // 2. Subsequent peek in the same wave that toggles #nav-bar suppresses transitions,
    //    flushes #nav-bar layout, and awaits outer rAF in parallel.
    const second = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(second.ok, true)
    assert.equal(hydrateCalls, 0)
    assert.equal(refreshCalls.length, 1, 'navHidden transition must suppress tracking transitions and capture previous flag')
    assert.equal(refreshCalls[0].opts.suppressTransition, true)
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)
    assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
    assert.equal(navBarOffsetReads, 1)
    assert.equal(outerRafCalls, 1)
    assert.equal(docRectReads, 0, 'mutated peek should flush layout once via body.offsetHeight without redundant getBoundingClientRect')
    assert.equal(docBodyOffsetReads, 1)

    // 3. Disabling highlights or hiding learning status visibility must disable the fast path and run hydration.
    doc.body.dataset.mnbTrackingHighlightsEnabled = 'false'
    const highlightsOff = await reader.beginSilentSnapshotPeek({ page: 4, simulatedNavHidden: true })
    assert.equal(highlightsOff.ok, true)
    assert.equal(hydrateCalls, 1, 'mnbTrackingHighlightsEnabled=false must fall back to hydration')

    doc.body.dataset.mnbTrackingHighlightsEnabled = 'true'
    doc.body.dataset.mnbLearningStatusVisibility = 'hidden'
    const visibilityHidden = await reader.beginSilentSnapshotPeek({ page: 5, simulatedNavHidden: true })
    assert.equal(visibilityHidden.ok, true)
    assert.equal(hydrateCalls, 2, 'mnbLearningStatusVisibility=hidden must fall back to hydration')

    // 4. End peek restores previousTransitionSuppressed=false cleanly.
    await reader.endSilentSnapshotPeek()
    assert.equal(refreshCalls.at(-1)?.opts?.source, 'snapshot-peek-restore-flag')
    assert.equal(refreshCalls.at(-1)?.opts?.suppressTransition, false)
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false)
})

test('beginSilentSnapshotPeek syncs #reader-stage marker geometry before revealing a read neighbor from an unread live page', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    class FakeHTMLElement {}
    context.HTMLElement = FakeHTMLElement
    context.resolveFoliatePaginator = () => null
    context.getComputedStyle = () => ({ getPropertyValue: () => '' })
    const outerAttrs = new Map([['data-page-read-marker-read', 'false']])
    context.document.body.getAttribute = name => (outerAttrs.has(name) ? outerAttrs.get(name) : null)
    context.document.body.setAttribute = (name, value) => outerAttrs.set(name, String(value))
    context.document.body.removeAttribute = name => outerAttrs.delete(name)
    context.document.documentElement.classList = { add() {}, remove() {}, contains: () => false }
    let stageRectReads = 0
    const stageProps = new Map()
    const fakeStage = Object.assign(new FakeHTMLElement(), {
        style: {
            removeProperty(name) { stageProps.delete(name) },
            setProperty(name, value) { stageProps.set(name, value) },
        },
        getBoundingClientRect() {
            stageRectReads += 1
            return { left: 0, top: 0, width: 390, height: 844 }
        },
    })
    context.document.getElementById = id => (id === 'reader-stage' ? fakeStage : null)
    context.requestAnimationFrame = cb => { queueMicrotask(cb); return 1 }
    context.setTimeout = fn => { fn(); return 1 }
    context.clearTimeout = () => {}

    doc.body.classList = { contains: () => false }
    doc.body.getAttribute = name => (name === 'data-mnb-subscription-is-active' ? 'true' : 'false')
    doc.body.setAttribute = () => {}
    doc.body.removeAttribute = () => {}
    doc.defaultView = {
        Set,
        getSelection: () => ({ isCollapsed: true }),
        requestAnimationFrame: cb => { cb(); return 1 },
    }
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    reader.articleReadingProgress = { readSegmentIdentifiers: ['seg-read'], sentenceIdentifiersRead: [] }
    let peekPage = 2
    context.collectVisibleSegmentNodesFromRange = () => ({
        visibleSegments: [{ segmentIdentifier: peekPage === 3 ? 'seg-read' : 'seg-unread' }],
    })
    context.prepareVisibleSegmentsResult = result => result
    reader.view.renderer.beginSnapshotPeek = page => {
        peekPage = page
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 6 }
    }
    reader.view.renderer.endSnapshotPeek = () => {
        reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }

    // 1. Peeking an unread neighbor skips #reader-stage layout reads.
    const unreadPeek = await reader.beginSilentSnapshotPeek({ page: 2, simulatedNavHidden: false })
    assert.equal(unreadPeek.ok, true)
    assert.equal(unreadPeek.pageIsRead, false)
    assert.equal(stageRectReads, 0)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')

    // 2. Peeking a read neighbor computes #reader-stage geometry and axis before revealing the marker.
    const readPeek = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: false })
    assert.equal(readPeek.ok, true)
    assert.equal(readPeek.pageIsRead, true)
    assert.equal(stageRectReads, 1)
    assert.equal(outerAttrs.get('data-page-read-marker-axis'), 'inline')
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'true')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-left'), '30px')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-height'), '844px')

    await reader.endSilentSnapshotPeek()
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')
})

test('beginLiveSlideMissJump jumps with allowDuringCovering and finalizePeekForCommittedTurn preserves scroll without restoring', async () => {
    const { reader, doc, context, posted } = loadReaderForHarvest()
    const attrs = new Map([['data-mnb-subscription-is-active', 'true']])
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, val) => attrs.set(name, String(val))
    doc.body.removeAttribute = name => attrs.delete(name)
    let outerRafCalls = 0
    context.requestAnimationFrame = cb => {
        outerRafCalls += 1
        cb()
        return outerRafCalls
    }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}
    doc.defaultView = {
        Set,
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }
    let lastJumpTarget = null
    let lastEndOpts = null
    let lastBeginOpts = null
    reader.navHUD = { hideNavigationDueToScroll: true, navBar: null }
    reader.view.renderer.beginSnapshotPeek = (page, opts) => {
        lastBeginOpts = opts
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.setLiveSlideJumpTarget = (seq, page) => {
        lastJumpTarget = { seq, page }
    }
    reader.view.renderer.endSnapshotPeek = opts => {
        lastEndOpts = opts
        reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: !opts?.skipScrollRestore }
    }

    // 1. stateReady deduplicates identical payloads while allowing force reasons.
    posted.length = 0
    reader.notifyNativeSlideStateReady('relocate:page')
    reader.notifyNativeSlideStateReady('relocate:page')
    assert.equal(posted.length, 1, 'identical stateReady payload must be deduplicated')
    reader.notifyNativeSlideStateReady('didDisplay')
    assert.equal(posted.length, 2, 'explicit recovery reasons must bypass stateReady dedupe')

    // The previous card is still painted visible even though the HUD is hidden.
    // Jumping to the HUD's *same* state must replace that stage immediately.
    const paints = []
    doc.defaultView.manabi_prepareEbookTrackingPaintNavigationTransition = () => ({ staged: true, token: 8 })
    doc.defaultView.manabi_refreshEbookTrackingPaintNavigationState = (hidden, opts) => {
        paints.push({ hidden, opts })
        return { previousTransitionSuppressed: true }
    }
    reader.stageNativeSlideHighlights(doc, false, true)
    const previousID = reader.pendingSlideHighlightID
    // 2. beginLiveSlideMissJump passes allowDuringCovering=true, awaits outer rAF, and records live jump target.
    const jump = await reader.beginLiveSlideMissJump({ seq: -5, page: 4, simulatedNavHidden: true })
    assert.equal(jump.ok, true)
    assert.equal(reader.pendingSlideHighlightID, undefined)
    assert.equal(reader.revealNativeSlideHighlights(previousID), false)
    assert.equal(paints.at(-1)?.hidden, true)
    assert.equal(paints.at(-1)?.opts?.cancelTransitionStage, true)
    assert.equal(lastBeginOpts?.allowDuringCovering, true)
    assert.deepEqual(lastJumpTarget, { seq: -5, page: 4 })
    assert.equal(outerRafCalls, 1, 'live miss jump must sync outer #container rAF before revealing live WebView')

    // 3. finalizePeekForCommittedTurn clears peek state with skipScrollRestore=true while preserving
    //    any active transition suppression until cleanupPendingPeekTransitionSuppression runs after commit.
    let restoreCalls = []
    doc.defaultView.manabi_refreshEbookTrackingPaintNavigationState = (hidden, opts) => {
        restoreCalls.push({ hidden, opts })
        return { previousTransitionSuppressed: false }
    }
    // Simulate a peek that modified navHidden (from true -> false) so transition suppression is active.
    const navFlipJump = await reader.beginLiveSlideMissJump({ seq: -6, page: 3, simulatedNavHidden: false })
    assert.equal(navFlipJump.ok, true)
    assert.equal(restoreCalls.at(-1)?.opts?.suppressTransition, true)
    reader.finalizePeekForCommittedTurn()
    assert.equal(lastEndOpts?.skipScrollRestore, true)
    assert.equal(reader.view.renderer.snapshotPeekActive, false)
    assert.equal(restoreCalls.length, 1, 'finalizePeekForCommittedTurn must keep suppression active until relocate/cleanup')
    reader.cleanupPendingPeekTransitionSuppression()
    assert.equal(restoreCalls.at(-1)?.opts?.source, 'snapshot-peek-commit-cleanup')
    assert.equal(restoreCalls.at(-1)?.opts?.suppressTransition, false)
})

test('beginSilentSnapshotPeek applies nav-paint suppression before hydration and isolates non-subscribed preview hydration to the peeked page', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const attrs = new Map([['data-mnb-subscription-is-active', 'false']])
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, val) => attrs.set(name, String(val))
    doc.body.removeAttribute = name => attrs.delete(name)
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    context.requestAnimationFrame = cb => { cb(); return 1 }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}
    const events = []
    let hydrateOpts = null
    doc.defaultView = {
        Set,
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: (hidden, opts) => {
            events.push({ type: 'navPaint', hidden, suppress: opts?.suppressTransition })
            return { previousTransitionSuppressed: false }
        },
    }
    context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [{ id: 'seg-p2' }] })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = (_doc, _vis, _reason, opts) => {
        hydrateOpts = opts
        events.push({ type: 'hydrate', bodyHidden: doc.body.__manabiNavigationHiddenDueToScroll })
    }
    reader.navHUD = { hideNavigationDueToScroll: false, navBar: null }
    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.endSnapshotPeek = () => {
        reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        reader.view.renderer.snapshotPeekActive = false
    }

    const res = await reader.beginSilentSnapshotPeek({ page: 2, simulatedNavHidden: true })
    assert.equal(res.ok, true)
    assert.equal(attrs.get('data-mnb-ebook-subscription-preview-page'), 'false')
    assert.equal(hydrateOpts?.adjacentSegmentCount, 0, 'non-subscribed peek must not bleed adjacent hydration across Page 1 <-> Page 2')
    assert.deepEqual(
        events,
        [
            { type: 'navPaint', hidden: true, suppress: true },
            { type: 'hydrate', bodyHidden: true },
        ],
        'nav-paint suppression must run before synchronous hydration so newly painted segments never animate'
    )
    await reader.endSilentSnapshotPeek()
})

test('speculative paint follows each actual page, restores on interruption and declines stale offsets', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const events = []
    const renderer = reader.view.renderer
    let current = 0
    let atTarget = true
    Object.assign(doc.body, {
        getAttribute: () => 'true',
        setAttribute() {},
        removeAttribute() {},
    })
    context.requestAnimationFrame = fn => fn()
    context.setTimeout = () => 0
    context.clearTimeout = () => {}
    context.collectVisibleSegmentNodesFromRange = () => ({
        visibleSegments: [{ node: { id: current }, segmentIdentifier: String(current) }],
        segmentCandidateSource: 'ordered-document-window',
        seedWindowStart: 0,
        seedWindowEnd: 0,
    })
    context.prepareVisibleSegmentsResult = result => result
    context.hydrateVisibleTrackingStatusesForVisibleSegments = (_doc, _result, _reason, opts) => {
        events.push(['hydrate', current, opts.adjacentSegmentCount, doc.body.__manabiNavigationHiddenDueToScroll])
    }
    doc.defaultView.manabi_applySnapshotNavigationPaint = ([{ node }], hidden) => {
        events.push(['local', node.id, hidden])
        return () => events.push(['restored', node.id])
    }
    doc.defaultView.manabi_refreshEbookTrackingPaintNavigationState = () => events.push(['chapter'])
    renderer.beginSnapshotPeek = page => {
        renderer.snapshotPeekActive = true
        current = page
        return { ok: true, page, totalPages: 6, atTarget: () => atTarget }
    }
    renderer.endSnapshotPeek = () => { renderer.snapshotPeekActive = false }
    for (const page of [3, 4]) {
        assert.equal((await reader.beginSilentSnapshotPeek({ page, simulatedNavHidden: true })).ok, true)
    }
    renderer.snapshotPeekActive = false
    reader.handleRendererSnapshotPeekEnd()
    assert.deepEqual(events, [
        ['hydrate', 3, 0, false], ['local', 3, true], ['restored', 3],
        ['hydrate', 4, 0, false], ['local', 4, true], ['restored', 4],
    ])
    // An out-of-order float can be visible beyond the ordered search window.
    context.orderedSegmentNodesForDocument = () => ({ nodes: [{}, {}] })
    doc.createRange = () => ({
        setStartBefore() {},
        setEndAfter() {},
        getBoundingClientRect: () => ({ left: 10, right: 30, top: 15, bottom: 35, width: 20, height: 20 }),
    })
    const overlapping = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(overlapping.nativeSlideReadProofToken, null)
    assert.deepEqual(events.at(-1), ['chapter'])
    await reader.endSilentSnapshotPeek()
    const eventCount = events.length
    atTarget = false
    const stale = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(stale.reason, 'positionChanged')
    await reader.endSilentSnapshotPeek()
    assert.equal(events.length, eventCount)
})

test('superseded native slide turns preserve newer live-jump peek state and cleanup flushes deferred peek work', async () => {
    const { reader, doc, context, posted } = loadReaderForHarvest()
    const helpersStart = source.indexOf('window.manabiCompleteNativeSlideTurn =')
    const helpersEnd = source.indexOf('class Reader {', helpersStart)
    assert.ok(helpersStart > 0 && helpersEnd > helpersStart, 'expected native slide window helpers before Reader class')
    context.globalThis = context
    context.reader = reader
    vm.runInContext(source.slice(helpersStart, helpersEnd), context)
    const attrs = new Map([['data-mnb-subscription-is-active', 'true']])
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, val) => attrs.set(name, String(val))
    doc.body.removeAttribute = name => attrs.delete(name)
    context.requestAnimationFrame = cb => { cb(); return 1 }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}
    doc.defaultView = {
        Set,
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }
    let activeJumpSeq = null
    let endPeekCalls = 0
    reader.navHUD = { hideNavigationDueToScroll: true, navBar: null }
    reader.view.renderer.beginSnapshotPeek = (page, opts) => {
        reader.view.renderer.snapshotPeekActive = true
        if (opts?.liveSlideJumpSeq !== undefined && opts?.liveSlideJumpSeq !== null) {
            activeJumpSeq = opts.liveSlideJumpSeq
        }
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.setLiveSlideJumpTarget = (seq) => {
        activeJumpSeq = seq
    }
    reader.view.renderer.isNativeSlideTurnSupersededByLiveJump = (seq, kind = 'sameSection') => (
        kind === 'sameSection' && activeJumpSeq !== null && activeJumpSeq !== seq
    )
    reader.view.renderer.endSnapshotPeek = () => {
        endPeekCalls += 1
        reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: false }
    }
    reader.view.renderer.completeNativeSlideTurn = async (seq) => {
        if (reader.view.renderer.isNativeSlideTurnSupersededByLiveJump(seq, 'sameSection')) {
            return { ok: true, committed: true, moved: false, supersededByChainedJump: true, pageIndex: 5 }
        }
        return { ok: true, committed: true, moved: true, pageIndex: 5 }
    }
    reader.view.renderer.commitNativeChainedTurn = async (payload) => {
        if (reader.view.renderer.isNativeSlideTurnSupersededByLiveJump(payload?.seq ?? null, payload?.kind ?? 'sameSection')) {
            return { ok: true, committed: true, moved: false, supersededByChainedJump: true, pageIndex: 5 }
        }
        return { ok: true, committed: true, moved: true, pageIndex: 5 }
    }

    // Start a live miss jump for seq=-2 (page 5).
    const jump = await reader.beginLiveSlideMissJump({ seq: -2, page: 5, simulatedNavHidden: true })
    assert.equal(jump.ok, true)
    assert.equal(activeJumpSeq, -2)

    // Queue a deferred invalidation while peek is active.
    context.__manabiDeferredEBookSlideInvalidation = { reason: 'trackedWords', reschedule: true }

    // An older initial turn (seq=1) and older chained turn (seq=-1) must NOT finalize the newer peek!
    const oldInit = await context.window.manabiCompleteNativeSlideTurn(1, true)
    assert.equal(oldInit.supersededByChainedJump, true)
    assert.equal(endPeekCalls, 0, 'superseded initial turn must not finalize newer live-jump peek')
    assert.equal(reader.view.renderer.snapshotPeekActive, true)

    const oldChain = await context.window.manabiCommitNativeChainedTurn({ seq: -1, targetPage: 4, kind: 'sameSection' })
    assert.equal(oldChain.supersededByChainedJump, true)
    assert.equal(endPeekCalls, 0, 'superseded chained turn must not finalize newer live-jump peek')
    assert.equal(reader.view.renderer.snapshotPeekActive, true)

    // Committing the owning seq=-2 DOES finalize the peek and flushes deferred peek invalidations.
    posted.length = 0
    const ownerCommit = await context.window.manabiCommitNativeChainedTurn({ seq: -2, targetPage: 5, kind: 'sameSection' })
    assert.equal(ownerCommit.moved, true)
    assert.equal(endPeekCalls, 1)
    assert.equal(reader.view.renderer.snapshotPeekActive, false)
    assert.equal(context.__manabiDeferredEBookSlideInvalidation, null, 'cleanup after committed peek must flush deferred invalidation')
    assert.ok(posted.some(m => m.action === 'invalidate' && m.reason === 'trackedWords'))
})

test('beginLiveSlideMissJump does not record liveSlideJumpTarget when beginSnapshotPeek rejects navigationInFlight', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    doc.body.getAttribute = () => null
    doc.body.setAttribute = () => {}
    doc.body.removeAttribute = () => {}
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    doc.defaultView = { Set, requestAnimationFrame: cb => { cb(); return 1 } }
    context.requestAnimationFrame = cb => { cb(); return 1 }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}
    let setJumpCalls = 0
    reader.view.renderer.beginSnapshotPeek = () => ({ ok: false, reason: 'navigationInFlight' })
    reader.view.renderer.setLiveSlideJumpTarget = () => { setJumpCalls += 1 }
    reader.view.renderer.finishSnapshotPeekSuppression = () => {}

    const res = await reader.beginLiveSlideMissJump({ seq: -9, page: 6, simulatedNavHidden: true })
    assert.equal(res.ok, false)
    assert.equal(res.reason, 'navigationInFlight')
    assert.equal(setJumpCalls, 0, 'rejected navigationInFlight jump must not set liveSlideJumpTarget')
})

test('external snapshotpeekend (e.g. paginator #goTo during peek) restores Reader DOM/navBar/transition suppression without breaking finalizePeekForCommittedTurn', async () => {
    const { reader, doc, context, posted } = loadReaderForHarvest()
    const helpersStart = source.indexOf('window.manabiCompleteNativeSlideTurn =')
    const helpersEnd = source.indexOf('class Reader {', helpersStart)
    assert.ok(helpersStart > 0 && helpersEnd > helpersStart, 'expected native slide window helpers before Reader class')
    context.globalThis = context
    context.reader = reader
    vm.runInContext(source.slice(helpersStart, helpersEnd), context)
    const makeClassList = (initial = []) => {
        const set = new Set(initial)
        return {
            contains: cls => set.has(cls),
            add: cls => set.add(cls),
            remove: cls => set.delete(cls),
            toggle: (cls, force) => {
                const next = typeof force === 'boolean' ? force : !set.has(cls)
                if (next) set.add(cls)
                else set.delete(cls)
                return next
            },
        }
    }
    const attrs = new Map([['data-mnb-subscription-is-active', 'true']])
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.body.__manabiNavigationHiddenDueToScroll = false
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    doc.body.setAttribute = (name, val) => attrs.set(name, String(val))
    doc.body.removeAttribute = name => attrs.delete(name)
    doc.documentElement = { getBoundingClientRect: () => ({}) }
    const refreshCalls = []
    doc.defaultView = {
        Set,
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: (hidden, opts) => {
            refreshCalls.push({ hidden, opts })
            return { previousTransitionSuppressed: false }
        },
    }
    const navBar = { classList: makeClassList([]), offsetHeight: 44 }
    context.document.documentElement.classList = makeClassList([])
    context.document.getElementById = id => (id === 'nav-bar' ? navBar : null)
    context.requestAnimationFrame = cb => { cb(); return 1 }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}
    reader.navHUD = { hideNavigationDueToScroll: false, navBar }
    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.endSnapshotPeek = () => {
        reader.view.renderer.snapshotPeekActive = false
        reader.handleRendererSnapshotPeekEnd()
        return { ok: true, restored: false }
    }

    // 1. Start a forward peek (simulatedNavHidden=true) while live nav is visible (false).
    const peek = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(peek.ok, true)
    assert.equal(doc.body.__manabiNavigationHiddenDueToScroll, true)
    assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), true)
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)
    context.__manabiDeferredEBookSlideInvalidation = { reason: 'trackedWords', reschedule: true }

    // 2. Simulate paginator.#goTo calling endSnapshotPeek externally (fires snapshotpeekend).
    posted.length = 0
    reader.view.renderer.endSnapshotPeek({ keepSuppressedUntilCleared: false, skipScrollRestore: true })
    assert.equal(doc.body.__manabiNavigationHiddenDueToScroll, false, 'external peek end must restore body nav-hidden flag')
    assert.equal(navBar.classList.contains('nav-hidden-due-to-scroll'), false, 'external peek end must restore navBar visibility')
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false, 'external peek end must remove peek transition suppression')
    assert.equal(refreshCalls.at(-1)?.opts?.source, 'snapshot-peek-aborted')
    assert.equal(refreshCalls.at(-1)?.opts?.suppressTransition, false)
    assert.equal(context.__manabiDeferredEBookSlideInvalidation, null)
    assert.ok(posted.some(m => m.action === 'invalidate' && m.reason === 'trackedWords'))

    // 3. Contrast with Reader-owned finalizePeekForCommittedTurn: snapshotpeekend must NOT
    //    prematurely strip mnb-snapshot-peek-no-transition before cleanupPendingPeekTransitionSuppression.
    const peek2 = await reader.beginSilentSnapshotPeek({ page: 4, simulatedNavHidden: true })
    assert.equal(peek2.ok, true)
    reader.finalizePeekForCommittedTurn()
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true, 'finalizePeekForCommittedTurn must keep transition suppression until commit cleanup')
    reader.cleanupPendingPeekTransitionSuppression()
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false)
})

test('beginSilentSnapshotPeek bakes instant per-page read marker and restores original marker attributes on end', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const docAttrs = new Map([['data-mnb-subscription-is-active', 'true']])
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (docAttrs.has(name) ? docAttrs.get(name) : null)
    doc.body.setAttribute = (name, val) => docAttrs.set(name, String(val))
    doc.body.removeAttribute = name => docAttrs.delete(name)

    const outerAttrs = new Map([
        ['data-page-read-marker-read', 'true'],
        ['data-page-read-marker-transition', 'animated'],
    ])
    context.document.body.getAttribute = name => (outerAttrs.has(name) ? outerAttrs.get(name) : null)
    context.document.body.setAttribute = (name, val) => outerAttrs.set(name, String(val))
    context.document.body.removeAttribute = name => outerAttrs.delete(name)
    context.requestAnimationFrame = cb => { cb(); return 1 }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}
    doc.defaultView = {
        Set,
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }

    let activePeekPage = 1
    reader.navHUD = { hideNavigationDueToScroll: false, navBar: null }
    const segment = { i: 'runtime-1', sid: 'seg-p1', sentenceID: 'sent-1' }
    reader.setUndoOffer({
        document: doc, manualSupportRevision: 'support', stateSnapshotSequence: 9, expiresAtMs: Date.now() + 60000,
        stableSegmentIDSet: new Set([segment.sid]), segments: [{ stableSegmentID: segment.sid }],
    })
    reader.articleReadingProgress = {
        manualSupportRevision: 'support', manualOverlayUnmarkEnabled: true,
        readSegmentIdentifiers: ['seg-p1'],
        sentenceIdentifiersRead: [],
    }
    context.collectVisibleSegmentNodesFromRange = () => ({
        visibleSegments: activePeekPage === 1
            ? [{ segmentIdentifier: 'seg-p1', sentenceIdentifier: 'sent-1' }]
            : [{ segmentIdentifier: 'seg-p2', sentenceIdentifier: 'sent-2' }],
        segmentMetadataBootstrap: {
            byID: new Map([[segment.sid, segment]]),
            segmentIDsBySentenceID: new Map([[segment.sentenceID, [segment.i]]]),
        },
    })
    context.prepareVisibleSegmentsResult = result => result
    reader.view.renderer.beginSnapshotPeek = page => {
        activePeekPage = page
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.endSnapshotPeek = () => {
        reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }

    // Peeking an unread neighbor page clears the green top bar immediately for the snapshot.
    const unreadPeek = await reader.beginSilentSnapshotPeek({ page: 2, simulatedNavHidden: true })
    assert.equal(unreadPeek.ok, true)
    assert.equal(unreadPeek.pageCanUnmark, false)
    assert.equal(unreadPeek.pageIsRead, false)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'instant')

    // A live control refresh cannot put the current page's green bar on
    // the unread neighbor while WebKit is capturing it.
    context.HTMLElement = class {}
    reader.publishLiveReadMarker(true)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'instant')

    // Peeking a read page turns the green top bar back on immediately for the snapshot.
    const readPeek = await reader.beginSilentSnapshotPeek({ page: 1, simulatedNavHidden: false })
    assert.equal(readPeek.ok, true)
    assert.equal(readPeek.pageIsRead, true)
    assert.equal(readPeek.pageCanUnmark, true)
    assert.equal(readPeek.pageUndoSequence, 9)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'true')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'instant')

    // If an Undo arrived during capture, restore its new value instead
    // of rolling the live marker back to the state at capture start.
    reader.publishLiveReadMarker(false)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'true')
    await reader.endSilentSnapshotPeek()
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'animated')
})

test('peek snapshots preserve disjoint pages across read aliases and attributed tracking changes', async () => {
    const { reader, doc, context, posted } = loadReaderForHarvest()
    const docAttrs = new Map([['data-mnb-subscription-is-active', 'true']])
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (docAttrs.has(name) ? docAttrs.get(name) : null)
    doc.body.setAttribute = (name, val) => docAttrs.set(name, String(val))
    doc.body.removeAttribute = name => docAttrs.delete(name)

    const outerAttrs = new Map([
        ['data-page-read-marker-read', 'false'],
        ['data-page-read-marker-transition', 'animated'],
    ])
    context.document.body.getAttribute = name => (outerAttrs.has(name) ? outerAttrs.get(name) : null)
    context.document.body.setAttribute = (name, val) => outerAttrs.set(name, String(val))
    context.document.body.removeAttribute = name => outerAttrs.delete(name)
    context.requestAnimationFrame = cb => { cb(); return 1 }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}
    doc.defaultView = {
        Set,
        requestAnimationFrame: cb => { cb(); return 1 },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }

    const sidecarByID = new Map([
        ['dom-1', { i: 'dom-1', sid: 'stable-seg-1', sentenceID: 'sent-1', j: [100] }],
        ['dom-2', { i: 'dom-2', sid: 'stable-seg-2', sentenceID: 'sent-2', j: [102] }],
        ['dom-3', { i: 'dom-3', sid: 'stable-seg-3', sentenceID: 'sent-2', j: [103] }],
        ['dom-4', { i: 'dom-4', sid: 'stable-seg-4', sentenceID: 'sent-4', j: [104] }],
    ])
    context.segmentMetadataBootstrap = () => ({ byID: sidecarByID })

    let activePeekPage = 1
    reader.navHUD = { hideNavigationDueToScroll: false, navBar: null }
    reader.articleReadingProgress = {
        readSegmentIdentifiers: ['stable-seg-1'],
        sentenceIdentifiersRead: ['sent-2'],
    }
    context.collectVisibleSegmentNodesFromRange = () => ({
        visibleSegments: [{
            node: { id: `dom-${activePeekPage}` },
            segmentIdentifier: null,
            segmentIdentifierAliases: [],
            sentenceIdentifier: null,
        }],
        segmentCandidateSource: 'ordered-document-window',
        seedWindowStart: 0,
        seedWindowEnd: 0,
        segmentMetadataBootstrap: { byID: new Map(), renderabilityOnly: true },
    })
    context.prepareVisibleSegmentsResult = result => result
    reader.view.renderer.beginSnapshotPeek = page => {
        activePeekPage = page
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.endSnapshotPeek = () => {
        reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    reader.notifyNativeSlideStateReady('didDisplay')
    const initialSignature = posted.at(-1).trackingSignature

    // Page 1 matches via durable sid from sidecar despite renderabilityOnly stub.
    const sidPeek = await reader.beginSilentSnapshotPeek({ page: 1, simulatedNavHidden: false })
    assert.equal(sidPeek.ok, true)
    assert.equal(sidPeek.traceCanSkip, true)
    assert.ok(Number.isSafeInteger(sidPeek.nativeSlideReadProofToken))
    assert.equal(sidPeek.pageIsRead, true)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'true')

    // Page 2 matches via sidecar sentenceID despite renderabilityOnly stub.
    const sentencePeek = await reader.beginSilentSnapshotPeek({ page: 2, simulatedNavHidden: true })
    assert.equal(sentencePeek.ok, true)
    assert.equal(sentencePeek.pageIsRead, true)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'true')

    // The same sentence identifier can appear on both sides of a page boundary.
    const sharedSentencePeek = await reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(sharedSentencePeek.pageIsRead, true)
    const unreadPeek = await reader.beginSilentSnapshotPeek({ page: 4, simulatedNavHidden: true })
    assert.equal(unreadPeek.ok, true)
    assert.equal(unreadPeek.pageIsRead, false)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')

    await reader.endSilentSnapshotPeek()
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'animated')

    // Equal counts can describe different read subjects. Both pages containing the
    // old sentence become stale while the page with the stable segment remains exact.
    reader.articleReadingProgress = {
        readSegmentIdentifiers: ['stable-seg-1'],
        sentenceIdentifiersRead: ['sent-4'],
    }
    reader.notifyNativeSlideStateReady('progress-applied')
    const progressReady = posted.at(-1)
    assert.notEqual(progressReady.trackingSignature, initialSignature)
    assert.equal(progressReady.trackingReuse.from, initialSignature)
    assert.deepEqual(Array.from(progressReady.trackingReuse.tokens), [sidPeek.nativeSlideReadProofToken])

    // A precise off-page JMDict change can carry that image forward again.
    doc.manabi_trackingMutationVersion = 1
    doc.manabi_lastSnapshotWordMutation = { version: 1, entryIDs: [102] }
    reader.notifyNativeSlideStateReady('trackedWordsUpdated')
    const wordReady = posted.at(-1)
    assert.equal(wordReady.trackingReuse.from, progressReady.trackingSignature)
    assert.deepEqual(Array.from(wordReady.trackingReuse.tokens), [sidPeek.nativeSlideReadProofToken])

    doc.manabi_trackingMutationVersion = 2
    doc.manabi_lastSnapshotWordMutation = { version: 2, entryIDs: [100] }
    reader.notifyNativeSlideStateReady('trackedWordsUpdated')
    assert.equal(posted.at(-1).trackingReuse, undefined)

    doc.manabi_visibleTrackingPaintVersion++
    reader.notifyNativeSlideStateReady('visibleStatusHydrated')
    assert.equal(posted.at(-1).trackingReuse, undefined)
})

test('native highlight paint waits for cover release and ignores a superseded reveal', () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const events = []
    Object.assign(context, { clearTimeout, setTimeout: () => 1, performanceNowMs: () => 100 })
    doc.defaultView.manabi_prepareEbookTrackingPaintNavigationTransition = ({ fromHidden, toHidden }) => {
        events.push([fromHidden, toHidden])
        return { staged: true, token: events.length }
    }
    doc.defaultView.manabi_commitEbookTrackingPaintNavigationTransition = token => {
        events.push(token)
        return { committed: true }
    }
    assert.equal(reader.stageNativeSlideHighlights(doc, false, false), false)
    assert.equal(reader.pendingSlideHighlightTransition, null)
    assert.equal(reader.stageNativeSlideHighlights(doc, false, true), true)
    const first = reader.pendingSlideHighlightID
    assert.deepEqual({ ...reader.pendingSlideHighlightTransition }, { id: first, fromHidden: false, toHidden: true })
    assert.deepEqual(events, [[false, true]])
    assert.equal(reader.stageNativeSlideHighlights(doc, true, false), true)
    const second = reader.pendingSlideHighlightID
    assert.deepEqual({ ...reader.pendingSlideHighlightTransition }, { id: second, fromHidden: true, toHidden: false })
    assert.equal(reader.revealNativeSlideHighlights(first), false)
    assert.equal(reader.revealNativeSlideHighlights(second), true)
    assert.equal(reader.pendingSlideHighlightTransition, null)
    assert.equal(reader.revealNativeSlideHighlights(second), false)
    assert.deepEqual(events, [[false, true], [true, false], 2])
    assert.equal(doc.body.__manabiNavigationTransitionUntilMs, 480)
})

test('an intermediate card releases highlights without scheduling a fade or blocking harvest', () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const timers = new Set()
    context.setTimeout = callback => { timers.add(callback); return callback }
    context.clearTimeout = id => timers.delete(id)
    context.performanceNowMs = () => 100
    doc.defaultView.manabi_prepareEbookTrackingPaintNavigationTransition = () => ({ staged: true, token: 12 })
    const commits = []
    doc.defaultView.manabi_commitEbookTrackingPaintNavigationTransition = (token, options) => {
        commits.push([token, options?.animate])
        return { committed: true }
    }
    reader.stageNativeSlideHighlights(doc, false, true)
    const id = reader.pendingSlideHighlightID
    assert.equal(reader.revealNativeSlideHighlights(id, { animate: false }), true)
    assert.equal(reader.revealNativeSlideHighlights(id), false)
    assert.deepEqual(commits, [[12, false]])
    assert.equal(timers.size, 0)
    assert.equal(doc.body.__manabiNavigationTransitionUntilMs, undefined)
})

function loadSamePageChainedCommit() {
    const { reader, doc, context } = loadReaderForHarvest()
    const helpersStart = source.indexOf('window.manabiCompleteNativeSlideTurn =')
    const helpersEnd = source.indexOf('class Reader {', helpersStart)
    assert.ok(helpersStart > 0 && helpersEnd > helpersStart)
    context.globalThis = context
    context.reader = reader
    vm.runInContext(source.slice(helpersStart, helpersEnd), context)
    const navCalls = []
    const stagedEvents = []
    const refreshCalls = []
    Object.assign(context, {
        clearTimeout,
        setTimeout: () => 1,
        requestAnimationFrame: cb => { cb(); return 1 },
        recordPageTurnNavigationIntent: () => {},
    })
    reader.navHUD = {
        hideNavigationDueToScroll: true,
        isRTL: false,
        setHideNavigationDueToScroll(hidden, source, details) {
            this.hideNavigationDueToScroll = !!hidden
            navCalls.push({ hidden: !!hidden, source, details })
        },
    }
    doc.defaultView.manabi_prepareEbookTrackingPaintNavigationTransition = ({ fromHidden, toHidden }) => {
        stagedEvents.push([fromHidden, toHidden])
        return { staged: true, token: stagedEvents.length }
    }
    doc.defaultView.manabi_refreshEbookTrackingPaintNavigationState = (hidden, options) => {
        refreshCalls.push({ hidden, options })
        return { previousTransitionSuppressed: false }
    }
    reader.view.renderer.commitNativeChainedTurn = async () => ({
        ok: true,
        committed: true,
        moved: false,
        sectionIndex: 0,
        pageIndex: 1,
        totalPages: 8,
    })

    return { reader, doc, context, navCalls, stagedEvents, refreshCalls }
}

test('commit cleanup protects later touch input before ending a peek', async () => {
    for (const chained of [false, true]) {
        const { reader, context } = loadSamePageChainedCommit()
        const renderer = reader.view.renderer
        const events = []
        renderer.snapshotPeekActive = true
        renderer.beginNativeSlideCommit = () => {
            events.push(['start'])
            return () => events.push(['finish'])
        }
        renderer.clearDeferredSlideSwipe = options => events.push(['clear', options.maxTouchStartEpochMs])
        reader.finalizePeekForCommittedTurn = () => {
            events.push(['end'])
            renderer.snapshotPeekActive = false
        }
        renderer.completeNativeSlideTurn = renderer.commitNativeChainedTurn
        const options = { kind: 'sameSection', direction: 1, maxTouchStartEpochMs: 1010 }
        if (chained) await context.window.manabiCommitNativeChainedTurn({ ...options, seq: -2 })
        else await context.window.manabiCompleteNativeSlideTurn(1, true, { ...options, clearDeferredSwipe: true })
        assert.deepEqual(events, [['clear', 1010], ['start'], ['end'], ['finish']])
    }
})

test('initial native completion applies same-page direction only for a same-section turn', async () => {
    const { reader, context, navCalls, stagedEvents } = loadSamePageChainedCommit()
    const renderer = reader.view.renderer
    renderer.completeNativeSlideTurn = renderer.commitNativeChainedTurn
    const kinds = []
    renderer.isNativeSlideTurnSupersededByLiveJump = (_, kind) => { kinds.push(kind); return false }
    const complete = context.window.manabiCompleteNativeSlideTurn
    await complete(1, true, { kind: 'crossChapter', direction: -1 })
    assert.deepEqual(kinds, ['crossChapter'])
    assert.equal(navCalls.length, 0)
    const result = await complete(2, true, { kind: 'sameSection', direction: -1, sourceNavHidden: true })
    assert.equal(navCalls.length, 1)
    assert.equal(result.liveNavHidden, false)
    assert.deepEqual(stagedEvents, [[true, false]])
    assert.equal(reader.pendingNativeChainedSourceNavHidden, null)
})

test('initial native completion stages from the visible card even when live navigation is already correct', async () => {
    const { reader, context, stagedEvents } = loadSamePageChainedCommit()
    reader.view.renderer.completeNativeSlideTurn = async () => {
        assert.equal(reader.pendingNativeChainedSourceNavHidden, false)
        return { ok: true, committed: true, moved: false }
    }
    await context.window.manabiCompleteNativeSlideTurn(3, true, {
        kind: 'sameSection', direction: 1, sourceNavHidden: false,
    })
    assert.deepEqual(stagedEvents, [[false, true]])
    assert.equal(reader.pendingNativeChainedSourceNavHidden, null)
})

test('same-page chained commit updates navHUD visibility and stages highlight transition when reversed to base page', async () => {
    const { reader, context, navCalls, stagedEvents, refreshCalls } = loadSamePageChainedCommit()
    // Reversing p1(navHidden=true) -> p2(deferred) -> p1(direction=-1, sourceNavHidden=true)
    // lands on p1 (moved=false) and must reveal navHUD and stage true->false highlights.
    const result = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0,
        targetPage: 1,
        direction: -1,
        kind: 'sameSection',
        seq: -2,
        sourceNavHidden: true,
    })
    assert.equal(result.ok, true)
    assert.equal(result.moved, false)
    assert.equal(result.liveNavHidden, false)
    assert.equal(reader.navHUD.hideNavigationDueToScroll, false)
    assert.equal(navCalls.length, 1)
    assert.equal(navCalls[0].hidden, false)
    assert.equal(navCalls[0].source, 'relocate.page-turn')
    assert.deepEqual(stagedEvents, [[true, false]])
    assert.equal(result.highlightTransition, reader.pendingSlideHighlightID)
    assert.equal(result.highlightTransitionFromHidden, true)
    assert.equal(result.highlightTransitionToHidden, false)

    // A follow-up same-page commit whose desired nav visibility already matches must
    // clear any superseded staged highlight transition and cancel its transition stage.
    const second = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0,
        targetPage: 1,
        direction: -1,
        kind: 'sameSection',
        seq: -3,
        sourceNavHidden: false,
    })
    assert.equal(second.liveNavHidden, false)
    assert.equal(second.highlightTransition, undefined)
    assert.equal(reader.pendingSlideHighlightTransition, null)
    assert.equal(refreshCalls.some(call => call.options?.cancelTransitionStage === true), true)
    assert.equal(refreshCalls.at(-1)?.options?.suppressTransition, false)
})

test('a deferred reversal animates from the outgoing card even when the HUD already matches the landing page', async () => {
    for (const hidden of [false, true]) {
        const { reader, doc, context, navCalls, stagedEvents } = loadSamePageChainedCommit()
        reader.navHUD.hideNavigationDueToScroll = hidden
        const result = await context.window.manabiCommitNativeChainedTurn({
            sectionIndex: 0, targetPage: 1, direction: hidden ? 1 : -1, seq: -2, sourceNavHidden: !hidden,
        })
        assert.equal(navCalls.length, 0)
        assert.equal(result.liveNavHidden, hidden)
        assert.deepEqual(stagedEvents, [[!hidden, hidden]])
        assert.equal(doc.body.__manabiNavigationHiddenDueToScroll, hidden)
        assert.equal(result.highlightTransition, reader.pendingSlideHighlightID)
        assert.equal(result.highlightTransitionFromHidden, !hidden)
        assert.equal(result.highlightTransitionToHidden, hidden)
    }
})

test('a rejected turn from another section leaves the current chapter and its pending reveal alone', async () => {
    const { reader, doc, context, navCalls, stagedEvents, refreshCalls } = loadSamePageChainedCommit()
    reader.stageNativeSlideHighlights(doc, false, true)
    const currentToken = reader.pendingSlideHighlightID
    reader.view.renderer.commitNativeChainedTurn = async () => ({
        ok: true, committed: false, moved: false, reason: 'sectionChanged', sectionIndex: 1, pageIndex: 1,
    })
    const result = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0, targetPage: 1, direction: -1, seq: -2, sourceNavHidden: true,
    })
    assert.equal(result.liveNavHidden, true)
    assert.equal(result.highlightTransition, undefined)
    assert.equal(reader.pendingSlideHighlightID, currentToken)
    assert.deepEqual(stagedEvents, [[false, true]])
    assert.deepEqual(navCalls, [])
    assert.deepEqual(refreshCalls, [])
})

test('preserving hidden navigation on a backward turn keeps highlight paint consistent with the HUD', async t => {
    const { reader, doc, context, stagedEvents } = loadSamePageChainedCommit()
    const flag = '__manabiPreserveHiddenNavigationThroughNextDisplay'
    const previous = Object.getOwnPropertyDescriptor(globalThis, flag)
    t.after(() => {
        if (previous) Object.defineProperty(globalThis, flag, previous)
        else delete globalThis[flag]
    })
    globalThis[flag] = true
    reader.navHUD = Object.assign(Object.create(NavigationHUD.prototype), { hideNavigationDueToScroll: true })
    doc.body.__manabiNavigationHiddenDueToScroll = true
    const result = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0, targetPage: 1, direction: -1, seq: -2, sourceNavHidden: true,
    })
    assert.equal(result.liveNavHidden, true)
    assert.equal(doc.body.__manabiNavigationHiddenDueToScroll, true)
    assert.deepEqual(stagedEvents, [])
    assert.equal(result.highlightTransition, undefined)
})

test('a live jump owns paint even when it begins during an older commit or its frame wait', async () => {
    for (const phase of ['commit', 'relocate', 'samePage']) {
        const { reader, doc, context, navCalls } = loadSamePageChainedCommit()
        const renderer = reader.view.renderer
        let replacement
        const jump = () => {
            if (replacement) return
            renderer.snapshotPeekActive = true
            reader.stageNativeSlideHighlights(doc, false, true)
            replacement = reader.pendingSlideHighlightID
        }
        renderer.isNativeSlideTurnSupersededByLiveJump = seq => seq === -2 && !!replacement
        renderer.commitNativeChainedTurn = async () => {
            if (phase === 'commit') jump()
            return { ok: true, committed: true, moved: phase === 'relocate' }
        }
        reader.waitForPendingNativeSlideRelocatePaint = async () => jump()
        context.requestAnimationFrame = callback => { jump(); callback() }
        const receipt = await context.window.manabiCommitNativeChainedTurn({
            seq: -2, sectionIndex: 0, targetPage: 1, direction: -1, sourceNavHidden: true,
        })
        assert.ok(replacement, phase)
        assert.equal(receipt.supersededByChainedJump, true, phase)
        assert.equal(receipt.highlightTransition, undefined, phase)
        assert.equal(receipt.liveNavHidden, undefined, phase)
        assert.equal(reader.pendingSlideHighlightID, replacement, phase)
        assert.equal(navCalls.length, phase === 'samePage' ? 1 : 0, phase)
    }
})

test('a new chapter and reveal during the paint wait supersede the old same-page reply', async () => {
    const { reader, doc, context } = loadSamePageChainedCommit()
    const nextDoc = { body: {}, defaultView: doc.defaultView }
    let replacement
    context.requestAnimationFrame = callback => {
        if (!replacement) {
            reader.advanceRelocation()
            reader.view.renderer.settledSlideMetricsSnapshot = { index: 2, page: 1, pages: 8 }
            context.getPrimaryRendererContent = () => ({ doc: nextDoc })
            reader.stageNativeSlideHighlights(nextDoc, false, true)
            replacement = reader.pendingSlideHighlightID
        }
        callback()
    }
    const result = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0, targetPage: 1, direction: -1, seq: -2, sourceNavHidden: true,
    })
    assert.ok(replacement)
    assert.equal(result.committed, false)
    assert.equal(result.sectionIndex, undefined)
    assert.equal(result.highlightTransition, undefined)
    assert.equal(reader.pendingSlideHighlightID, replacement)
})

test('a relocation without a replacement stage retires only the obsolete reveal', async () => {
    const { reader, context, refreshCalls } = loadSamePageChainedCommit()
    context.requestAnimationFrame = callback => {
        reader.advanceRelocation()
        callback()
    }
    const result = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0, targetPage: 1, direction: -1, seq: -2, sourceNavHidden: true,
    })
    assert.equal(result.committed, false)
    assert.equal(result.highlightTransition, undefined)
    assert.equal(reader.pendingSlideHighlightID, undefined)
    assert.equal(refreshCalls.at(-1).options.cancelTransitionStage, true)
    assert.equal(refreshCalls.at(-1).options.suppressTransition, false)
})

test('same-page suppression restores transition flag when superseded without an active stage on the same doc', async () => {
    const { reader, doc, context, refreshCalls } = loadSamePageChainedCommit()
    reader.navHUD.hideNavigationDueToScroll = false
    // Pre-existing stage on doc will be cleared by the !staged branch (which sets suppressTransition: true).
    reader.stageNativeSlideHighlights(doc, true, false)
    const foreignDoc = { body: {}, defaultView: doc.defaultView }
    let superseded = false
    context.requestAnimationFrame = callback => {
        if (!superseded) {
            superseded = true
            // Another document stages highlights while `doc` remains the primary document.
            reader.stageNativeSlideHighlights(foreignDoc, false, true)
        }
        callback()
    }
    const result = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0, targetPage: 1, direction: -1, seq: -2, sourceNavHidden: false,
    })
    assert.equal(result.ok, true)
    assert.equal(result.committed, false)
    assert.equal(result.moved, false)
    assert.equal(result.reason, 'paintSuperseded')
    assert.equal(refreshCalls.at(-1)?.options?.source, 'native-slide-same-page.restore-flag')
    assert.equal(refreshCalls.at(-1)?.options?.suppressTransition, false)
})

test('same-page suppression preserves a newer stage installed on the same doc during the paint wait', async () => {
    const { reader, doc, context, refreshCalls } = loadSamePageChainedCommit()
    reader.navHUD.hideNavigationDueToScroll = false
    reader.stageNativeSlideHighlights(doc, true, false)
    let replacement
    context.requestAnimationFrame = callback => {
        if (!replacement) {
            reader.stageNativeSlideHighlights(doc, false, true)
            replacement = reader.pendingSlideHighlightID
        }
        callback()
    }
    const result = await context.window.manabiCommitNativeChainedTurn({
        sectionIndex: 0, targetPage: 1, direction: -1, seq: -2, sourceNavHidden: false,
    })
    assert.ok(replacement)
    assert.equal(result.ok, true)
    assert.equal(result.committed, false)
    assert.equal(result.moved, false)
    assert.equal(result.reason, 'paintSuperseded')
    assert.equal(reader.pendingSlideHighlightID, replacement)
    assert.equal(
        refreshCalls.some(call => call.options?.source === 'native-slide-same-page.restore-flag'),
        false,
        'must not clear suppressTransition when a newer stage owns the same document'
    )
})

test('endSilentSnapshotPeek defers read-marker and local-paint transition restore until both outer and iframe 2-rAF fences complete', async () => {
    const { reader, doc, context } = loadReaderForHarvest()
    const makeClassList = (initial = []) => {
        const set = new Set(initial)
        return {
            contains: cls => set.has(cls),
            add: cls => set.add(cls),
            remove: cls => set.delete(cls),
        }
    }
    const docAttrs = new Map([['data-mnb-subscription-is-active', 'true']])
    doc.getElementById = id => (id === 'manabi-ebook-initial-paint-css' ? { id } : null)
    doc.manabi_trackingMutationVersion = 0
    doc.manabi_visibleTrackingPaintVersion = 0
    doc.body.dataset = {
        mnbTrackingEnabled: 'true',
        mnbTrackingHighlightsEnabled: 'true',
        mnbLearningStatusVisibility: 'automatic',
        mnbJlptLevelsEnabled: 'false',
        mnbShowKnown: 'false',
        mnbShowFamiliar: 'false',
    }
    doc.body.getAttribute = name => (docAttrs.has(name) ? docAttrs.get(name) : null)
    doc.body.setAttribute = (name, val) => docAttrs.set(name, String(val))
    doc.body.removeAttribute = name => docAttrs.delete(name)

    const outerAttrs = new Map([
        ['data-page-read-marker-read', 'true'],
        ['data-page-read-marker-transition', 'animated'],
    ])
    context.document.documentElement.classList = makeClassList([])
    context.document.body.getAttribute = name => (outerAttrs.has(name) ? outerAttrs.get(name) : null)
    context.document.body.setAttribute = (name, val) => outerAttrs.set(name, String(val))
    context.document.body.removeAttribute = name => outerAttrs.delete(name)

    const outerFrames = []
    const iframeFrames = []
    context.requestAnimationFrame = cb => { outerFrames.push(cb); return outerFrames.length }
    context.setTimeout = () => 1
    context.clearTimeout = () => {}

    let localPaintColorsRestored = false
    let localPaintTransitionsRestored = false
    doc.defaultView = {
        Set,
        requestAnimationFrame: cb => { iframeFrames.push(cb); return iframeFrames.length },
        manabi_applySnapshotNavigationPaint: () => (opts) => {
            localPaintColorsRestored = true
            if (opts?.deferTransitionRestore === true) {
                return () => { localPaintTransitionsRestored = true }
            }
            localPaintTransitionsRestored = true
            return null
        },
        manabi_refreshEbookTrackingPaintNavigationState: () => ({ previousTransitionSuppressed: false }),
    }
    const segNode = { id: 'seg-1' }
    doc.createRange = () => ({
        setStartBefore() {},
        setEndAfter() {},
        getBoundingClientRect: () => ({ left: 1000, right: 1100, top: 0, bottom: 10, width: 100, height: 10 }),
    })
    context.orderedSegmentNodesForDocument = () => ({ nodes: [segNode] })
    context.viewportBoundsForReaderDocument = () => ({ visibleBounds: { left: 0, right: 390, top: 0, bottom: 800 } })
    context.collectVisibleSegmentNodesFromRange = () => ({
        visibleSegments: [{ node: segNode, segmentIdentifier: 'seg-p2', sentenceIdentifier: 'sent-2' }],
        segmentCandidateSource: 'ordered-document-window',
        seedWindowStart: 0,
        seedWindowEnd: 0,
        missingIdentifierCount: 0,
        seedWindowUnknownProbeCount: 0,
    })
    context.prepareVisibleSegmentsResult = result => result
    reader.navHUD = { hideNavigationDueToScroll: false, navBar: null }
    reader.articleReadingProgress = {
        readSegmentIdentifiers: ['seg-p1'],
        sentenceIdentifiersRead: [],
    }
    reader.view.renderer.beginSnapshotPeek = page => {
        reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 10 }
    }
    reader.view.renderer.endSnapshotPeek = () => ({ ok: true, restored: true })
    reader.view.renderer.finishSnapshotPeekSuppression = () => {
        reader.view.renderer.snapshotPeekActive = false
    }

    const peekPromise = reader.beginSilentSnapshotPeek({ page: 2, simulatedNavHidden: true })
    while (outerFrames.length || iframeFrames.length) {
        outerFrames.shift()?.()
        iframeFrames.shift()?.()
    }
    const peek = await peekPromise
    assert.equal(peek.ok, true)
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'false')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'instant')
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)

    // Start endSilentSnapshotPeek: colors & read-marker value restore immediately,
    // while transition suppression stays active across BOTH outer and iframe 2-rAF fences.
    let endResolved = false
    const endPromise = reader.endSilentSnapshotPeek().then(() => { endResolved = true })
    assert.equal(outerAttrs.get('data-page-read-marker-read'), 'true')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'instant')
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), true)
    assert.equal(localPaintColorsRestored, true)
    assert.equal(localPaintTransitionsRestored, false, 'segment transitions must stay suppressed until 2-rAF fence finishes')

    // Flushing only the outer window's 2 rAFs must NOT release transition suppression
    // while the chapter iframe still has pending frames.
    const flushOne = async (queue) => {
        for (let tick = 0; tick < 10 && queue.length === 0; tick += 1) {
            await Promise.resolve()
        }
        assert.ok(queue.length > 0, 'expected a scheduled animation frame')
        queue.shift()()
        await Promise.resolve()
    }
    await flushOne(outerFrames)
    await flushOne(outerFrames)
    assert.equal(endResolved, false, 'endSilentSnapshotPeek must wait for chapter iframe rAFs too')
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'instant')
    assert.equal(localPaintTransitionsRestored, false)

    // Flushing the chapter iframe's 2 rAFs completes the paint fence and restores transitions.
    await flushOne(iframeFrames)
    await flushOne(iframeFrames)
    await endPromise
    assert.equal(endResolved, true)
    assert.equal(outerAttrs.get('data-page-read-marker-transition'), 'animated')
    assert.equal(context.document.documentElement.classList.contains('mnb-snapshot-peek-no-transition'), false)
    assert.equal(localPaintTransitionsRestored, true)
})

test('canRunSilentSnapshotHarvest blocks while deferred page-tracking refresh or active tracking nav transition stage is pending', () => {
    const { reader, doc } = loadReaderForHarvest()
    let hasPendingTransitionStage = false
    doc.defaultView = {
        manabi_hasPendingEbookTrackingNavigationTransition: () => hasPendingTransitionStage,
    }
    assert.equal(reader.canRunSilentSnapshotHarvest().ok, true)

    reader.nativeMarkReadStateRefreshHandle = 42
    let blocked = reader.canRunSilentSnapshotHarvest()
    assert.equal(blocked.ok, false)
    assert.equal(blocked.reason, 'pendingPageTrackingRefresh')
    reader.nativeMarkReadStateRefreshHandle = null

    reader.pageTrackingDeferredHandle = 7
    blocked = reader.canRunSilentSnapshotHarvest()
    assert.equal(blocked.ok, false)
    assert.equal(blocked.reason, 'pendingPageTrackingRefresh')
    reader.pageTrackingDeferredHandle = null

    hasPendingTransitionStage = true
    blocked = reader.canRunSilentSnapshotHarvest()
    assert.equal(blocked.ok, false)
    assert.equal(blocked.reason, 'pendingNavTransition')
    hasPendingTransitionStage = false

    assert.equal(reader.canRunSilentSnapshotHarvest().ok, true)
})
