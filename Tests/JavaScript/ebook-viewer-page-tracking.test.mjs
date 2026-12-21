import { recordPageDrag, pageDragCommits, pageTurnMovementDisposition, PAGE_TURN_MOVEMENT_DISPOSITION } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/page-turn-coordination.js'
import { rendererNavigationInFlight } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/renderer-navigation.js'
import { committedNativeEbookSection } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-native-source-request.js'
import { createReaderProgressScrubController } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/reader-progress-scrub.js'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'
import { installBookReadingRuntime } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-runtime.js'
import { getPrimaryRendererContentIndex } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/renderer-content.js'
import { PageMarkUndoOffer } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-page-undo.js'
import { bookScopeKey } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-state.js'
import { applyBookReadingProjection } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-projection.js'
import { PageMarkAdvance } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-page-mark-advance.js'
import { createNativeMarkReadRequestCoordinator, refreshCommittedVisibleMarkReadState, PageActionReceipt, captureVisibleMarkReadNavigation } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/native-mark-read-request.js'
import { visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-mark-read-selection.js'
import { nativeMarkReadCommandMessage, refreshNativeMarkReadBookStateForRecovery } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/native-mark-read-request.js'

// Evaluate the complete shipping Reader class. Only the module/startup adapter
// and DOM/native collaborators are replaced; no command or render method is
// copied into a second implementation.
const source = readFileSync(process.env.MANABI_EBOOK_VIEWER_SOURCE || new URL(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url
), 'utf8')
const classStart = source.indexOf('class Reader {')
const classEnd = source.indexOf('\n}\n', classStart)
const readerClass = source.slice(classStart, classEnd)

test('a reversed burst drops unpainted transitions and an equal final state retires old frames', () => {
    const context = vm.createContext({})
    evaluateViewerDeclarations(context, ['const applyNavigationHiddenVisualStateToEbookBody =',
        'const applyNavigationHiddenStateToEbookDocument ='])
    const apply = vm.runInContext('applyNavigationHiddenVisualStateToEbookBody', context)
    const changes = []
    const body = { style: { getPropertyValue() {} }, __manabiNavigationHiddenDueToScroll: false,
        ownerDocument: { defaultView: {
            manabi_prepareEbookTrackingPaintNavigationTransition({ fromHidden, toHidden }) {
                changes.push(['prepare', fromHidden, toHidden])
                return { staged: true, token: 7 }
            },
            manabi_commitEbookTrackingPaintNavigationTransition(token) {
                changes.push(['commit', token])
                return { committed: true }
            },
            manabi_refreshEbookTrackingPaintNavigationState(hidden, options) {
                changes.push(['refresh', hidden, options.cancelTransitionStage])
            },
        } } }
    body.ownerDocument.body = body
    const turn = { reason: 'relocate.page-turn', refreshPaint: false, deferUntilHydration: true }
    const same = { ...turn, reason: 'relocate.page-turn.same-page', deferUntilHydration: false }
    apply(body, true, turn)
    apply(body, true, { reason: 'native-bridge' })
    assert.deepEqual(changes, [['prepare', false, true]])
    apply(body, false, same)
    assert.equal(body.__manabiPendingEbookNavigationTransition, null)
    assert.deepEqual(changes, [['prepare', false, true], ['refresh', false, true]])
    apply(body, true, same)
    assert.deepEqual(changes.slice(-2), [['prepare', false, true], ['commit', 7]])
    apply(body, true, same)
    assert.deepEqual(changes.at(-1), ['refresh', true, true])
    assert.equal(body.__manabiPreviousNavigationHiddenDueToScroll, true)
    apply(body, false, turn)
    apply(body, false, same)
    assert.deepEqual(changes.at(-1), ['refresh', false, true])
    assert.equal(body.__manabiPendingEbookNavigationTransition, null)
    apply(body, true, turn)
    apply(body, false, turn)
    assert.equal(body.__manabiPreviousNavigationHiddenDueToScroll, false)
    assert.equal(body.__manabiPendingEbookNavigationTransition, null)
})

function evaluateViewerDeclarations(context, ...boundaries) {
    for (const [from, to] of boundaries) {
        const start = source.indexOf(from)
        const end = source.indexOf(to, start)
        if (start < 0 || end < 0) throw new Error('Missing viewer declaration for ' + from)
        vm.runInContext(source.slice(start, end), context)
    }
}

test('viewer blank taps and page movement carry the sending frame clock', () => {
    const packets = []
    const window = { webkit: { messageHandlers: {
        touchstartCallbackHandler: { postMessage: packet => packets.push(packet) },
    } } }
    const context = vm.createContext({ window, readerDocumentStartedAtMs: view => view === window ? 1717 : 88 })
    evaluateViewerDeclarations(context, ['const postViewerTouch =', 'const resolveFoliatePaginator ='])
    vm.runInContext(`postViewerTouch({ source: 'chapter.blank', documentStartedAtMs: 88, wasAlreadySelected: false })
        requestLookupCloseForPageMotion('renderer.goTo')`, context)
    assert.deepEqual(packets.map(packet => packet.documentStartedAtMs), [1717, 1717])
    assert.equal(packets[0].source, 'chapter.blank')
    assert.equal(packets[1].lookupCloseReason, 'renderer.goTo')
})

test('native bootstrap text is single-use and stays bound to the active package', async () => {
    const reads = []
    const context = vm.createContext({
        fetchNativeEntries: async () => ({
            entries: [{ path: 'book.opf' }, { path: 'toc.xhtml' }],
            packageDocumentPath: 'book.opf',
            preloadedTextEntries: { 'book.opf': 'package', 'toc.xhtml': 'toc', other: 'unlisted' },
        }),
        fetchNativeEntryResponse: async (_, name) => { reads.push(name); return 'fallback' },
        readNativeEntryText: async response => response,
        makeReplaceText: () => ({}),
        makeReplaceURL: () => ({}),
    })
    evaluateViewerDeclarations(context, ['const makeNativeEpubLoader =', 'const closeZipReader ='])
    const makeLoader = vm.runInContext('makeNativeEpubLoader', context)
    let current = true
    const loader = await makeLoader({ url: 'book', packageSessionID: 'session' }, { isCurrent: () => current })
    assert.equal(await loader.loadText('other'), null)
    assert.equal(await loader.loadText('book.opf', { signal: AbortSignal.abort() }), null)
    assert.equal(await loader.loadText('book.opf'), 'package')
    assert.deepEqual(reads, [])
    assert.equal(await loader.loadText('book.opf'), 'fallback')
    current = false
    assert.equal(await loader.loadText('toc.xhtml'), null)
    current = true
    loader.destroy()
    assert.equal(await loader.loadText('toc.xhtml'), null)
    assert.deepEqual(reads, ['book.opf'])
})

test('status hydration follows appearance, visibility and subscription changes on an unchanged page', () => {
    let hydrations = 0
    const { context, doc } = fixture()
    evaluateViewerDeclarations(context,
        ['const visibleSegmentPreparedEntrySignature =', 'const normalizeArticleReadingProgress ='],
        ['const isEbookContentDocument =', 'const orderedSegmentNodesForDocument ='],
        ['const visibleTrackingSignatureForResult =', 'const buildVisiblePageTrackingStates ='])
    const hydrate = vm.runInContext('hydrateVisibleTrackingStatusesForVisibleSegments', context)
    doc.body.dataset = {}
    doc.documentElement = { dataset: {} }
    doc.defaultView.manabi_hydrateVisibleTrackingStatuses = () => { hydrations += 1 }
    const result = { preparedVisiblePayload: true, visibleSegments: [
        { segmentIdentifier: 'segment', primaryEntryIDs: [1] },
    ] }
    hydrate(doc, result)
    assert.equal(hydrations, 1)
    for (const [field, value] of Object.entries({
        mnbTrackingHighlightsEnabled: 'false', mnbLearningStatusVisibility: 'hidden',
        mnbStatusFilter: 'known', mnbShowKnown: 'true', mnbShowFamiliar: 'true',
        mnbSubscriptionIsActive: 'true', mnbEbookSubscriptionPreviewPage: 'true', mnbColorScheme: 'dark',
    })) {
        const before = hydrations
        const dataset = field === 'mnbColorScheme' ? doc.documentElement.dataset : doc.body.dataset
        dataset[field] = value
        hydrate(doc, result)
        assert.equal(hydrations, before + 1, field)
        assert.equal(hydrate(doc, result).skippedByParent, true)
        delete dataset[field]
        hydrate(doc, result)
        assert.equal(hydrations, before + 2, field)
    }
})

test('late metadata replaces prepared segments and published lookup IDs for the same range', () => {
    const { context, doc, reader, visibleRange } = fixture()
    evaluateViewerDeclarations(context,
        ['const segmentEntryIDsForMetadata =', 'const visibleSegmentPreparedEntrySignature ='],
        ['const isEbookContentDocument =', 'const orderedSegmentNodesForDocument ='],
        ['let visibleSegmentCollectionNodeID =', 'const shouldInvalidateVisibleSegmentGeometryForReason ='],
        ['const buildVisiblePageLookupIndex =', 'const normalizedComputedWritingMode ='])
    const cacheKey = vm.runInContext('visibleSegmentCollectionCacheKey', context)
    const node = { id: 'word' }
    let entry = 1
    let collections = 0
    Object.assign(context, {
        requestNativeVisibleTrackedWordsPrime() {},
        segmentIdentifierForNode: () => 'stable-word',
        visibleLookupIndexNeedsSidecarRefresh: () => false,
        collectVisibleSegmentNodesFromRange() {
            collections += 1
            return {
                segmentMetadataBootstrap: { byID: new Map() },
                visibleSegments: entry ? [{ node, sentenceIdentifier: 'sentence',
                    segmentMetadata: { sid: 'stable-word', j: [entry] } }] : [],
                segmentCandidateSource: entry ? 'range' : 'ebook-bounded-empty',
            }
        },
    })
    const collect = (prepareLookupIndex = true) => reader.visiblePageSegmentResult(doc, visibleRange,
        'fixture', { hydrateStatuses: false, postLookupTargets: false, prepareLookupIndex })
    const metadataKey = () => cacheKey(doc, visibleRange, null)
    const geometryKey = () => cacheKey(doc, visibleRange, null, { includeSegmentMetadata: false })
    const initialKey = metadataKey(), initialGeometry = geometryKey()
    const initial = collect()
    assert.equal(collect(), initial)
    assert.equal(collections, 1)
    assert.ok(doc.manabiVisiblePageLookupIndex.idsByEntryID.has('1'))
    entry = 2
    doc.manabiExternalSegmentSidecar = { signature: 'new', payload: {} }
    assert.notEqual(metadataKey(), initialKey)
    assert.equal(geometryKey(), initialGeometry)
    const updated = collect(false)
    assert.notEqual(updated, initial)
    assert.equal(updated.visibleSegments[0].primaryEntryIDs[0], 2)
    assert.equal(doc.manabiVisiblePageLookupIndex, null)
    assert.equal(doc.defaultView.__manabiVisiblePageLookupIndex, null)
    assert.equal(collect(), updated)
    assert.equal(collections, 2)
    assert.ok(doc.manabiVisiblePageLookupIndex.idsByEntryID.has('2'))
    assert.equal(doc.manabiVisiblePageLookupIndex.idsByEntryID.has('1'), false)
    entry = null
    doc.manabiExternalSegmentSidecar = { signature: 'replacement', payload: {} }
    assert.equal(collect().visibleSegments.length, 0, 'an empty collection cannot resurrect the previous sidecar')
    assert.equal(doc.manabiVisiblePageLookupIndex.idsByEntryID.size, 0)
    entry = 3
    doc.location.href += '#changed'
    assert.equal(collect().visibleSegments[0].primaryEntryIDs[0], 3)
    assert.equal(collections, 4)
})

function fixture({ realCoordinator = false, onControl, deferFractionNavigation = false } = {}) {
    const packets = [], requests = [], controls = [], attributes = new Map(), timers = new Map(), moves = [], fractionSchedulers = []
    const userInputMarks = []
    const lifecycle = new EventTarget()
    let coordinatorSequence = 0, timerSequence = 0
    const doc = { location: { href: 'ebook://fixture/chapter.xhtml' }, defaultView: {}, body: {} }
    let navigationStamp = {}
    const retireNavigation = () => { navigationStamp = {} }
    doc.defaultView.manabiObserveAutomaticScrollNavigation = retireNavigation
    doc.defaultView.manabiCaptureAutomaticScrollNavigation = () => {
        const stamp = navigationStamp
        return () => stamp === navigationStamp
    }
    const visibleRange = { collapsed: false }
    const producerOwner = { required: false }
    class Element {}
    const context = vm.createContext({
        committedNativeEbookSection, createReaderProgressScrubController, console, Map, Set, Promise, HTMLElement: Element, Element,
        performance: { now: () => 0 },
        performanceNowMs: () => 0,
        document: {
            addEventListener: lifecycle.addEventListener.bind(lifecycle),
            removeEventListener: lifecycle.removeEventListener.bind(lifecycle),
            body: { dataset: {}, getAttribute: key => attributes.get(key) ?? null,
                setAttribute: (key, value) => attributes.set(key, value) },
            getElementById: () => null, querySelector: () => null,
        },
        screen: { orientation: {} },
        $: () => null,
        normalizeArticleReadingProgress: value => ({ readSegmentIdentifiers: [], sentenceIdentifiersRead: [], ...value }),
        applyBookReadingProjection,
        getPrimaryRendererContentIndex,
        refreshCommittedVisibleMarkReadState,
        PageMarkAdvance,
        PageActionReceipt,
        captureVisibleMarkReadNavigation,
        debounce: (callback, delay) => {
            if (deferFractionNavigation && delay === 250) {
                const scheduled = (...args) => { scheduled.pending = args }
                scheduled.pending = null
                scheduled.cancel = () => { scheduled.pending = null }
                scheduled.flush = () => {
                    const args = scheduled.pending
                    scheduled.pending = null
                    if (args) callback(...args)
                }
                fractionSchedulers.push(scheduled)
                return scheduled
            }
            const scheduled = (...args) => callback(...args)
            scheduled.cancel = () => {}
            return scheduled
        },
        runWithNavigationIntent: async (_intent, operation) => operation(),
        applyStoredChromeInsets() {},
        NavigationHUD: class {
            constructor(options) { this.onVisibility = options.onHideNavigationDueToScrollChange }
            refreshAuxiliaryLayout() {}
        },
        createNativeMarkReadRequestCoordinator: options => realCoordinator
            ? createNativeMarkReadRequestCoordinator({ ...options, lifecycleTarget: lifecycle,
                makeRequestID: () => 'viewer-fixture-' + ++coordinatorSequence,
                postMessage: message => requests.push({ message }),
                postControlMessage: message => { controls.push(message); onControl?.(message) },
                scheduleTimeout: (callback, delay) => {
                    const id = ++timerSequence
                    timers.set(id, { callback, delay })
                    return id
                },
                cancelTimeout: id => timers.delete(id),
            })
            : ({ cancelAll() {}, request: async request => {
                requests.push(request)
                return { success: false, errorCode: 'fixture-rejection' }
            } }),
        presentNativeMarkReadPending() {},
        refreshNativeMarkReadBookStateForRecovery,
        bookScopeKey, PageMarkUndoOffer,
        nativeMarkReadCommandMessage: (payload, identity) => ({ ...identity,
            stableSegmentIDs: payload.segments.map(segment => segment.stableSegmentID),
            sentenceIdentifiers: payload.sentenceIdentifiers }),
        stableEbookSegmentIdentityVersion: 1,
        readerDocumentStartedAtMs: () => 1,
        captureReaderArticleProducerOwner: () => producerOwner,
        readerArticleProducerOwnerIsCurrent: () => true,
        ignoreNextIncomingHideNavigation() {},
        ignoreNextIncomingRevealNavigation() {},
        isDocumentLike: value => value === doc,
        isCacheWarmerDocument: () => false,
        getCurrentRendererDocument: renderer => renderer?.getContents?.()[0]?.doc ?? null,
        getPrimaryRendererContent: renderer => renderer?.getContents?.()[0] ?? null,
        visibleRangeForNavigationHUDDocument: () => visibleRange,
        visiblePageSegmentCollectionOptions: (_mode, options) => options,
        visibleTrackingSignatureForResult: (_doc, result) => result.signature,
        buildVisiblePageTrackingStates: (_doc, _progress, _range, result) => ({
            states: result.states, diagnostics: {},
        }),
        shouldInvalidateVisibleSegmentGeometryForReason: () => true,
        MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS: false,
        manabiTimelineMeasure() {}, manabiTimelineMark() {}, cancelAnimationFrame() {},
        clearTimeout: id => timers.delete(id),
        pageTurnMovementDisposition: result => result?.movementDisposition ?? 'not-owned',
        shouldRequestConfirmedPageTurnProgress: () => false,
        lastPositionRestoreCoordinator: { current: null },
        resetReaderTransientState() {},
        markRestorePositionSaveUserInput: reason => userInputMarks.push(reason),
        PAGE_TURN_MOVEMENT_DISPOSITION: { notOwned: 'not-owned' },
        requestAnimationFrame: () => 1,
        setTimeout: (callback, delay) => { const id = ++timerSequence; timers.set(id, { callback, delay }); return id },
    })
    evaluateViewerDeclarations(context,
        ['const manabiSegmentMetadataSidecarSnapshot =', 'const manabiSidecarNumberArray ='])
    const documentKey = vm.runInContext('visibleSegmentDocumentKey', context)
    context.window = context
    context.addEventListener = lifecycle.addEventListener.bind(lifecycle)
    context.removeEventListener = lifecycle.removeEventListener.bind(lifecycle)
    context.top = context
    context.location = { href: 'ebook://fixture/book.epub' }
    context.webkit = { messageHandlers: {
        ebookNativeMarkReadState: { postMessage: packet => packets.push(packet) },
        nativeLookupHitTargetsUpdated: { postMessage() {} },
    } }
    const Reader = vm.runInContext(`${readerClass}
        testTouch(event) {
            if (event.type === 'touchstart') return this.#onMainDocumentTouchStart(event)
            if (event.type === 'touchmove') return this.#onMainDocumentTouchMove(event)
            return this.#onMainDocumentTouchEnd(event)
        }
        testFlush() { this.#flushPendingBookContentHideNavigationDueToScroll('fixture') }
        testRender(reason) { this.#renderPageTrackingButtons(reason) }
        testSample() { return this.#ensureVisiblePageTrackingState() }
        testGoTo(detail) { this.#onGoTo({ detail }) }
        testInstallGoToGuard() { this.#installVisibleRendererGoToGuard() }
        testGoToFailed(detail) { this.#onGoToFailed({ detail }) }
        testInvalidate(reason = 'renderer.relocate') { this.#invalidateVisiblePageSegmentSnapshot(reason) }
        testNewRelocation() { ++this.#relocateSequence }
        testKeydown() { return this.#handleKeydownDetailed({ key: 'ArrowRight' }) }
        testMarkCluster() { return this.#markPageClusterAsRead('visible-screen') }
        testRetireOffer(cutoff) { return this.#retireRecentPageMarkUndoOfferIfAtOrBefore(cutoff) }
        testRunPageTurn(prepare) {
            return this.#runPageTurn({ stage: 'fixture-native-turn', prepare,
                move: () => { throw new Error('held turn must skip movement') } })
        }
        testCommitDocumentScope(doc) {
            return this.#commitDocumentScope(this.#beginDocumentScope({ doc, index: 0 }), 'fixture-document-committed')
        }
        testNativeBookReadProjection(state, details = { passChanged: false }) { return this.#applyNativeBookReadProjection(state, details) }
        testSuccessfulPublication() { return this.#successfulBookReadPublication }
        testInvalidateBookPublication(details) { this.#invalidateBookReadProjection(details) }
    }; Reader`, context)
    const reader = new Reader()
    context.reader = reader
    // Startup adapter for the actual shipping native scrub entrypoint.
    vm.runInContext(source.slice(source.indexOf('const readerProgressScrubDocuments = new WeakMap();'),
        source.indexOf('\nwindow.manabiTriggerReaderRelocateJump =')), context)
    reader.view = { renderer: { displayedIndex: 0, getContents: () => [{ index: 0, doc }] },
        goRight: async () => { moves.push('right'); return true },
        goLeft: async () => { moves.push('left'); return true },
        goToFraction: async fraction => { moves.push(`fraction:${fraction}`); return true } }
    reader.refreshNativeLookupHitTargets = () => {}
    const state = (sentence, isRead = false) => ({ id: 'visible-screen', isRead,
        payload: { stableIdentityVersion: 1, segments: [{ stableSegmentID: `${sentence}-segment`,
            jmdictEntryIds: [1], jmnedictEntryIds: [], searchString: 'word', sentenceIdentifier: sentence }], sentenceIdentifiers: [] } })
    const installPage = (sentence, isRead = false) => {
        const states = [state(sentence, isRead)]
        reader.visiblePageSegmentSnapshot = {
            doc, documentKey: documentKey(doc), visibleRange, generation: reader.visiblePageCollectionGeneration,
            includeSegmentMetadata: true, includeClientRects: false,
            result: { signature: sentence, states, visibleSegments: [] },
        }
        return states
    }
    const seedPage = (sentence, isRead = false) => {
        reader.pageTrackingStates = installPage(sentence, isRead)
        reader.pageTrackingStatesGeneration = reader.visiblePageCollectionGeneration
        reader.testRender('fixture-current-page')
    }
    return { reader, Reader, packets, requests, controls, attributes, seedPage, installPage, visibleRange,
        context, doc, timers, moves, lifecycle, retireNavigation, fractionSchedulers, userInputMarks }
}

for (const scenario of ['held short drag', 'cancel', 'reverse', 'replacement', 'resize', 'pagehide', 'account', 'command',
    'second finger', 'control', 'endcap cancel', 'endcap back', 'rtl forward', 'forward']) {
    test('main document swipe waits for release: ' + scenario, async () => {
        const { reader, context, moves, lifecycle } = fixture()
        const endcap = scenario.startsWith('endcap')
        reader.bookEndcap = { visible: endcap }
        reader.isRTL = scenario === 'rtl forward'
        reader.view.next = async () => { moves.push('next'); return true }
        reader.view.prev = async () => { moves.push('prev'); return true }
        const messages = []
        Object.assign(context, {
            innerWidth: 800, innerHeight: 1000, pageDragCommits, recordPageDrag,
            rendererNavigationInFlight, pageTurnMovementDisposition, PAGE_TURN_MOVEMENT_DISPOSITION,
            markRestorePositionSavePageTurnInput() {},
            beginPageTurnPresentation: () => phase => messages.push(phase),
            requestAnimationFrame: callback => callback(),
        })
        const target = { ownerDocument: context.document, closest: selector =>
            endcap ? selector === '.manabi-book-endcap' : scenario === 'control' && selector.includes('button') }
        const backwards = reader.isRTL || endcap
        const send = (type, x, timeStamp) => {
            const finger = { identifier: 5, screenX: backwards ? 800 - x : x, screenY: 100, clientY: 100 }
            return reader.testTouch({ type, timeStamp, target, changedTouches: [finger],
                touches: type === 'touchend' || type === 'touchcancel' ? [] :
                    type === 'touchmove' && scenario === 'second finger' ? [finger, {}] : [finger],
                preventDefault() {} })
        }
        const x = scenario === 'held short drag' ? 424 : 60
        await send('touchstart', 600, 0)
        await send('touchmove', x, 85)
        assert.deepEqual(moves, [])
        if (scenario === 'resize') context.innerWidth = 700
        if (scenario === 'account') reader.bookReadingRuntime = { state: { accountPresentation: 'b' } }
        if (scenario === 'command') {
            await reader.testRunPageTurn(() => ({ skipMove: true, result: false }))
        }
        if (scenario === 'pagehide') lifecycle.dispatchEvent(new Event('pagehide'))
        if (scenario === 'replacement') reader.view.renderer = { ...reader.view.renderer }
        await send(scenario.endsWith('cancel') ? 'touchcancel' : 'touchend',
            scenario === 'reverse' ? 600 : x, 350)
        const expected = scenario.endsWith('forward') ? ['next'] : scenario === 'endcap back' ? ['prev'] : []
        assert.deepEqual(moves, expected)
        assert.deepEqual(messages, endcap || ['control', 'second finger'].includes(scenario) ? [] :
            expected.length ? ['drag', 'release', 'commit'] : ['drag', 'cancel'])
    })
}

for (const replacement of ['relocation', 'account', 'pagehide', 'renderer', 'intent', 'late edge', 'late account', 'edge', 'keyboard']) {
    test('page turn keeps the original visible page until movement: ' + replacement, async () => {
        const f = fixture()
        const attempts = [], ready = [], resets = []
        const { reader, context } = f
        Object.assign(context, {
            rendererNavigationInFlight, pageTurnMovementDisposition, PAGE_TURN_MOVEMENT_DISPOSITION,
            markRestorePositionSavePageTurnInput() {},
            postNativeLookupPageTurnAttemptStarted: (_, token) => attempts.push(token),
            postNativeLookupPageTurnDisplayReady: reason => ready.push(reason),
        })
        reader.bookReadingRuntime = { state: { accountPresentation: 'a' } }
        reader.isRTL = false
        f.seedPage('origin', true)
        const original = reader.visiblePageSegmentSnapshot
        context.webkit.messageHandlers.nativeLookupHitTargetsUpdated.postMessage = message => resets.push(message)
        reader.view.renderer.pageMetrics = async () => {
            if (replacement === 'relocation') reader.testNewRelocation()
            if (replacement === 'account') reader.bookReadingRuntime.state.accountPresentation = 'b'
            if (replacement === 'pagehide') f.lifecycle.dispatchEvent(new Event('pagehide'))
            if (replacement === 'renderer') reader.view.renderer = { ...reader.view.renderer }
            return { page: 1, start: 0 }
        }
        if (replacement === 'intent') {
            context.runWithNavigationIntent = async (_, operation) => {
                reader.testNewRelocation()
                return operation()
            }
        }
        reader.view.goRight = async () => {
            f.moves.push('right')
            if (replacement === 'late edge') reader.testNewRelocation()
            if (replacement === 'late account') reader.bookReadingRuntime.state.accountPresentation = 'b'
            return false
        }
        const keyboard = replacement === 'keyboard'
        const result = keyboard ? await reader.testKeydown()
            : await reader.performLookupNavigationPageTurn({ navigationToken: 'origin' })
        const edge = keyboard || replacement === 'edge'
        assert.equal(result.movementDisposition, edge ? 'no-move' : 'not-owned')
        assert.deepEqual(f.moves, edge || replacement.startsWith('late ') ? ['right'] : [])
        assert.deepEqual(attempts, keyboard ? [] : ['origin'])
        assert.deepEqual(ready, replacement === 'edge' ? ['lookup-navigation.terminal-edge'] : [])
        assert.deepEqual(resets, [])
        assert.equal(reader.visiblePageSegmentSnapshot, original)
        assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    })
}

for (const replacement of ['view', 'runtime', 'account', 'pagehide', 'background', 'relocation']) {
    test('queued commands retain the original viewer and release the queue after ' + replacement, async () => {
        const { reader, context, lifecycle, moves } = fixture()
        Object.assign(context, { queueMicrotask, rendererNavigationInFlight, pageTurnMovementDisposition,
            PAGE_TURN_MOVEMENT_DISPOSITION, markRestorePositionSavePageTurnInput() {} })
        reader.bookReadingRuntime = { state: { accountPresentation: 'a' } }
        let release, measurements = 0
        const firstContact = {}, newerContact = {}, contacts = []
        reader.view.renderer.pageTurnContact = firstContact
        reader.view.goRight = async options => {
            contacts.push(options.supersededTouch)
            moves.push('right')
            return true
        }
        reader.view.renderer.pageMetrics = async () => ({ page: ++measurements })
        const held = reader.testRunPageTurn(() => new Promise(resolve => { release = resolve }))
        const queued = reader.testKeydown()
        reader.view.renderer.pageTurnContact = newerContact
        if (replacement === 'view') reader.view = { ...reader.view }
        if (replacement === 'runtime') reader.bookReadingRuntime = { ...reader.bookReadingRuntime }
        if (replacement === 'account') reader.bookReadingRuntime.state.accountPresentation = 'b'
        if (replacement === 'pagehide') lifecycle.dispatchEvent(new Event('pagehide'))
        if (replacement === 'background') {
            context.document.hidden = true
            lifecycle.dispatchEvent(new Event('visibilitychange'))
            context.document.hidden = false
        }
        if (replacement === 'relocation') reader.testNewRelocation()
        release({ skipMove: true, result: false })
        await held
        const allowed = replacement === 'relocation'
        assert.equal((await queued).movementDisposition, allowed ? 'moved' : 'not-owned')
        assert.equal(measurements, allowed ? 1 : 0)
        assert.deepEqual(moves, allowed ? ['right'] : [])
        assert.equal((await reader.testKeydown()).moved, true)
        assert.equal(moves.length, allowed ? 2 : 1)
        if (allowed) assert.equal(contacts[0], firstContact)
        assert.equal(contacts.at(-1), newerContact)
    })
}

function paintFixture() {
    const f = fixture()
    const { context, reader, doc } = f
    evaluateViewerDeclarations(context, ['const applyNavigationHiddenVisualStateToEbookBody =',
        'const applyNavigationHiddenStateToEbookDocument ='])
    const paints = [], commits = [], stages = [], refreshes = []
    context.document.documentElement = { dataset: { mnbReaderRenderReady: '1' } }
    context.MANABI_DISABLE_NAV_HIDDEN_LAYOUT_CLASSES = false
    context.postEbookNavigationVisibilityToNative = () => {}
    context.webkit.messageHandlers.ebookNativeOverlayState = { postMessage: message => {
        assert.equal(message.navigationPaintOnly, true)
        paints.push([message.targetHidden, message.paintedHidden])
    } }
    Object.assign(doc.body, { style: { getPropertyValue() {} }, ownerDocument: doc,
        __manabiNavigationHiddenDueToScroll: false })
    Object.assign(doc.defaultView, {
        manabi_prepareEbookTrackingPaintNavigationTransition(options) {
            stages.push(options)
            return { staged: true, token: stages.length }
        },
        manabi_commitEbookTrackingPaintNavigationTransition(token) {
            commits.push(token)
            return { committed: true }
        },
        manabi_refreshEbookTrackingPaintNavigationState(hidden, options) {
            refreshes.push([hidden, options.cancelTransitionStage])
        },
    })
    const turn = (hidden, reason) => reader.navHUD.onVisibility(hidden, {
        source: 'relocate.page-turn', context: { reason },
    })
    return { ...f, turn, paints, commits, stages, refreshes }
}

test('reversal after scheduling but before chapter paint never flashes the unpainted target', () => {
    const { doc, reader, turn, paints, commits, stages, refreshes } = paintFixture()
    turn(true, 'page')
    reader.navHUD.onVisibility(true, {
        source: 'relocate.page-turn', context: { bridgeSource: 'relocate.page-turn' },
    })
    assert.deepEqual(commits, [])
    assert.deepEqual(paints, [[true, false]])
    doc.body.__manabiPendingEbookNavigationTransition.commit()
    assert.deepEqual(commits, [1])
    turn(false, 'same-page-swipe')
    stages[0].onCommit()
    assert.equal(stages.length, 1)
    assert.deepEqual(refreshes, [[false, true]])
    assert.deepEqual(paints, [[true, false], [false, false]])
    assert.equal(doc.body.__manabiPendingEbookNavigationTransition, null)
})

test('chapter navigation and loading flushes commit without another page hydration', () => {
    const { doc, context, reader, turn, paints, commits, stages } = paintFixture()
    turn(true, 'navigation')
    assert.deepEqual(commits, [1])
    stages[0].onCommit()
    assert.deepEqual(paints, [[true, false], [true, true]])
    context.document.documentElement.dataset.mnbReaderRenderReady = '0'
    turn(false, 'page')
    assert.deepEqual(commits, [1])
    context.document.documentElement.dataset.mnbReaderRenderReady = '1'
    reader.testFlush()
    assert.deepEqual(commits, [1, 2])
    stages[1].onCommit()
    assert.deepEqual(paints.slice(-2), [[false, true], [false, false]])
    assert.equal(doc.body.__manabiPendingEbookNavigationTransition, null)
})

test('cancelled hydration snaps once, and replacement bodies never receive the old timer', () => {
    const { doc, turn, paints, timers, stages, refreshes } = paintFixture()
    const expiry = () => [...timers.values()].find(timer => timer.delay === 1000).callback()
    turn(true, 'page')
    expiry()
    stages[0].onCommit()
    assert.deepEqual(paints, [[true, false], [true, true]])
    assert.deepEqual(refreshes, [[true, true]])
    turn(false, 'page')
    doc.body = {}
    expiry()
    stages[1].onCommit()
    assert.deepEqual(refreshes, [[true, true]])
    assert.deepEqual(paints.at(-1), [false, true])
})

function installProgressScrubHUD(reader) {
    const endings = []
    reader.navHUD = {
        scrubSession: null,
        endings,
        getCurrentLocationDescriptor: () => ({ fraction: 0.2 }),
        _descriptorFromFraction: fraction => ({ fraction }),
        beginProgressScrubSession() {
            this.scrubSession = { active: true }
        },
        endProgressScrubSession(descriptor, options) {
            endings.push({ session: this.scrubSession, descriptor, options })
            if (this.scrubSession) this.scrubSession.active = false
            this.scrubSession = null
        },
        requestExplicitRelocateHistoryMutation: () => ({ relocationID: 'scrub-release' }),
        cancelExplicitRelocateHistoryMutation() {},
    }
    return reader.navHUD
}

function bookRuntimeFixture(f) {
    class Element extends EventTarget {
        attributes = new Map()
        classList = { add() {}, remove() {} }
        isConnected = true
        hidden = false
        append() {}
        setAttribute(key, value) { this.attributes.set(key, value) }
        getAttribute(key) { return this.attributes.get(key) ?? null }
        removeAttribute(key) { this.attributes.delete(key) }
        querySelector(key) {
            this.nodes ??= new Map()
            if (!this.nodes.has(key)) this.nodes.set(key, new Element())
            return this.nodes.get(key)
        }
        focus() {}
        remove() { this.isConnected = false }
    }
    const requests = [], host = new Element()
    f.doc.defaultView.manabi_applyBookReadingPresentation = () => true
    f.doc.defaultView.manabi_invalidateBookReadingScope = () => {
        f.doc.defaultView.manabi_bookReadingScope = null
    }
    const actionRequests = []
    f.context.webkit.messageHandlers.ebookBookAction = { postMessage: request => actionRequests.push(request) }
    f.context.webkit.messageHandlers.ebookBookReadingState = { postMessage: request => requests.push(request) }
    const runtime = installBookReadingRuntime({ reader: f.reader, view: f.reader.view,
        document: { createElement: () => new Element(), getElementById: () => host },
        window: f.context, documentStartedAtMs: 1,
        applyProjection: (state, details) => f.reader.testNativeBookReadProjection(state, details),
        invalidateProjection: details => f.reader.testInvalidateBookPublication(details),
        onVisibility() {},
    })
    f.reader.bookReadingRuntime = runtime
    runtime.updateLocation()
    const response = (revision = 1, accountPresentation = runtime.state.accountPresentation ?? '1:1',
        readSegmentIdentifiers = runtime.state.state?.readSegmentIdentifiers ?? [],
        sentenceIdentifiersRead = runtime.state.state?.sentenceIdentifiersRead ?? []) => {
        const scope = { articleProgressID: 'book', articleEpochID: 'pass',
            chapterKey: 'a'.repeat(64), chapterEpochID: null }
        return { ok: true, accountPresentation,
            state: { revision, articleProgressID: 'book', articleEpochID: 'pass', scope,
                finished: false, readSegmentIdentifiers, sentenceIdentifiersRead,
                bookReadPresence: 'empty', chapterReadPresence: 'empty' },
            context: { contextID: `context-${revision}`, articleProgressID: 'book', articleEpochID: 'pass', scope,
                isEndPage: false, sectionLocation: 'chapter.xhtml' } }
    }
    const publish = (revision = 1, segments, sentences) => {
        const request = requests.at(-1)
        return runtime.state.apply(request.requestID, { ...response(revision, undefined, segments, sentences),
            location: { sectionURL: request.sectionURL, isEndPage: request.isEndPage, locationRevision: request.locationRevision },
            ...(request.historyRecoveryObservation ? { historyRecoveryObservation: request.historyRecoveryObservation } : {}) })
    }
    const native = (revision = 2) => runtime.state.apply('native', { ...response(revision), nativeRefresh: true,
        location: { ...runtime.state.location, locationRevision: runtime.state.locationRevision } })
    assert.equal(publish(), true)
    const book = { runtime, requests, actionRequests, publish, native, response }
    f.book = book
    return book
}

test('closing the shipping Reader retires unresolved Mark transport before reopening', async () => {
    let reentrantClose
    const f = fixture({ realCoordinator: true,
        onControl: () => { reentrantClose = f.reader.close('fixture-reentrant-close') } })
    const book = bookRuntimeFixture(f)
    f.seedPage('closing-page')
    assert.equal(f.reader.testCommitDocumentScope(f.doc), true,
        'Closing must retain transport ownership for an actual committed chapter scope')
    const oldReader = f.reader, view = oldReader.view
    const page = oldReader.visiblePageSegmentSnapshot, states = oldReader.pageTrackingStates
    const completion = oldReader.markVisiblePageAsRead()
    const joined = completion.then(value => ({ value }), error => ({ error }))
    const original = f.requests[0].message
    const retainedTimer = [...f.timers.values()].find(timer => timer.delay === 15_000)
    assert.ok(retainedTimer)
    assert.equal(oldReader.close('fixture-reopen'), true)
    assert.equal(oldReader.nativeMarkReadRequestCoordinator.pendingCount, 0)
    assert.equal(f.controls.length, 1)
    assert.equal(f.controls[0].manualReadPendingOperation, 'cancel')
    assert.equal(f.controls[0].manualReadPendingObservationToken, original.manualReadPendingObservationToken)
    assert.equal(reentrantClose, false, 'Reader ownership is already closed before native cancellation callouts')
    const outcome = await joined
    assert.equal(outcome.value, undefined)
    assert.equal(outcome.error?.code, 'readerClosed')
    assert.equal(outcome.error?.outcomeUnknown, true)
    assert.equal(oldReader.close('fixture-duplicate-close'), false)

    const replacement = new f.Reader()
    f.context.reader = replacement
    replacement.view = view
    const currentBook = bookRuntimeFixture({ ...f, reader: replacement })
    replacement.visiblePageSegmentSnapshot = { ...page,
        generation: replacement.visiblePageCollectionGeneration }
    replacement.pageTrackingStates = states
    replacement.pageTrackingStatesGeneration = replacement.visiblePageCollectionGeneration
    const currentScope = f.doc.defaultView.manabi_bookReadingScope
    const successor = replacement.markVisiblePageAsRead()
    assert.equal(f.requests.length, 2, 'The reopened Reader owns its own valid pending Mark')
    const current = f.requests.at(-1).message
    assert.notEqual(current.manualReadPendingObservationToken, original.manualReadPendingObservationToken)
    retainedTimer.callback()
    f.lifecycle.dispatchEvent(new Event('pageshow'))
    oldReader.nativeMarkReadRequestCoordinator.resume()
    assert.equal(f.controls.length, 1, 'Closed transport cannot poll or cancel after reopen')
    assert.equal(oldReader.applyMarkSectionAsReadResult({ ...original,
        manualReadPendingState: 'finished', success: true }), false)
    assert.equal(replacement.nativeMarkReadRequestCoordinator.pendingCount, 1)
    assert.strictEqual(f.doc.defaultView.manabi_bookReadingScope, currentScope)
    assert.equal(replacement.applyMarkSectionAsReadResult({ ...current,
        manualReadPendingState: 'finished', success: true }), true)
    assert.equal(await successor, true)
    currentBook.runtime.close()
    book.runtime.close()
})

test('closing the shipping Reader cannot cancel a departed chapter owner', async () => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    f.seedPage('departing-page')
    const completion = f.reader.markVisiblePageAsRead()
    const joined = completion.then(value => ({ value }), error => ({ error }))
    const original = f.requests[0].message
    const retainedTimer = [...f.timers.values()].find(timer => timer.delay === 15_000)
    book.runtime.state.relocate({ sectionURL: 'different-chapter.xhtml', isEndPage: false })
    const controlsBeforeClose = f.controls.length
    assert.equal(f.reader.close('fixture-departed-close'), true)
    assert.equal(f.controls.length, controlsBeforeClose, 'Close retains no departed cancellation permission')
    const outcome = await joined
    assert.equal(outcome.error?.code, 'readerClosed')
    assert.equal(outcome.error?.outcomeUnknown, true)
    retainedTimer.callback()
    f.lifecycle.dispatchEvent(new Event('pageshow'))
    assert.equal(f.controls.length, controlsBeforeClose)
    assert.equal(f.reader.applyMarkSectionAsReadResult({ ...original,
        manualReadPendingState: 'finished', success: true }), false)
    assert.equal(f.reader.nativeMarkReadRequestCoordinator.pendingCount, 0)
    book.runtime.close()
})

test('shipping Reader treats a running history receipt without section ID as status-only', async () => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    f.seedPage('running-history-page')
    const completion = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
    const history = { requestID: message.requestID, manualReadPendingProtocol: 1,
        manualReadPendingObservationToken: message.manualReadPendingObservationToken,
        manualReadPendingHistoryRecovery: true, manualReadPendingOutcomeOnly: true,
        manualReadPendingPresentationAllowed: false }
    assert.equal(f.reader.applyMarkSectionAsReadResult({ ...history,
        manualReadPendingState: 'cancelling' }), false)
    assert.equal(f.reader.nativeMarkReadRequestCoordinator.pendingCount, 1)
    assert.equal(f.reader.nativeMarkReadRequestCoordinator.cancel(message.requestID), false)
    assert.equal(book.requests.length, 1, 'A running history receipt cannot authorize a fresh native query')
    const timer = [...f.timers.values()].find(value => value.delay === 15_000)
    assert.ok(timer)
    timer.callback()
    assert.equal(f.controls.length, 1)
    assert.equal(f.controls[0].manualReadPendingOperation, 'status')
    assert.equal(f.controls[0].manualReadPendingHistoryRecovery, true)
    assert.equal(f.controls[0].manualReadPendingObservationToken, message.manualReadPendingObservationToken)
    assert.equal(f.requests.length, 1, 'History observation cannot replay the original mutation')
    assert.equal(f.reader.applyMarkSectionAsReadResult({ ...history,
        manualReadPendingState: 'finished', success: true }), true)
    assert.equal(await completion, true)
    assert.equal(book.requests.length, 1, 'Terminal truth still waits for native recovery delegation')
    assert.deepEqual(f.moves, [])
    book.runtime.close()
})

test('native Mark success accepted before Reader close retains its original outcome', async () => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    f.seedPage('terminal-before-close')
    const completion = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
    assert.equal(f.reader.applyMarkSectionAsReadResult({ ...message,
        manualReadPendingState: 'finished', success: true }), true)
    assert.equal(f.reader.close('fixture-terminal-won'), true)
    assert.equal(await completion, true)
    assert.equal(f.controls.length, 0, 'An accepted terminal cannot become an unresolved Cancel')
    assert.equal(f.reader.nativeMarkReadRequestCoordinator.pendingCount, 0)
    assert.deepEqual(f.moves, [], 'Closing retires optional advancement after native success')
    book.runtime.close()
})

test('restored shipping Reader refreshes readonly status without reviving its pagehide presentation lifetime', async () => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    f.seedPage('restored-page')
    const completion = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
    f.lifecycle.dispatchEvent(new Event('pagehide'))
    f.lifecycle.dispatchEvent(new Event('pageshow'))
    const proof = { requestID: message.requestID, observationToken: message.manualReadPendingObservationToken }
    assert.equal(f.reader.applyMarkSectionAsReadResult({ requestID: message.requestID,
        manualReadPendingProtocol: 1, manualReadPendingObservationToken: proof.observationToken,
        manualReadPendingState: 'finished', manualReadPendingHistoryRecovery: true,
        manualReadPendingOutcomeOnly: true, manualReadPendingPresentationAllowed: false, success: true }), true)
    await completion
    assert.equal(book.runtime.state.ready, false)
    assert.equal(book.requests.length, 1, 'A terminal result does not authorize its own fresh query')
    const acknowledged = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(book.requests.length, 2)
    assert.deepEqual(book.requests.at(-1).historyRecoveryObservation, proof)
    assert.equal(book.publish(2), true)
    assert.equal(await acknowledged, true)
    assert.equal(book.runtime.state.ready, true)
    assert.equal(f.reader.reacknowledgeHistoryReadingStatus(proof), true)
    assert.equal(f.reader.applyMarkSectionAsReadResult({ requestID: message.requestID,
        manualReadPendingProtocol: 1, manualReadPendingObservationToken: proof.observationToken,
        manualReadPendingState: 'finished', manualReadPendingHistoryRecovery: true,
        manualReadPendingOutcomeOnly: true, manualReadPendingPresentationAllowed: false, success: true }), false)
    assert.equal(book.runtime.state.ready, true, 'Duplicate terminal delivery cannot recreate an old barrier')
    assert.equal(book.requests.length, 2)
    assert.deepEqual(f.moves, [], 'Readonly recovery cannot auto-advance the old Mark')
    assert.equal(f.requests.length, 1, 'The committed mutation is never replayed')
    f.reader.bookReadingRuntime = { ...book.runtime }
    assert.equal(f.reader.failHistoryReadingStatusRecovery(proof), false,
        'An equal-valued replacement runtime cannot inherit the old rejection')
    assert.equal(book.runtime.state.ready, true)
    assert.equal(f.reader.reacknowledgeHistoryReadingStatus(proof), false)
    book.runtime.close()
})

test('ordinary terminal after pagehide acknowledges the subsequent native history receipt', async () => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    f.seedPage('restored-page')
    const completion = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
    f.lifecycle.dispatchEvent(new Event('pagehide'))
    const terminal = { requestID: message.requestID, sectionId: message.sectionId,
        manualReadPendingProtocol: 1,
        manualReadPendingObservationToken: message.manualReadPendingObservationToken,
        manualReadPendingState: 'finished', success: true }
    assert.equal(f.reader.applyMarkSectionAsReadResult(terminal), true)
    await completion
    f.lifecycle.dispatchEvent(new Event('pageshow'))
    const historyTerminal = { ...terminal, manualReadPendingHistoryRecovery: true,
        manualReadPendingOutcomeOnly: true, manualReadPendingPresentationAllowed: false }
    // Core's actual terminalAccepted guard requires this Boolean before it
    // invokes the sole automatic recoverHistoryReadingStatus call.
    assert.equal(f.reader.applyMarkSectionAsReadResult(historyTerminal), true)
    assert.equal(book.requests.length, 1)
    const proof = { requestID: message.requestID,
        observationToken: message.manualReadPendingObservationToken }
    const acknowledged = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(book.requests.length, 2)
    assert.equal(book.publish(2), true)
    assert.equal(await acknowledged, true)
    assert.equal(book.runtime.state.ready, true)
    assert.equal(f.reader.applyMarkSectionAsReadResult(historyTerminal), false)
    assert.equal(f.requests.length, 1)
    assert.deepEqual(f.moves, [])
    book.runtime.close()
})

function restoredBookPassFixture(replacement) {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    f.seedPage('previous-pass-page')
    const completion = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
    f.lifecycle.dispatchEvent(new Event('pagehide'))
    f.lifecycle.dispatchEvent(new Event('pageshow'))
    const publication = book.response(2)
    if (replacement === 'book') {
        for (const value of [publication.state, publication.context]) {
            value.articleEpochID = 'successor-book-pass'
            value.scope.articleEpochID = 'successor-book-pass'
        }
    } else if (replacement === 'chapter') {
        publication.state.scope.chapterEpochID = 'successor-chapter-pass'
    }
    assert.equal(book.runtime.state.apply('native-successor', { ...publication, nativeRefresh: true,
        location: { ...book.runtime.state.location, locationRevision: book.runtime.state.locationRevision } }), true)
    const terminal = { requestID: message.requestID, sectionId: message.sectionId,
        manualReadPendingProtocol: 1,
        manualReadPendingObservationToken: message.manualReadPendingObservationToken,
        manualReadPendingState: 'finished', success: true }
    const historyTerminal = { ...terminal, manualReadPendingHistoryRecovery: true,
        manualReadPendingOutcomeOnly: true, manualReadPendingPresentationAllowed: false }
    return { f, book, completion, message, terminal, historyTerminal,
        proof: { requestID: message.requestID, observationToken: message.manualReadPendingObservationToken } }
}

test('Book recovery relocation admits a fresh Mark after a current same-chapter sample', async t => {
    const { f, book, completion, historyTerminal, proof } = restoredBookPassFixture('unchanged')
    t.after(() => book.runtime.close())
    assert.equal(f.reader.applyMarkSectionAsReadResult(historyTerminal), true)
    assert.equal(await completion, true)
    const recovery = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    const historyRequest = book.requests.at(-1)
    assert.deepEqual(historyRequest.historyRecoveryObservation, proof)
    assert.equal(book.runtime.state.ready, false)

    // Reader's real relocate handler calls this runtime entry point for a
    // page turn, including movement within the same chapter Document.
    assert.equal(book.runtime.updateLocation(true), true)
    const currentRequest = book.requests.at(-1)
    assert.equal(currentRequest.sectionURL, historyRequest.sectionURL)
    assert.ok(currentRequest.locationRevision > historyRequest.locationRevision)
    assert.equal(currentRequest.historyRecoveryObservation, undefined)
    assert.equal(await recovery, false, 'Relocation retires the old native query')
    assert.equal(book.publish(3), true, 'The current ordinary location query supplies fresh native facts')
    assert.equal(book.runtime.state.ready, true)
    const currentContext = book.runtime.state.context
    assert.equal(f.reader.failHistoryReadingStatusRecovery(proof), false,
        'A late native failure cannot withdraw the successor location publication')
    assert.deepEqual(book.runtime.state.context, currentContext)

    f.seedPage('current-location-page')
    const successor = f.reader.markVisiblePageAsRead()
    const fresh = f.requests[1]?.message
    if (fresh) f.reader.applyMarkSectionAsReadResult({ ...fresh,
        manualReadPendingState: 'finished', success: false, errorCode: 'fixture-complete' })
    await successor
    assert.equal(f.requests.length, 2,
        'A retired recovery cannot reject the ready current page as pendingCapacityExceeded')
    assert.deepEqual(fresh.bookReadingScope, currentContext.scope)
    assert.equal(f.reader.failHistoryReadingStatusRecovery(proof), false)
    assert.equal(book.runtime.state.ready, true)
    assert.deepEqual(f.moves, [], 'Read-only recovery does not advance the original page')
})

test('Book recovery relocation leaves unchanged-location failure blocked', async t => {
    const { f, book, completion, historyTerminal, proof } = restoredBookPassFixture('unchanged')
    t.after(() => book.runtime.close())
    assert.equal(f.reader.applyMarkSectionAsReadResult(historyTerminal), true)
    assert.equal(await completion, true)
    const recovery = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    const request = book.requests.at(-1)
    assert.equal(book.runtime.state.apply(request.requestID, {
        ok: false, accountPresentation: book.runtime.state.accountPresentation,
        location: { sectionURL: request.sectionURL, isEndPage: request.isEndPage,
            locationRevision: request.locationRevision },
        historyRecoveryObservation: proof,
    }), false)
    assert.equal(await recovery, false)
    assert.equal(book.runtime.state.ready, false)
    assert.equal(book.native(3), false, 'An unsolicited ordinary sample cannot bypass the retained barrier')
    f.seedPage('unreconciled-page')
    assert.equal(await f.reader.markVisiblePageAsRead(), false)
    assert.equal(f.requests.length, 1)
    assert.equal(f.reader.failHistoryReadingStatusRecovery(proof), true)
})

test('Book recovery relocation before the delegated query cannot rebase the old receipt', async t => {
    const { f, book, completion, historyTerminal, proof } = restoredBookPassFixture('unchanged')
    t.after(() => book.runtime.close())
    assert.equal(f.reader.applyMarkSectionAsReadResult(historyTerminal), true)
    assert.equal(await completion, true)
    assert.equal(book.runtime.state.ready, false)
    assert.equal(book.runtime.updateLocation(true), true)
    assert.equal(book.publish(3), true)
    const currentContext = book.runtime.state.context
    const requestCount = book.requests.length

    const recovery = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    if (book.requests.length > requestCount) {
        // Drain any incorrectly reissued read so the baseline fails on the
        // ownership assertion instead of leaving an unresolved test promise.
        const request = book.requests.at(-1)
        book.runtime.state.apply(request.requestID, { ok: false,
            accountPresentation: book.runtime.state.accountPresentation,
            location: { sectionURL: request.sectionURL, isEndPage: request.isEndPage,
                locationRevision: request.locationRevision },
            historyRecoveryObservation: request.historyRecoveryObservation,
        })
    }
    assert.equal(await recovery, false)
    assert.equal(book.requests.length, requestCount,
        'A delayed native delegation cannot reprepare recovery at the successor location')
    assert.equal(book.runtime.state.ready, true)
    assert.deepEqual(book.runtime.state.context, currentContext)
    f.seedPage('current-before-delegation')
    const successor = f.reader.markVisiblePageAsRead()
    const fresh = f.requests[1]?.message
    if (fresh) f.reader.applyMarkSectionAsReadResult({ ...fresh,
        manualReadPendingState: 'finished', success: false, errorCode: 'fixture-complete' })
    await successor
    assert.equal(f.requests.length, 2)
    assert.equal(f.reader.failHistoryReadingStatusRecovery(proof), false)
    assert.equal(book.runtime.state.ready, true)
})

test('Book recovery relocation before terminal retains the later correlated recovery', async t => {
    const { f, book, completion, historyTerminal, proof } = restoredBookPassFixture('unchanged')
    t.after(() => book.runtime.close())
    assert.equal(book.runtime.updateLocation(true), true)
    assert.equal(book.publish(3), true)
    assert.equal(book.runtime.state.ready, true)
    const movedRevision = book.runtime.state.locationRevision
    assert.equal(f.reader.applyMarkSectionAsReadResult(historyTerminal), true)
    assert.equal(await completion, true)
    assert.equal(book.runtime.state.ready, false,
        'Movement before the terminal cannot excuse its required reading-status recovery')
    const recovery = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(book.requests.at(-1).locationRevision, movedRevision)
    assert.deepEqual(book.requests.at(-1).historyRecoveryObservation, proof)
    assert.equal(book.publish(4), true)
    assert.equal(await recovery, true)
    assert.equal(f.reader.reacknowledgeHistoryReadingStatus(proof), true)
    assert.equal(book.runtime.state.ready, true)
    assert.equal(f.requests.length, 1, 'Recovery observes the original mutation without replaying it')
})

for (const replacement of ['book', 'chapter']) {
    for (const delivery of ['ordinary', 'history']) {
        test(`a successor Book pass admits a fresh Mark after the previous ${replacement} pass ${delivery} terminal`, async () => {
            const { f, book, completion, message, terminal, historyTerminal } = restoredBookPassFixture(replacement)
            f.reader.applyMarkSectionAsReadResult(delivery === 'history' ? historyTerminal : terminal)
            assert.equal(await completion, true, 'The original native commit remains successful')
            assert.equal(book.runtime.state.ready, true, 'Recovery must preserve the accepted successor context')
            f.seedPage('successor-pass-page')
            const successor = f.reader.markVisiblePageAsRead()
            const fresh = f.requests[1]?.message
            if (fresh) f.reader.applyMarkSectionAsReadResult({ ...fresh,
                manualReadPendingState: 'finished', success: false, errorCode: 'fixture-complete' })
            await successor
            assert.equal(f.requests.length, 2,
                'The old recovery must not keep rejecting the ready successor as pendingCapacityExceeded')
            assert.notEqual(fresh.requestID, message.requestID)
            assert.deepEqual(fresh.bookReadingScope, book.runtime.state.context.scope)
            assert.deepEqual(f.moves, [], 'An old pass cannot advance the successor page')
            book.runtime.close()
        })
    }

    test(`a successor Book pass refuses native recovery withdrawal for the previous ${replacement} pass terminal`, async () => {
        const { f, book, completion, historyTerminal, proof } = restoredBookPassFixture(replacement)
        const accepted = f.reader.applyMarkSectionAsReadResult(historyTerminal)
        assert.equal(await completion, true, 'Outcome truth is independent of recovery acknowledgement')
        assert.equal(accepted, false,
            'Core may withdraw native Book actions only when this terminal owns current recovery')
        assert.equal(book.runtime.state.ready, true)
        assert.equal(await f.reader.recoverHistoryReadingStatus(proof), false)
        assert.equal(book.requests.length, 1, 'An old pass cannot request another native sample')
        book.runtime.close()
    })
}

test('a same-pass publication still requires and accepts correlated Book history recovery', async () => {
    const { f, book, completion, historyTerminal, proof } = restoredBookPassFixture('unchanged')
    assert.equal(f.reader.applyMarkSectionAsReadResult(historyTerminal), true)
    assert.equal(await completion, true)
    assert.equal(book.runtime.state.ready, false)
    const recovery = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(book.requests.length, 2)
    assert.deepEqual(book.requests.at(-1).historyRecoveryObservation, proof)
    assert.equal(book.publish(3), true)
    assert.equal(await recovery, true)
    assert.equal(book.runtime.state.ready, true)
    assert.equal(f.requests.length, 1, 'Recovery does not replay the original mutation')
    book.runtime.close()
})

for (const outcome of ['failed', 'unavailable']) {
    test(`a successor Book pass retains the original ${outcome} outcome without authorizing old recovery`, async () => {
        const { f, book, completion, message, historyTerminal } = restoredBookPassFixture('chapter')
        const terminal = outcome === 'failed'
            ? { ...historyTerminal, success: false, errorCode: 'cancelled' }
            : { requestID: message.requestID, manualReadPendingProtocol: 1,
                manualReadPendingObservationToken: message.manualReadPendingObservationToken,
                manualReadPendingState: 'unavailable', manualReadPendingHistoryRecovery: true,
                manualReadPendingOutcomeOnly: true, manualReadPendingPresentationAllowed: false,
                errorCode: 'outcomeUnavailable' }
        const accepted = f.reader.applyMarkSectionAsReadResult(terminal)
        assert.equal(await completion, false)
        assert.equal(f.reader.lastNativeMarkReadRequestOutcome, outcome)
        assert.equal(f.reader.lastNativeMarkReadRequestErrorCode,
            outcome === 'failed' ? 'cancelled' : 'outcomeUnavailable')
        assert.equal(accepted, false)
        assert.equal(book.runtime.state.ready, true)
        f.seedPage('successor-after-terminal')
        const successor = f.reader.markVisiblePageAsRead(), fresh = f.requests[1]?.message
        if (fresh) f.reader.applyMarkSectionAsReadResult({ ...fresh,
            manualReadPendingState: 'finished', success: false, errorCode: 'fixture-complete' })
        await successor
        assert.equal(f.requests.length, 2, 'A retired recovery does not block the current pass')
        assert.deepEqual(fresh.bookReadingScope, book.runtime.state.context.scope)
        book.runtime.close()
    })
}

for (const replacement of ['account', 'chapter']) {
    test(`retained history receipt cannot acknowledge a replacement ${replacement}`, async () => {
        const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
        f.seedPage('restored-page')
        const completion = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
        f.lifecycle.dispatchEvent(new Event('pagehide'))
        const terminal = { requestID: message.requestID, sectionId: message.sectionId,
            manualReadPendingProtocol: 1,
            manualReadPendingObservationToken: message.manualReadPendingObservationToken,
            manualReadPendingState: 'finished', success: true }
        assert.equal(f.reader.applyMarkSectionAsReadResult(terminal), true)
        await completion
        if (replacement === 'account') book.runtime.state.setAccountPresentation('2:1')
        else book.runtime.state.relocate({ sectionURL: 'ebook://fixture/other.xhtml' })
        const requests = book.requests.length
        assert.equal(f.reader.applyMarkSectionAsReadResult({ ...terminal,
            manualReadPendingHistoryRecovery: true, manualReadPendingOutcomeOnly: true,
            manualReadPendingPresentationAllowed: false }), false)
        assert.equal(book.requests.length, requests)
        assert.equal(f.requests.length, 1)
        book.runtime.close()
    })
}

test('late native recovery rejection cannot invalidate an admitted fresh Reader mutation', async () => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    f.seedPage('recovered-page')
    const first = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
    f.lifecycle.dispatchEvent(new Event('pagehide'))
    f.lifecycle.dispatchEvent(new Event('pageshow'))
    const proof = { requestID: message.requestID, observationToken: message.manualReadPendingObservationToken }
    f.reader.applyMarkSectionAsReadResult({ requestID: message.requestID, manualReadPendingProtocol: 1,
        manualReadPendingObservationToken: proof.observationToken, manualReadPendingState: 'finished',
        manualReadPendingHistoryRecovery: true, manualReadPendingOutcomeOnly: true,
        manualReadPendingPresentationAllowed: false, success: true })
    await first
    const acknowledged = f.reader.recoverHistoryReadingStatus(proof)
    await new Promise(resolve => setImmediate(resolve))
    book.publish(2)
    assert.equal(await acknowledged, true)
    f.seedPage('fresh-page')
    const successor = f.reader.markVisiblePageAsRead(), next = f.requests[1].message
    assert.equal(f.reader.nativeMarkReadRequestCoordinator.hasOrdinaryPendingRequests, true)
    assert.equal(f.reader.failHistoryReadingStatusRecovery(proof), false)
    assert.equal(book.runtime.state.ready, true)
    assert.equal(f.reader.nativeMarkReadRequestCoordinator.pendingCount, 1)
    assert.equal(f.reader.applyMarkSectionAsReadResult({ requestID: next.requestID, sectionId: next.sectionId,
        manualReadPendingProtocol: 1, manualReadPendingObservationToken: next.manualReadPendingObservationToken,
        manualReadPendingState: 'finished', success: false, errorCode: 'fixture-rejection' }), true)
    await successor
    book.runtime.close()
})

for (const boundary of ['reader', 'renderer', 'chapter', 'account', 'runtime']) {
    test(`shipping Reader refuses restored status after ${boundary} replacement`, async () => {
        const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
        f.seedPage('old-page')
        const completion = f.reader.markVisiblePageAsRead(), message = f.requests[0].message
        f.lifecycle.dispatchEvent(new Event('pagehide'))
        f.lifecycle.dispatchEvent(new Event('pageshow'))
        const proof = { requestID: message.requestID, observationToken: message.manualReadPendingObservationToken }
        if (boundary === 'reader') f.context.reader = {}
        else if (boundary === 'renderer') f.reader.view.renderer = { getContents: () => [] }
        else if (boundary === 'chapter') {
            f.doc.location.href = 'ebook://fixture/replacement.xhtml'
            book.runtime.updateLocation(true)
        } else if (boundary === 'account') book.runtime.state.setAccountPresentation('2:1')
        else f.reader.bookReadingRuntime = { ...book.runtime }
        const queries = book.requests.length
        assert.equal(f.reader.applyMarkSectionAsReadResult({ requestID: message.requestID,
            manualReadPendingProtocol: 1, manualReadPendingObservationToken: proof.observationToken,
            manualReadPendingState: 'finished', manualReadPendingHistoryRecovery: true,
            manualReadPendingOutcomeOnly: true, manualReadPendingPresentationAllowed: false, success: true }), false)
        assert.equal(await completion, true, 'Retired recovery does not rewrite the committed outcome')
        assert.equal(await f.reader.recoverHistoryReadingStatus(proof), false)
        assert.equal(book.requests.length, queries)
        assert.deepEqual(f.moves, [])
        book.runtime.close()
    })
}

test('invalidating a read page immediately withdraws native read controls and marker', () => {
    const f = fixture()
    f.seedPage('previous-page', true)
    assert.equal(f.packets.at(-1).isRead, true)
    f.reader.testInvalidate()
    assert.equal(f.packets.at(-1).available, false)
    assert.equal(f.packets.at(-1).isRead, false)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
})

test('native Mark publishes busy during demand hydration before posting its command', async () => {
    const f = fixture()
    f.installPage('current-page')
    const operation = f.context.manabi_markVisiblePageAsRead('native', null, 'page-tap')
    assert.equal(f.requests.length, 0)
    assert.equal(f.packets.at(-1).isBusy, true)
    assert.equal(f.packets.at(-1).settledPageActionID, null)
    assert.equal(await operation, false)
    assert.equal(f.requests.length, 1)
    assert.equal(f.packets.at(-1).isBusy, false)
    assert.equal(f.packets.at(-1).settledPageActionID, null)
})

test('a Mark tap after invalidation hydrates the current page instead of posting previous subjects', async () => {
    const f = fixture()
    f.seedPage('previous-page')
    f.reader.testInvalidate()
    f.installPage('current-page')
    await f.reader.markVisiblePageAsRead()
    assert.equal(f.requests.length, 1)
    assert.deepEqual(Array.from(f.requests[0].message.stableSegmentIDs), ['current-page-segment'])
    assert.deepEqual(Array.from(f.requests[0].message.sentenceIdentifiers), [])
})

test('a Mark tap cannot report an invalidated read page as the current page when fresh geometry is unavailable', async () => {
    const f = fixture()
    f.seedPage('previous-page', true)
    f.reader.testInvalidate()
    f.visibleRange.collapsed = true
    assert.equal(await f.reader.markVisiblePageAsRead(), false)
    assert.equal(f.requests.length, 0)
})

test('late Mark completion cannot republish an invalidated page before its replacement sample', async () => {
    const f = fixture()
    f.seedPage('previous-page')
    let settle
    f.reader.nativeMarkReadRequestCoordinator.request = request => {
        f.requests.push(request)
        return new Promise(resolve => { settle = resolve })
    }
    const operation = f.reader.testMarkCluster()
    assert.equal(f.requests.length, 1)
    f.reader.testInvalidate()
    assert.equal(f.packets.at(-1).isBusy, false)
    settle({ success: false, stale: true, errorCode: 'cancelled' })
    await operation
    assert.equal(f.packets.at(-1).available, false)
    assert.equal(f.packets.at(-1).isBusy, false)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
})

test('a page turn during demand hydration cannot retarget the original tap to a populated successor page', async () => {
    const f = fixture()
    f.installPage('original-page')
    const operation = f.reader.markVisiblePageAsRead()
    // The demand read returned its original sample, but its async continuation
    // has not resumed. A same-chapter relocation retains producer/book scope.
    f.reader.testInvalidate()
    f.seedPage('successor-page')
    assert.equal(await operation, false)
    assert.equal(f.requests.length, 0)
})

test('a current page and independent completion action retain their presentation', async () => {
    const f = fixture()
    f.seedPage('current-page', true)
    assert.equal(await f.reader.markVisiblePageAsRead(), true)
    assert.equal(f.requests.length, 0)
    f.reader.completionAction = { type: 'finish', label: 'Finish' }
    f.reader.completionActionBusy = true
    f.reader.testInvalidate()
    f.reader.testRender('fixture-completion')
    assert.equal(f.packets.at(-1).available, true)
    assert.equal(f.packets.at(-1).stateID, 'completion-action:finish')
    assert.equal(f.packets.at(-1).isBusy, true)
})

async function successfulMarkAwaitingAdvance(f, { expectAdvance = true } = {}) {
    f.seedPage('current-page')
    f.reader.nativeMarkReadRequestCoordinator.request = async request => {
        f.requests.push(request)
        f.nextMarkSequence = (f.nextMarkSequence ?? 1) + 1
        return { success: true, stale: false, presentationAllowed: true,
            nativeResult: { stateSnapshotSequence: f.nextMarkSequence }, context: request.context }
    }
    const operation = f.reader.markVisiblePageAsRead()
    // Let the VM's async command cross its Promise realm and reach the held
    // timer without firing that timer or introducing a wall-clock delay.
    await new Promise(resolve => setImmediate(resolve))
    const advance = [...f.timers.values()].filter(timer => timer.delay === 430).at(-1)
    if (expectAdvance) assert.ok(advance, 'A current Mark must retain its delayed advance')
    else assert.equal(advance, undefined, 'Unavailable navigation authority retires the optional timer immediately')
    assert.equal(f.book.publish(f.nextMarkSequence, ['current-page-segment'], ['native-completed-current-page']), true)
    return { operation, advance }
}

for (const continuation of ['unchanged scope', 'same-scope progress', 'producer retirement']) {
    test(`successful Mark retains automatic advance after ${continuation}`, async t => {
        const f = fixture(), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        const event = book.runtime.captureEvent(f.doc)
        assert.ok(event)
        const { operation, advance } = await successfulMarkAwaitingAdvance(f)
        if (continuation === 'same-scope progress') assert.equal(book.native(2), true)
        if (continuation === 'producer retirement') {
            f.context.readerArticleProducerOwnerIsCurrent = () => false
        }
        assert.equal(book.runtime.isEventCurrent(event), true)
        advance.callback()
        assert.equal(await operation, true, 'The durable Mark outcome remains successful')
        assert.deepEqual(f.moves, ['right'])
    })
}

test('same-page native lookup navigation vetoes pending automatic advance without changing native success', async t => {
    const f = fixture(), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    const { operation, advance } = await successfulMarkAwaitingAdvance(f)
    f.retireNavigation()
    advance.callback()
    assert.equal(await operation, true)
    assert.deepEqual(f.moves, [])
})

for (const unavailable of ['missing', 'throwing']) {
    test(`a ${unavailable} navigation-veto capture disables only automatic advance`, async t => {
        const f = fixture(), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        f.doc.defaultView.manabiCaptureAutomaticScrollNavigation = unavailable === 'missing'
            ? undefined : () => { throw new Error('capture unavailable') }
        const { operation } = await successfulMarkAwaitingAdvance(f, { expectAdvance: false })
        assert.equal(await operation, true)
        assert.equal(f.reader.lastNativeMarkReadRequestOutcome, 'committed')
        assert.deepEqual(Array.from(f.reader.articleReadingProgress.readSegmentIdentifiers), ['current-page-segment'])
        assert.deepEqual(Array.from(f.reader.articleReadingProgress.sentenceIdentifiersRead), ['native-completed-current-page'])
        assert.equal(book.native(3), true)
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, [], 'Later publication cannot restore unavailable navigation authority')
        assert.equal(f.requests.length, 1)
    })
}

test('the navigation-veto receipt comes from the actual owner document frame', async t => {
    const f = fixture(), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    let captures = 0
    f.context.manabiCaptureAutomaticScrollNavigation = () => { throw new Error('top viewer must not supply receipt') }
    f.doc.defaultView.manabiCaptureAutomaticScrollNavigation = function () {
        assert.equal(this, f.doc.defaultView)
        captures += 1
        return () => true
    }
    const { operation, advance } = await successfulMarkAwaitingAdvance(f)
    advance.callback()
    assert.equal(await operation, true)
    assert.deepEqual(f.moves, ['right'])
    assert.equal(captures, 1)
})

for (const transition of ['account invalidation', 'unavailable chapter scope', 'runtime replacement']) {
    test(`successful Mark suppresses delayed automatic advance after ${transition}`, async t => {
        const f = fixture(), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        const event = book.runtime.captureEvent(f.doc)
        assert.ok(event)
        const { operation, advance } = await successfulMarkAwaitingAdvance(f)
        if (transition === 'account invalidation') {
            assert.equal(book.runtime.accountDidChange('2:1'), true)
        } else if (transition === 'unavailable chapter scope') {
            assert.equal(book.runtime.state.apply('native', {
                ...book.response(2), ok: false, nativeRefresh: true,
                location: { ...book.runtime.state.location,
                    locationRevision: book.runtime.state.locationRevision },
            }), false)
        } else {
            const replacement = bookRuntimeFixture(f)
            t.after(() => replacement.runtime.close())
        }
        assert.equal(f.reader.bookReadingRuntime.isEventCurrent(event), false)
        advance.callback()
        assert.equal(await operation, true, 'Blocked optional navigation must not discard committed success')
        assert.deepEqual(f.moves, [])
    })
}

for (const failure of ['synchronous LTR', 'rejected LTR', 'rejected RTL']) {
    test(`a ${failure} optional page turn cannot reject an already committed Mark`, async t => {
        const f = fixture(), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        f.reader.isRTL = failure.endsWith('RTL')
        const method = f.reader.isRTL ? 'goLeft' : 'goRight'
        f.reader.view[method] = failure.startsWith('synchronous')
            ? () => { throw new Error('renderer navigation failed') }
            : async () => { throw new Error('renderer navigation failed') }
        const { operation, advance } = await successfulMarkAwaitingAdvance(f)
        advance.callback()
        assert.equal(await operation, true)
        assert.equal(f.reader.lastNativeMarkReadRequestOutcome, 'committed')
        assert.equal(f.requests.length, 1)
    })
}

for (const restored of [false, true]) {
    test(`an older Mark cannot automatically advance after pagehide${restored ? ' and pageshow' : ''}`, async t => {
        const f = fixture(), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        const event = book.runtime.captureEvent(f.doc)
        const { operation, advance } = await successfulMarkAwaitingAdvance(f)
        f.lifecycle.dispatchEvent(new Event('pagehide'))
        f.context.readerArticleProducerOwnerIsCurrent = () => false
        if (restored) f.lifecycle.dispatchEvent(new Event('pageshow'))
        assert.equal(book.runtime.isEventCurrent(event), true,
            'A retained same-account chapter may keep its book scope despite the navigation lifetime changing')
        advance.callback()
        assert.equal(await operation, true)
        assert.equal(f.reader.lastNativeMarkReadRequestOutcome, 'committed')
        assert.deepEqual(f.moves, [])
    })
}

test('a fresh Mark after restoration can advance in its own page lifetime', async t => {
    const f = fixture(), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    const original = await successfulMarkAwaitingAdvance(f)
    f.lifecycle.dispatchEvent(new Event('pagehide'))
    f.lifecycle.dispatchEvent(new Event('pageshow'))
    original.advance.callback()
    assert.equal(await original.operation, true)
    const restored = await successfulMarkAwaitingAdvance(f)
    restored.advance.callback()
    assert.equal(await restored.operation, true)
    assert.deepEqual(f.moves, ['right'])
    assert.equal(f.requests.length, 2)
})

function pendingNativeMark(t, feedbackID = null) {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    f.seedPage('current-page')
    const operation = f.context.manabi_markVisiblePageAsRead('native', null, feedbackID)
    // Observe rejection immediately while the test controls delivery/actor
    // continuations; the original operation still preserves its own result.
    const completion = operation.then(value => ({ value }), error => ({ error }))
    assert.equal(f.requests.length, 1)
    const command = f.requests[0].message
    const deliver = (extra = {}) => f.reader.nativeMarkReadRequestCoordinator.settle({
        requestID: command.requestID, sectionId: command.sectionId,
        manualReadPendingProtocol: 1,
        manualReadPendingObservationToken: command.manualReadPendingObservationToken,
        manualReadPendingState: 'finished', success: true,
        stateSnapshotSequence: 2, ...extra,
    })
    const join = async ({ publish = false } = {}) => {
        await new Promise(resolve => setImmediate(resolve))
        if (publish) assert.equal(book.publish(2, ['current-page-segment'], ['native-completed-current-page']), true)
        const advance = [...f.timers.values()].filter(timer => timer.delay === 430).at(-1)
        advance?.callback()
        return await completion
    }
    const withdrawScope = () => book.runtime.state.apply('native', {
        ...book.response(2), ok: false, nativeRefresh: true,
        location: { ...book.runtime.state.location,
            locationRevision: book.runtime.state.locationRevision },
    })
    return { ...f, book, deliver, join, withdrawScope }
}

for (const transition of ['account before delivery', 'scope before delivery',
    'account after delivery', 'scope after delivery', 'page after delivery',
    'lifetime after delivery', 'reader after delivery']) {
    test(`native Mark success survives ${transition} without projecting or advancing`, async t => {
        const f = pendingNativeMark(t)
        const replace = () => {
            if (transition.startsWith('account')) f.book.runtime.accountDidChange('2:1')
            else if (transition.startsWith('scope')) f.withdrawScope()
            else if (transition.startsWith('page')) f.reader.testInvalidate()
            else if (transition.startsWith('lifetime')) {
                f.lifecycle.dispatchEvent(new Event('pagehide'))
                f.lifecycle.dispatchEvent(new Event('pageshow'))
            }
            else f.context.reader = { isClosed: false }
        }
        if (transition.includes('before')) replace()
        assert.equal(f.deliver(), true)
        if (transition.includes('after')) replace()
        const result = await f.join()
        assert.equal(result.error, undefined)
        assert.equal(result.value, true)
        assert.deepEqual(Array.from(f.reader.optimisticSentenceIdentifiersRead), [])
        assert.deepEqual(Array.from(f.reader.articleReadingProgress.sentenceIdentifiersRead), [])
        assert.deepEqual(f.moves, [])
        assert.equal(f.requests.length, 1)
    })
}

test('a newer accepted native snapshot suppresses old Mark presentation without discarding its success', async t => {
    const f = pendingNativeMark(t)
    assert.equal(f.book.runtime.state.noteManualReadSnapshot(3), true)
    assert.equal(f.deliver(), true)
    const result = await f.join()
    assert.equal(result.value, true)
    assert.equal(result.error, undefined)
    assert.deepEqual(Array.from(f.reader.optimisticSentenceIdentifiersRead), [])
    assert.deepEqual(f.moves, [])
})

test('an authenticated outcome-only native success resolves without Mark projection or automatic advance', async t => {
    const f = pendingNativeMark(t)
    assert.equal(f.deliver({ manualReadPendingOutcomeOnly: true,
        manualReadPendingPresentationAllowed: false }), true)
    const result = await f.join()
    assert.equal(result.value, true)
    assert.equal(result.error, undefined)
    assert.deepEqual(Array.from(f.reader.optimisticSentenceIdentifiersRead), [])
    assert.deepEqual(f.moves, [])
})

test('a projection exception cannot reject a successfully committed native Mark', async t => {
    const f = pendingNativeMark(t)
    f.reader.applyBookReadingProgress = () => { throw new Error('projection unavailable') }
    assert.equal(f.deliver(), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.throws(() => f.book.publish(2, ['current-page-segment'], ['native-completed-current-page']), /projection unavailable/)
    const result = await f.join()
    assert.equal(result.value, true)
    assert.equal(result.error, undefined)
    assert.equal(f.reader.lastNativeMarkReadRequestOutcome, 'committed')
    assert.deepEqual(f.moves, [])
})

test('an authenticated native failure remains false and never projects or advances', async t => {
    const f = pendingNativeMark(t)
    assert.equal(f.deliver({ success: false, errorCode: 'authorityUnavailable' }), true)
    const result = await f.join()
    assert.equal(result.value, false)
    assert.equal(result.error, undefined)
    assert.deepEqual(Array.from(f.reader.optimisticSentenceIdentifiersRead), [])
    assert.deepEqual(f.moves, [])
})

test('a native request exception remains an exception before any committed result', async t => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    f.seedPage('current-page')
    f.reader.nativeMarkReadRequestCoordinator.request = async () => { throw new Error('native request unavailable') }
    await assert.rejects(f.reader.markVisiblePageAsRead(), /native request unavailable/)
    assert.equal(f.requests.length, 0)
    assert.deepEqual(Array.from(f.reader.optimisticSentenceIdentifiersRead), [])
    assert.deepEqual(f.moves, [])
})

test('a current authenticated native Mark success still projects and advances once', async t => {
    const f = pendingNativeMark(t)
    assert.equal(f.deliver(), true)
    const result = await f.join({ publish: true })
    assert.equal(result.value, true)
    assert.equal(result.error, undefined)
    assert.deepEqual(Array.from(f.reader.optimisticSentenceIdentifiersRead), [])
    assert.deepEqual(Array.from(f.reader.articleReadingProgress.readSegmentIdentifiers), ['current-page-segment'])
    assert.deepEqual(Array.from(f.reader.articleReadingProgress.sentenceIdentifiersRead), ['native-completed-current-page'])
    assert.deepEqual(f.moves, ['right'])
    assert.equal(f.requests.length, 1)
})

test('a terminal book publication preserves finished progress without a chapter-scope receipt', t => {
    const f = fixture(), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    assert.equal(book.runtime.state.relocate({ sectionURL: null, isEndPage: true }), true)
    const terminal = book.response(2)
    terminal.state.scope = null
    terminal.state.finished = true
    terminal.context.scope = null
    terminal.context.isEndPage = true
    terminal.context.sectionLocation = null
    assert.equal(book.runtime.state.apply(book.requests.at(-1).requestID, terminal), true)
    assert.equal(f.reader.articleReadingProgress.articleMarkedAsFinished, true)
    assert.equal(f.reader.testSuccessfulPublication(), null)
})

test('a full native publication throwing after the viewer model changes cannot advance or discard committed success', async t => {
    const f = pendingNativeMark(t)
    assert.equal(f.deliver(), true)
    await new Promise(resolve => setImmediate(resolve))
    const originalEndcap = f.reader.bookEndcap
    f.reader.bookEndcap = { setFinished() { throw new Error('endcap publication failed') } }
    assert.throws(() => f.book.publish(2, ['current-page-segment'], ['native-completed-current-page']),
        /endcap publication failed/)
    assert.deepEqual(Array.from(f.reader.articleReadingProgress.readSegmentIdentifiers), [])
    assert.equal(f.book.runtime.state.state, null)
    assert.equal(f.book.runtime.state.context, null)
    assert.equal(f.book.runtime.state.ready, false)
    assert.equal(f.reader.testSuccessfulPublication(), null)
    const result = await f.join()
    assert.equal(result.value, true)
    assert.equal(result.error, undefined)
    assert.deepEqual(f.moves, [])
    f.reader.bookEndcap = originalEndcap
    assert.equal(f.book.runtime.state.refresh(), true)
    assert.equal(f.book.publish(3, ['current-page-segment'], ['native-completed-current-page']), true)
    assert.deepEqual(Array.from(f.reader.articleReadingProgress.readSegmentIdentifiers), ['current-page-segment'])
    assert.equal(f.book.runtime.state.ready, true)
    assert.deepEqual(f.moves, [], 'A fresh display must not replay navigation for the already committed command')
})

for (const succeeded of [false, true]) {
    test(`Mark All returns the native ${succeeded ? 'success count' : 'failure count'} with outcome-only delivery`, async t => {
        const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        f.reader.buildMarkAllSectionsAsReadPayload = () => ({
            stableIdentityVersion: 1, segments: [], sentenceIdentifiers: ['entire-chapter'],
        })
        const operation = f.reader.markAllSectionsAsRead()
        const command = f.requests[0].message
        assert.equal(f.reader.nativeMarkReadRequestCoordinator.settle({
            requestID: command.requestID, sectionId: command.sectionId,
            manualReadPendingProtocol: 1,
            manualReadPendingObservationToken: command.manualReadPendingObservationToken,
            manualReadPendingState: 'finished', success: succeeded,
            stateSnapshotSequence: 2, manualReadPendingOutcomeOnly: true,
            manualReadPendingPresentationAllowed: false,
        }), true)
        assert.equal(await operation, succeeded ? 1 : 0)
        assert.deepEqual(Array.from(f.reader.optimisticSentenceIdentifiersRead), [])
        assert.deepEqual(f.moves, [])
    })
}


for (const chapterOwnsDiagnostics of [false, true]) {
    test(`native settles the page tap only after full publication (chapter supersedes: ${chapterOwnsDiagnostics})`, async t => {
        const feedbackID = 'page-tap'
        const f = pendingNativeMark(t, feedbackID)
        assert.equal(f.packets.at(-1).isBusy, true)
        if (chapterOwnsDiagnostics) {
            f.reader.buildMarkAllSectionsAsReadPayload = () => null
            assert.equal(await f.reader.markAllSectionsAsRead(), 0)
        }
        assert.equal(f.deliver(), true)
        assert.equal((await f.join()).value, true)
        assert.equal(f.packets.at(-1).isBusy, false)
        assert.equal(f.packets.at(-1).settledPageActionID, null)
        assert.equal(f.book.publish(2, chapterOwnsDiagnostics ? [] : ['current-page-segment']), true)
        f.seedPage('current-page', !chapterOwnsDiagnostics)
        assert.equal(f.packets.at(-1).settledPageActionID, feedbackID)
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, chapterOwnsDiagnostics ? [] : ['right'])
    })
}

test('a settled page tap survives layout changes but never follows a same-chapter turn', async t => {
    const f = pendingNativeMark(t, 'origin-tap')
    assert.equal(f.deliver(), true)
    assert.equal((await f.join()).value, true)
    f.installPage('current-page', true)
    assert.equal(f.book.publish(2, ['current-page-segment']), true)
    await new Promise(resolve => setImmediate(resolve))
    f.reader.testInvalidate('font-size-change')
    f.seedPage('current-page', true)
    assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')

    const state = f.book.runtime.state
    assert.equal(f.book.runtime.updateLocation(true), true)
    f.reader.testInvalidate()
    assert.equal(f.book.publish(3, ['current-page-segment']), true)
    f.seedPage('successor-page', false)
    const successor = f.packets.at(-1)
    assert.equal(successor.available, true)
    assert.equal(successor.isRead, false)
    assert.equal(successor.settledPageActionID, null)
    assert.deepEqual(Array.from(state.state.readSegmentIdentifiers), ['current-page-segment'])
})

test('a failed origin sample cannot replay Mark advance on a later chapter refresh', async t => {
    const f = pendingNativeMark(t, 'origin-tap')
    assert.equal(f.deliver(), true)
    assert.equal((await f.join()).value, true)
    f.installPage('current-page', true)
    assert.equal(f.book.publish(2, ['current-page-segment']), true)
    let attempted = false
    Object.defineProperty(f.visibleRange, 'collapsed', { configurable: true, get() {
        attempted = true
        throw new Error('range no longer accessible')
    } })
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(attempted, true)
    assert.deepEqual(f.moves, [])
    Object.defineProperty(f.visibleRange, 'collapsed', { value: false })
    assert.equal(f.book.native(3), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, [])
    f.seedPage('current-page', true)
    assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
})

test('a collapsed origin range cannot hand off a Mark to the next page', async t => {
    const f = pendingNativeMark(t, 'origin-tap')
    assert.equal(f.deliver(), true)
    assert.equal((await f.join()).value, true)
    f.visibleRange.collapsed = true
    assert.equal(f.book.publish(2, ['current-page-segment']), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, [])
    f.visibleRange.collapsed = false
    f.seedPage('current-page', true)
    assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
    assert.equal(f.book.native(3), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, [])
})

test('Mark settlement and advance do not copy the full chapter to check a page', async t => {
    const f = pendingNativeMark(t, 'origin-tap')
    assert.equal(f.deliver(), true)
    assert.equal((await f.join()).value, true)
    const state = f.book.runtime.state
    const readSnapshot = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(state), 'state').get
    let copies = 0
    Object.defineProperty(state, 'state', { get() { copies++; return readSnapshot.call(this) } })
    f.installPage('current-page', true)
    assert.equal(f.book.publish(2, ['current-page-segment'], []), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, ['right'])
    assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
    assert.equal(copies, 0)
})

test('a delayed Mark advertises the settled origin page before automatically turning', async t => {
    const f = pendingNativeMark(t, 'origin-tap')
    const recorded = []
    f.reader.view.goRight = async () => {
        recorded.push(f.packets.at(-1))
        f.reader.testInvalidate()
        return true
    }
    assert.equal(f.deliver(), true)
    assert.equal((await f.join()).value, true)
    assert.deepEqual(recorded, [])

    // A full publication normally waits for two frames to sample the visible
    // page. Its microtask can advance before either frame has a chance to run.
    f.installPage('current-page', true)
    assert.equal(f.book.publish(2, ['current-page-segment']), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal(recorded.length, 1)
    assert.equal(recorded[0].available, true)
    assert.equal(recorded[0].isRead, true)
    assert.equal(recorded[0].settledPageActionID, 'origin-tap')
})

test('a slow full publication advances once after the animation without holding the committed result', async t => {
    const f = pendingNativeMark(t)
    assert.equal(f.deliver(), true)
    const result = await f.join()
    assert.equal(result.value, true, 'Native Mark completes before the delayed publication')
    assert.deepEqual(f.moves, [])
    assert.equal(f.book.publish(2, ['current-page-segment']), true)
    assert.deepEqual(f.moves, [], 'onState must finish before optional navigation')
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, ['right'])
    assert.equal(f.book.native(3), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, ['right'], 'Later publications cannot replay the consumed action')
})

for (const successor of ['Unmark navigation', 'Mark All', 'new page Mark', 'shell page Mark', 'relocation']) {
    test(`a slow publication cannot revive automatic advance after ${successor}`, async t => {
        const f = pendingNativeMark(t)
        assert.equal(f.deliver(), true)
        assert.equal((await f.join()).value, true)
        if (successor === 'Unmark navigation') f.retireNavigation()
        if (successor === 'relocation') f.reader.testInvalidate()
        if (successor === 'Mark All') {
            f.reader.buildMarkAllSectionsAsReadPayload = () => null
            assert.equal(await f.reader.markAllSectionsAsRead(), 0)
        }
        if (successor === 'shell page Mark') {
            f.reader.pageTrackingStates = []
            assert.equal(await f.reader.testMarkCluster(), false)
        }
        if (successor === 'new page Mark') {
            assert.equal(await f.reader.markVisiblePageAsRead('native', 'superseded-account'), false)
        }
        // Even a later projection still containing the old Mark's subjects
        // cannot substitute for its withdrawn user/navigation ownership.
        assert.equal(f.book.publish(2, ['current-page-segment']), true)
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, [])
    })
}

for (const timing of ['before reply', 'during animation', 'excluded control', 'swipe release']) {
    test(`held margin contact owns Mark navigation (${timing})`, async t => {
        const f = pendingNativeMark(t)
        Object.assign(f.context, {
            innerWidth: 800, innerHeight: 1000, pageDragCommits, recordPageDrag,
            rendererNavigationInFlight, pageTurnMovementDisposition, PAGE_TURN_MOVEMENT_DISPOSITION,
            markRestorePositionSavePageTurnInput() {}, beginPageTurnPresentation: () => null,
        })
        f.reader.view.next = async () => { f.moves.push('next'); return true }
        const excluded = timing === 'excluded control'
        if (timing !== 'before reply') {
            assert.equal(f.deliver(), true)
            await new Promise(resolve => setImmediate(resolve))
            assert.ok([...f.timers.values()].some(timer => timer.delay === 430))
        }
        const target = { ownerDocument: f.context.document,
            closest: selector => excluded && selector.includes('button') }
        const send = (type, screenX, timeStamp) => {
            const touch = { identifier: 1, screenX, screenY: 80, clientY: 80 }
            return f.reader.testTouch({ type, target, timeStamp, changedTouches: [touch],
                touches: type === 'touchcancel' || type === 'touchend' ? [] : [touch], preventDefault() {} })
        }
        await send('touchstart', 600, 0)
        await send('touchmove', 580, 50)
        if (timing === 'before reply') assert.equal(f.deliver(), true)
        assert.equal((await f.join({ publish: true })).value, true)
        await new Promise(resolve => setImmediate(resolve))
        const expected = excluded ? ['right'] : []
        assert.deepEqual(f.moves, expected)
        if (timing === 'swipe release') {
            await send('touchend', 100, 600)
            expected.push('next')
            assert.deepEqual(f.moves, expected)
        } else {
            await send('touchcancel', 580, 600)
        }
        assert.equal(f.book.native(3), true)
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, expected, 'Ending the drag cannot replay the old Mark turn')
    })
}

test('explicit native turn admission revokes an in-flight Mark before asynchronous preparation', async t => {
    const f = pendingNativeMark(t)
    let release
    const turn = f.reader.testRunPageTurn(() => new Promise(resolve => { release = resolve }))
    assert.equal(typeof release, 'function')
    assert.equal(f.deliver(), true)
    assert.equal((await f.join({ publish: true })).value, true)
    assert.deepEqual(f.moves, [], 'Mark must not steal navigation during native turn preparation')
    release({ skipMove: true, result: { movementDisposition: 'not-owned' } })
    await turn
    assert.equal(f.book.native(3), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, [], 'Finishing preparation cannot revive the old navigation receipt')
})

for (const cancelled of [false, true]) {
    test(`native Mark ${cancelled ? 'Cancel losing the commit race' : 'without cancellation'} preserves saved state ${cancelled ? 'without' : 'with'} automatic advance`, async t => {
        const f = pendingNativeMark(t)
        if (cancelled) {
            assert.equal(f.reader.nativeMarkReadRequestCoordinator.cancel(f.requests[0].message.requestID), true)
            assert.equal(f.controls.at(-1).manualReadPendingOperation, 'cancel')
        }
        assert.equal(f.deliver(), true)
        const result = await f.join({ publish: true })
        assert.equal(result.error, undefined)
        assert.equal(result.value, true, 'Cancel cannot change an authenticated committed success')
        assert.equal(f.reader.lastNativeMarkReadRequestOutcome, 'committed')
        assert.deepEqual(Array.from(f.reader.articleReadingProgress.readSegmentIdentifiers), ['current-page-segment'])
        assert.deepEqual(Array.from(f.reader.articleReadingProgress.sentenceIdentifiersRead), ['native-completed-current-page'])
        assert.deepEqual(f.moves, cancelled ? [] : ['right'])
    })
}


for (const timing of ['before animation', 'after animation']) {
    test(`full native coverage withdrawal ${timing} permanently consumes the original Mark turn`, async t => {
        const f = pendingNativeMark(t)
        assert.equal(f.deliver(), true)
        await new Promise(resolve => setImmediate(resolve))
        const animation = [...f.timers.values()].find(timer => timer.delay === 430)
        assert.ok(animation)
        if (timing === 'after animation') animation.callback()
        assert.equal(f.book.publish(2, [], []), true,
            'A full native cut withdraws the originally submitted page subjects')
        await new Promise(resolve => setImmediate(resolve))
        animation.callback()
        assert.equal((await f.join()).value, true, 'Withdrawal cannot change native Mark success')
        assert.deepEqual(f.moves, [])
        assert.equal(f.book.runtime.state.refresh(), true)
        assert.equal(f.book.publish(3, ['current-page-segment'], ['native-completed-current-page']), true,
            'An independent later read restores coverage in the same chapter pass')
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, [], 'Restored coverage cannot revive the withdrawn turn')
    })
}

for (const timing of ['before animation', 'after animation']) {
    test(`a partial receipt overtaking full state ${timing} is not definite coverage withdrawal`, async t => {
        const f = pendingNativeMark(t)
        assert.equal(f.deliver(), true)
        await new Promise(resolve => setImmediate(resolve))
        const animation = [...f.timers.values()].find(timer => timer.delay === 430)
        assert.ok(animation)
        if (timing === 'after animation') animation.callback()
        assert.equal(f.book.publish(3, [], []), true)
        // The Core handoff may advance the shell's ordering clock without
        // replacing the full chapter projection. Resume must compare that
        // clock before interpreting the cached membership as current absence.
        assert.equal(f.book.runtime.state.noteManualReadSnapshot(4), true)
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, [])
        assert.equal(f.book.runtime.state.refresh(), true)
        assert.equal(f.book.publish(4, ['current-page-segment'], ['native-completed-current-page']), true)
        await new Promise(resolve => setImmediate(resolve))
        if (timing === 'before animation') animation.callback()
        await new Promise(resolve => setImmediate(resolve))
        assert.equal((await f.join()).value, true)
        assert.deepEqual(f.moves, ['right'], 'Only the current complete sample decides coverage')
    })
}


for (const commit of [2, 4]) {
    test(`withdrawal before delayed Mark reply only cancels turns it supersedes (commit ${commit})`, async t => {
        const f = pendingNativeMark(t, 'origin-tap')
        f.installPage('current-page', true)
        const state = f.book.runtime.state
        for (const revision of [2, 3, 4]) {
            const segments = revision === 3 ? [] : ['current-page-segment']
            assert.equal(state.apply('native', {
                ...f.book.response(revision, undefined, segments, []), nativeRefresh: true,
                location: { ...state.location, locationRevision: state.locationRevision },
            }), true)
            await new Promise(resolve => setImmediate(resolve))
        }
        assert.equal(f.deliver({ stateSnapshotSequence: commit }), true)
        assert.equal((await f.join()).value, true)
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, commit === 2 ? [] : ['right'])
    })
}

test('full native withdrawal already present when the Mark reply arrives consumes advance immediately', async t => {
    const f = pendingNativeMark(t)
    assert.equal(f.book.runtime.state.refresh(), true)
    assert.equal(f.book.publish(2, [], []), true)
    assert.equal(f.deliver(), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.equal([...f.timers.values()].filter(timer => timer.delay === 430).length, 0,
        'The already-present full withdrawal retires the new continuation before its timer')
    assert.equal((await f.join()).value, true)
    assert.equal(f.book.publish(3, ['current-page-segment'], ['native-completed-current-page']), true)
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, [], 'A later restored sample cannot hide withdrawal before registration')
})


for (const action of ['finishBook', 'startChapterOver', 'startBookOver']) {
    test(`admitted native ${action} revokes old Mark movement before its native reply`, async t => {
        const f = pendingNativeMark(t)
        const originalNavigation = captureVisibleMarkReadNavigation(f.doc)
        assert.equal(originalNavigation(), true)
        const command = f.book.runtime.bridge.perform(action, f.book.runtime.state.captureContext())
        command.catch(() => {})
        assert.equal(f.book.actionRequests.length, 1)
        assert.equal(originalNavigation(), false, 'Native action admission retires the original chapter receipt')
        assert.equal(f.deliver(), true)
        assert.equal((await f.join({ publish: true })).value, true)
        assert.deepEqual(Array.from(f.reader.articleReadingProgress.readSegmentIdentifiers), ['current-page-segment'])
        assert.deepEqual(f.moves, [], 'Committed Mark still paints while the newer native action waits')
    })
}

test('a stale Book Actions menu cannot veto the current page Mark', async t => {
    const f = pendingNativeMark(t)
    const originalNavigation = captureVisibleMarkReadNavigation(f.doc)
    await assert.rejects(f.book.runtime.bridge.perform('startBookOver', { contextID: 'old-book-context' }))
    assert.equal(f.book.actionRequests.length, 0)
    assert.equal(originalNavigation(), true)
    assert.equal(f.deliver(), true)
    assert.equal((await f.join({ publish: true })).value, true)
    assert.deepEqual(f.moves, ['right'])
})

test('Book Action admission observer cannot post an old command after reentrant account replacement', async t => {
    const f = fixture(), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    const observe = f.reader.observeNativeNavigationIntent.bind(f.reader)
    f.reader.observeNativeNavigationIntent = () => {
        observe()
        book.runtime.accountDidChange('2:1')
    }
    await assert.rejects(book.runtime.bridge.perform('startBookOver', book.runtime.state.captureContext()))
    assert.equal(book.actionRequests.length, 0)
    assert.equal(book.runtime.bridge.recoveryInfo, null, 'An unsent retired admission cannot reserve status recovery')
})

test('grabbing native progress scrub without movement revokes old Mark movement and preserves committed paint', async t => {
    const f = pendingNativeMark(t)
    const originalNavigation = captureVisibleMarkReadNavigation(f.doc)
    let beginnings = 0
    f.reader.navHUD = { scrubSession: { active: false },
        getCurrentLocationDescriptor: () => ({ fraction: 0.5 }),
        beginProgressScrubSession() { beginnings++; this.scrubSession.active = true } }
    assert.equal(f.context.manabiBeginReaderProgressScrub(), true)
    assert.equal(beginnings, 1)
    assert.equal(originalNavigation(), false)
    assert.equal(f.deliver(), true)
    assert.equal((await f.join({ publish: true })).value, true)
    assert.deepEqual(Array.from(f.reader.articleReadingProgress.readSegmentIdentifiers), ['current-page-segment'])
    assert.deepEqual(f.moves, [])
    const afterBegin = captureVisibleMarkReadNavigation(f.doc)
    assert.equal(f.context.manabiBeginReaderProgressScrub(), true)
    assert.equal(afterBegin(), true, 'A duplicate begin does not become a new navigation intent')
})

test('invalid scrub targets preserve a pending jump and a missing release cancels it', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    f.context.manabiBeginReaderProgressScrub('sheet')
    const session = hud.scrubSession
    const scheduler = f.fractionSchedulers[0]
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.75, 'sheet'), true)
    assert.equal(f.context.manabiScheduleReaderFractionGoTo('', 'sheet'), false)
    assert.deepEqual(scheduler.pending, [0.75, session])

    assert.equal(await f.context.manabiEndReaderProgressScrub(null, false, 'sheet'), true)
    assert.equal(hud.scrubSession, null)
    assert.equal(scheduler.pending, null)
    assert.equal(hud.endings[0].options.cancel, true)
    assert.equal(hud.endings[0].options.releaseFraction, null)
    assert.deepEqual(f.moves, [])
})

test('a stale scrub owner cannot cancel or end its successor session', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    assert.equal(f.context.manabiBeginReaderProgressScrub('sheet-old'), true)
    const oldSession = hud.scrubSession
    assert.equal(f.context.manabiBeginReaderProgressScrub('sheet-new'), true)
    const successor = hud.scrubSession
    assert.notEqual(successor, oldSession)
    assert.equal(hud.endings.length, 1)
    assert.equal(hud.endings[0].options.cancel, true)
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.75, 'sheet-new'), true)
    const scheduler = f.fractionSchedulers[0]
    assert.deepEqual(scheduler.pending, [0.75, successor])

    assert.equal(f.context.manabiCancelScheduledReaderFractionGoTo('sheet-old'), false)
    assert.equal(await f.context.manabiEndReaderProgressScrub(0.8, false, 'sheet-old'), false)
    assert.equal(hud.scrubSession, successor)
    assert.equal(successor.active, true)
    assert.deepEqual(scheduler.pending, [0.75, successor])
    assert.deepEqual(f.moves, [])

    assert.equal(await f.context.manabiEndReaderProgressScrub(null, true, 'sheet-new'), true)
    assert.equal(hud.scrubSession, null)
    assert.equal(scheduler.pending, null)
})

test('a tokenless begin cannot replace an active owned scrub or record user intent', () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    assert.equal(f.context.manabiBeginReaderProgressScrub('sheet-owner'), true)
    const ownedSession = hud.scrubSession
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.65, 'sheet-owner'), true)
    const scheduler = f.fractionSchedulers[0]
    const pending = scheduler.pending
    const markCount = f.userInputMarks.length

    assert.equal(f.context.manabiBeginReaderProgressScrub(), false)
    assert.equal(hud.scrubSession, ownedSession)
    assert.equal(hud.scrubSession.ownerID, 'sheet-owner')
    assert.deepEqual(scheduler.pending, pending)
    assert.equal(f.userInputMarks.length, markCount)
})

test('a queued scrub fraction is discarded after its Reader view is replaced', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    const originalView = f.reader.view
    assert.equal(f.context.manabiBeginReaderProgressScrub('sheet-owner'), true)
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.8, 'sheet-owner'), true)
    const scheduler = f.fractionSchedulers[0]
    assert.deepEqual(scheduler.pending, [0.8, hud.scrubSession])

    f.reader.view = { goToFraction: async fraction => { f.moves.push(`replacement:${fraction}`); return true } }
    scheduler.flush()

    assert.notEqual(f.reader.view, originalView)
    assert.deepEqual(f.moves, [])
    assert.equal(f.context.manabiCancelScheduledReaderFractionGoTo('sheet-owner'), false)
    assert.equal(await f.context.manabiEndReaderProgressScrub(0.8, false, 'sheet-owner'), false)
    assert.equal(hud.scrubSession.active, true)
})

test('legacy tokenless scrub calls continue to work with an unowned session', async () => {
    const f = fixture()
    const hud = installProgressScrubHUD(f.reader)
    assert.equal(f.context.manabiBeginReaderProgressScrub(), true)
    assert.equal(hud.scrubSession.ownerID, null)
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.5), true)
    assert.equal(f.context.manabiCancelScheduledReaderFractionGoTo(), true)
    assert.equal(await f.context.manabiEndReaderProgressScrub(null, true), true)
    assert.equal(hud.scrubSession, null)
})

test('same-page progress refresh keeps the displayed marker but a tap hydrates fresh subjects', async () => {
    const f = fixture()
    f.seedPage('previous-projection', true)
    const posted = f.packets.length
    f.reader.applyBookReadingProgress({ readSegmentIdentifiers: [] })
    assert.equal(f.packets.length, posted)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    f.installPage('fresh-projection')
    await f.reader.markVisiblePageAsRead()
    assert.equal(f.requests.length, 1)
    assert.deepEqual(Array.from(f.requests[0].message.stableSegmentIDs), ['fresh-projection-segment'])
})

test('a displayed marker cannot authorize a shell tap after its progress generation expired', async () => {
    const f = fixture()
    f.seedPage('outdated')
    f.reader.applyBookReadingProgress({ readSegmentIdentifiers: ['outdated-segment'] })
    assert.equal(await f.reader.testMarkCluster(), false)
    assert.equal(f.requests.length, 0)
})

test('endcap hides the last read page marker and relinquishes page controls', () => {
    const f = fixture()
    f.seedPage('last-page', true)
    f.reader.bookEndcap = { visible: true }
    f.reader.testRender('book-endcap')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
    assert.equal(f.packets.at(-1).available, false)
})

test('returning to a read last page with HTML controls disabled restores marker geometry', () => {
    const f = fixture()
    const stage = new f.context.HTMLElement()
    let layouts = 0
    const styles = new Map()
    stage.style = { setProperty: (name, value) => styles.set(name, value), removeProperty: name => styles.delete(name) }
    stage.getBoundingClientRect = () => { layouts++; return { width: 420, height: 500 } }
    f.context.document.getElementById = id => id === 'reader-stage' ? stage : null
    f.doc.body.classList = { contains: name => name === 'reader-vertical-writing' }
    f.reader.bookEndcap = { visible: true }

    f.seedPage('last-page', false)
    assert.equal(layouts, 0, 'an unread page does not need marker geometry')
    f.seedPage('last-page', true)
    assert.equal(layouts, 0, 'the hidden publication does not need marker geometry')
    f.reader.bookEndcap.visible = false
    f.reader.testRender('book-endcap')
    assert.equal(f.packets.at(-1).available, true)
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    assert.equal(styles.get('--mnb-ebook-read-marker-side-height'), '500px')
    assert.equal(layouts, 1)
})

test('reversing a chapter load resamples the retained page after withdrawing its controls', async () => {
    const f = fixture()
    const frames = []
    f.context.requestAnimationFrame = callback => frames.push(callback)
    f.context.requestLookupCloseForPageMotion = () => {}
    f.reader.setLoadingIndicator = () => {}
    f.seedPage('before', true)
    const navigation = { index: 1, willLoadNewIndex: true }
    f.reader.testGoTo(navigation)
    assert.equal(f.packets.at(-1).available, false)
    f.reader.testGoToFailed({ navigation, reason: 'swipeReversed' })
    assert.equal(f.reader.pendingNativeLookupHitTargetRefresh?.reason, 'navigation-rollback')
    f.installPage('fresh', false)
    for (let i = 0; i < 2; ++i) frames.splice(0).forEach(run => run())
    assert.equal(f.packets.at(-1).available, true)
    assert.equal(f.packets.at(-1).isRead, false)
    await f.reader.markVisiblePageAsRead()
    assert.deepEqual(Array.from(f.requests[0].message.stableSegmentIDs), ['fresh-segment'])
})

test('opening paint retries the current settled document only, without bypassing the visible content probe', () => {
    for (const change of ['none', 'cleared', 'reader', 'document', 'chapter', 'restore', 'navigating', 'unsettled']) {
        const f = fixture()
        const frames = [], samples = []
        f.context.requestAnimationFrame = callback => frames.push(callback)
        f.context.rendererNavigationInFlight = rendererNavigationInFlight
        f.context.requestLookupCloseForPageMotion = () => {}
        f.reader.initialDisplaySettled = change !== 'unsettled'
        f.reader.loadingPaintPending = true
        f.reader.clearLoadingForRelocatedVisibleContent = async reason => samples.push(reason)
        f.reader.setLoadingIndicator = () => {}
        f.reader.reconcileOpeningPaint()
        assert.deepEqual(samples, [])
        if (change === 'cleared') f.reader.loadingPaintPending = false
        if (change === 'reader') f.context.reader = {}
        if (change === 'document') f.reader.view.renderer.getContents = () => [{ doc: {} }]
        if (change === 'chapter') f.reader.testGoTo({ willLoadNewIndex: true, index: 1 })
        if (change === 'restore') f.context.lastPositionRestoreCoordinator.current = { context: { reader: f.reader } }
        if (change === 'navigating') f.reader.view.renderer.navigationInFlight = true
        frames.splice(0).forEach(run => run())
        assert.deepEqual(samples, change === 'none' ? ['readerOpenResolved'] : [], change)
    }
})

test('a failed chapter load releases its own cover without clearing a same-index successor', () => {
    const f = fixture()
    const loading = [], frames = []
    f.context.requestAnimationFrame = callback => { frames.push(callback); return frames.length }
    f.context.requestLookupCloseForPageMotion = () => {}
    f.reader.setLoadingIndicator = (visible, reason, options) => loading.push({ visible, reason, options })
    const first = { index: 2, willLoadNewIndex: true }
    const replacement = { ...first }
    f.reader.testGoTo(first)
    f.reader.testGoToFailed({ navigation: first, reason: 'rendererNavigationSuperseded' })
    f.reader.testGoTo(replacement)
    frames.forEach(callback => callback())
    assert.deepEqual(loading.map(event => event.visible), [true, true])
    f.reader.testGoToFailed({ navigation: replacement, reason: 'chapter unavailable' })
    assert.deepEqual(loading.map(event => event.visible), [true, true, false])
    assert.equal(loading.at(-1).options.terminal, true)
})

test('a release completing after a replacement begins cannot finalize its successor', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    let finishNavigation
    f.reader.view.goToFraction = () => new Promise(resolve => { finishNavigation = resolve })
    assert.equal(f.context.manabiBeginReaderProgressScrub('old'), true)
    const release = f.context.manabiEndReaderProgressScrub(0.8, false, 'old')
    assert.equal(f.context.manabiBeginReaderProgressScrub('new'), true)
    const successor = hud.scrubSession
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.4, 'new'), true)
    finishNavigation(true)
    await release
    assert.equal(hud.scrubSession, successor)
    assert.equal(hud.endings.length, 1)
    assert.equal(hud.endings[0].options.cancel, true)
    assert.deepEqual(f.fractionSchedulers[0].pending, [0.4, successor])
})

test('terminal unavailability supersedes an identical transient page invalidation', () => {
    const f = fixture()
    f.seedPage('page', true)
    f.reader.testInvalidate()
    const count = f.packets.length
    assert.equal(f.packets.at(-1).reason, 'invalidation:renderer.relocate')
    f.reader.testRender('sync-empty:invalidation:renderer.relocate')
    f.reader.testRender('sync-empty:invalidation:renderer.relocate')
    assert.equal(f.packets.length, count + 1)
    assert.equal(f.packets.at(-1).available, false)
    assert.equal(f.packets.at(-1).reason, 'sync-empty:invalidation:renderer.relocate')
})

test('an early native Mark projection keeps the top bar through auto-turn, return and Undo', async t => {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    const { reader, doc, context } = f
    const { runtime } = book
    const metrics = reader.view.renderer.settledSlideMetricsSnapshot = { index: 0, page: 2, pages: 8 }
    doc.body.dataset = { mnbNativeSidecarContentFingerprint: 'verified' }
    Object.assign(context, { nativeMarkReadCommandMessage, visibleMarkReadSidecarSelection,
        visibleMarkReadSegmentIsRead, segmentEntryIDsForMetadata: () => [7] })
    evaluateViewerDeclarations(context,
        ['const visibleSegmentPreparedEntrySignature =', 'const normalizeArticleReadingProgress ='],
        ['const isEbookContentDocument =', 'const orderedSegmentNodesForDocument ='],
        ['const visibleTrackingSignatureForResult =', 'const hydrationItemForSegmentNode ='],
        ['const buildVisiblePageTrackingStates = ', 'const isZip = '])
    doc.body.classList = { contains: name => name === 'reader-vertical-writing' }
    const older = ['previously-read']
    const page = ['new-mark', ...older]
    const sample = async (ids = page) => {
        f.installPage(ids.join(','))
        Object.assign(reader.visiblePageSegmentSnapshot.result, {
            visibleSegments: ids.map(segmentIdentifier => ({ segmentIdentifier })),
            missingIdentifierCount: 0,
            segmentMetadataBootstrap: {
                byID: new Map(ids.map(sid => [sid, { i: sid, sid, sentenceID: sid, s: '猫' }])),
                segmentIDsBySentenceID: new Map(ids.map(sid => [sid, [sid]])),
            },
        })
        return reader.testSample()
    }
    const publish = (revision, ids, supportRevision = 'support') => {
        const reply = book.response(revision, '1:1', ids)
        Object.assign(reply.state, { manualSupportRevision: supportRevision,
            manualOverlayUnmarkEnabled: true, ownedManualSegmentIDs: ids, ownedManualSentenceIDs: [] })
        runtime.state.refresh()
        assert.equal(runtime.state.apply(book.requests.at(-1).requestID, reply), true)
    }
    const complete = (message, result) => reader.applyMarkSectionAsReadResult({
        requestID: message.requestID, sectionId: message.sectionId, success: true,
        manualReadPendingProtocol: 1, manualReadPendingState: 'finished',
        manualReadPendingObservationToken: message.manualReadPendingObservationToken, ...result,
    })
    publish(2, older, 'before-mark')
    assert.equal((await sample()).isRead, false)
    const markerWrites = []
    const body = context.document.body
    const setAttribute = body.setAttribute
    body.setAttribute = (name, value) => {
        if (name === 'data-page-read-marker-read') markerWrites.push(value)
        setAttribute(name, value)
    }

    const mark = context.manabi_markVisiblePageAsRead('native', '1:1', 'mark-tap')
    assert.deepEqual(Array.from(f.requests[0].message.stableSegmentIDs), ['new-mark'])
    publish(4, page)
    assert.equal((await sample()).canUnmark, false)
    assert.equal(f.packets.at(-1).isBusy, true)
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
    assert.deepEqual(markerWrites, ['true'])
    assert.equal(complete(f.requests[0].message, { stateSnapshotSequence: 3,
        recentMarkUndoAvailable: true, recentMarkUndoRemainingMilliseconds: 9000, manualSupportRevision: 'support' }), true)
    assert.equal(await mark, true)
    assert.deepEqual(markerWrites, ['true'], 'the receipt must not reset the published green bar')
    assert.deepEqual(f.moves, [])

    const outgoing = []
    reader.view.goRight = async () => {
        outgoing.push({ markerWrites: [...markerWrites], canUnmark: f.packets.at(-1).canUnmark })
        f.moves.push('right')
        metrics.page++
        reader.testNewRelocation()
        reader.testInvalidate()
        return true
    }
    const advance = [...f.timers.values()].find(timer => timer.delay === 430)
    assert.ok(advance)
    advance.callback()
    await new Promise(resolve => setImmediate(resolve))
    assert.deepEqual(f.moves, ['right'])
    assert.deepEqual(outgoing, [{ markerWrites: ['true'], canUnmark: true }],
        'the outgoing page must retain the green bar and expose Undo before moving')
    assert.equal(metrics.page, 3)
    advance.callback()
    assert.equal(runtime.updateLocation(true), true)
    publish(5, page)
    assert.equal((await sample(['unread-neighbor'])).isRead, false)
    assert.deepEqual(markerWrites, ['true', 'false'])

    metrics.page = 2
    reader.testNewRelocation()
    reader.testInvalidate()
    assert.equal(runtime.updateLocation(true), true)
    publish(6, page)
    assert.equal((await sample()).canUnmark, true)
    assert.deepEqual(markerWrites, ['true', 'false', 'true'])
    const state = runtime.state
    assert.equal(state.apply('native', {
        ok: false, nativeRefresh: true, publicationReconciling: true,
        accountPresentation: state.accountPresentation,
        location: { ...state.location, locationRevision: state.locationRevision },
    }), false)
    assert.equal(f.packets.at(-1).available, false)
    assert.equal(f.packets.at(-1).canUnmark, false)
    assert.deepEqual(markerWrites, ['true', 'false', 'true'], 'reconciliation must retain the returned page’s bar')
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
    assert.equal(await context.manabi_unmarkVisiblePageAsRead('native', '1:1', 'blocked-undo'), false)
    assert.equal(f.requests.length, 1, 'a retained read marker must not authorize Undo')
    publish(7, page)
    reader.testRender('producer-ready')
    assert.deepEqual(markerWrites, ['true', 'false', 'true'], 'producer readiness must wait for the fresh sample')
    assert.equal((await sample()).canUnmark, true)
    const undo = context.manabi_unmarkVisiblePageAsRead('native', '1:1', 'undo-tap')
    const request = f.requests.at(-1).message
    assert.equal(request.desiredState, 'unmarked')
    assert.deepEqual(Array.from(request.stableSegmentIDs), ['new-mark'])
    assert.equal(complete(request, { stateSnapshotSequence: 8 }), true)
    assert.equal(await undo, true)
    assert.deepEqual(markerWrites, ['true', 'false', 'true'])
    publish(8, older, 'after-undo')
    assert.equal((await sample()).isRead, false)
    assert.deepEqual(markerWrites, ['true', 'false', 'true', 'false'])
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
    assert.equal(f.packets.at(-1).settledPageActionID, 'undo-tap')
    assert.deepEqual(f.moves, ['right'], 'later publications and Undo cannot replay the automatic turn')
})

test('a completed empty sample ends the reconciliation hold without another page turn', async t => {
    const f = fixture(), { runtime, native } = bookRuntimeFixture(f)
    t.after(() => runtime.close())
    f.seedPage('previously-read', true)
    const state = runtime.state
    assert.equal(state.apply('native', {
        ok: false, nativeRefresh: true, publicationReconciling: true,
        accountPresentation: state.accountPresentation,
        location: { ...state.location, locationRevision: state.locationRevision },
    }), false)
    assert.equal(native(2), true)
    f.reader.testRender('producer-ready')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    f.installPage('no-markable-segments')
    f.reader.visiblePageSegmentSnapshot.result.states = []
    assert.equal(await f.reader.testSample(), null)
    assert.equal(f.reader.pageTrackingStatesGeneration, f.reader.visiblePageCollectionGeneration)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
    assert.equal(f.packets.at(-1).available, false)
})

test('a same-chapter relocation clears a read bar held during reconciliation', t => {
    const f = fixture(), { runtime } = bookRuntimeFixture(f)
    t.after(() => runtime.close())
    f.seedPage('outgoing-page', true)
    const state = runtime.state
    assert.equal(state.apply('native', {
        ok: false, nativeRefresh: true, publicationReconciling: true,
        accountPresentation: state.accountPresentation,
        location: { ...state.location, locationRevision: state.locationRevision },
    }), false)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    assert.equal(f.packets.at(-1).available, false)

    f.reader.testNewRelocation()
    f.reader.testInvalidate()
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
    assert.equal(f.packets.at(-1).available, false)
})

for (const clipped of ['older support', 'new mark', 'the only new mark']) {
    test('Undo after reflow clips one edge with ' + clipped + ' but keeps the exact command', async t => {
        const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        f.doc.body.dataset = { mnbNativeSidecarContentFingerprint: 'verified' }
        Object.assign(f.context, { nativeMarkReadCommandMessage, visibleMarkReadSidecarSelection,
            visibleMarkReadSegmentIsRead, segmentEntryIDsForMetadata: () => [7] })
        evaluateViewerDeclarations(f.context, ['const buildVisiblePageTrackingStates = ', 'const isZip = '])
        const page = Array.from({ length: 8 }, (_, i) => 'edge-' + i)
        const older = clipped === 'older support' ? [page[0]]
            : clipped === 'the only new mark' ? page.slice(1) : []
        const marked = page.filter(id => !older.includes(id))
        const neighbor = page.map(id => 'other-' + id)
        const sample = async ids => {
            f.reader.testInvalidate()
            f.installPage(ids.join(','))
            Object.assign(f.reader.visiblePageSegmentSnapshot.result, {
                visibleSegments: ids.map(segmentIdentifier => ({ segmentIdentifier })),
                missingIdentifierCount: 0,
                segmentMetadataBootstrap: {
                    byID: new Map(ids.map(sid => [sid, { i: sid, sid, sentenceID: 'sentence', s: '猫' }])),
                    segmentIDsBySentenceID: new Map([['sentence', ids]]),
                },
            })
            return f.reader.testSample()
        }
        const publish = (revision, ids) => {
            const reply = book.response(revision, '1:1', [...ids, ...neighbor])
            Object.assign(reply.state, { manualSupportRevision: 'rev-' + revision,
                manualOverlayUnmarkEnabled: true, ownedManualSegmentIDs: ids, ownedManualSentenceIDs: [] })
            book.runtime.state.refresh()
            assert.equal(book.runtime.state.apply(book.requests.at(-1).requestID, reply), true)
        }
        const complete = (message, revision) => f.reader.applyMarkSectionAsReadResult({
            requestID: message.requestID, sectionId: message.sectionId, success: true,
            manualReadPendingProtocol: 1, manualReadPendingState: 'finished',
            manualReadPendingObservationToken: message.manualReadPendingObservationToken,
            stateSnapshotSequence: revision, manualSupportRevision: 'rev-' + revision,
            recentMarkUndoAvailable: revision === 3, recentMarkUndoRemainingMilliseconds: 9000,
        })
        publish(2, older)
        assert.equal((await sample(page)).isRead, false)
        const mark = f.reader.markVisiblePageAsRead('page', '1:1')
        await new Promise(resolve => setImmediate(resolve))
        const first = f.requests[0].message
        assert.deepEqual(Array.from(first.stableSegmentIDs), marked)
        assert.equal(complete(first, 3), true)
        assert.equal(await mark, true)
        publish(3, page)
        for (const ids of [neighbor, page.slice(2), [page[7], ...neighbor]]) {
            const unrelated = await sample(ids)
            assert.equal(unrelated.isRead, true)
            assert.equal(unrelated.canUnmark, false)
        }
        assert.equal((await sample(page.slice(1))).canUnmark, true)
        // Reflow may also expose one previously read subject. A large
        // adjacent read region cannot borrow this receipt via a shared edge.
        assert.equal((await sample([...page, ...neighbor])).canUnmark, false)
        assert.equal((await sample([...page, neighbor[0]])).canUnmark, true)
        assert.equal((await sample(page.slice(1))).canUnmark, true)
        const undo = f.context.manabi_unmarkVisiblePageAsRead('page', '1:1', 'undo-tap')
        await new Promise(resolve => setImmediate(resolve))
        const second = f.requests[1].message
        assert.equal(second.desiredState, 'unmarked')
        assert.equal(second.expectedManualSupportRevision, 'rev-3')
        assert.deepEqual(Array.from(second.stableSegmentIDs), marked)
        assert.equal(complete(second, 4), true)
        assert.equal(await undo, true)
        assert.equal(f.packets.at(-1).settledPageActionID, null)
        publish(4, older)
        const after = await sample(page)
        assert.equal(after.isRead, false)
        assert.deepEqual(Array.from(after.payload.segments, item => item.stableSegmentID), marked)
        assert.equal(f.packets.at(-1).requestAction, 'unmark')
        assert.equal(f.packets.at(-1).requestOutcome, 'committed')
        assert.equal(f.packets.at(-1).settledPageActionID, 'undo-tap')
    })
}

for (const interruption of [
    'none', 'expired', 'retired', 'retired before reply', 'replaced account',
    'temporary sync', 'blocked publication', 'chapter return', 'missing catalog',
    'changed chapter pass', 'changed content', 'changed support', 'sync before reply', 'timer suspended',
]) {
    test('contextual Unmark after native Mark with ' + interruption, async t => {
        const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        f.doc.body.dataset = { mnbNativeSidecarContentFingerprint: 'verified' }
        f.context.nativeMarkReadCommandMessage = nativeMarkReadCommandMessage
        f.seedPage('page')
        const marked = f.reader.pageTrackingStates[0]
        marked.payload.nativeSidecarContentFingerprint = 'verified'
        marked.visibleStableSegmentIDs = ['page-segment']
        // The coordinator adds sectionId and the observation token at native handoff.
        const complete = (message, result) => f.reader.applyMarkSectionAsReadResult({
            requestID: message.requestID, sectionId: message.sectionId,
            manualReadPendingProtocol: 1,
            manualReadPendingObservationToken: message.manualReadPendingObservationToken,
            manualReadPendingState: 'finished', success: true, ...result,
        })
        const mark = f.reader.markVisiblePageAsRead('page', '1:1')
        assert.equal(f.requests.length, 1)
        const markMessage = f.requests[0].message
        assert.match(markMessage.sectionId, /^ebook-page:visible-screen:\d+$/)
        const canUndo = ['none', 'temporary sync', 'chapter return', 'missing catalog', 'sync before reply'].includes(interruption)
        const withdraw = details => {
            const state = book.runtime.state
            assert.equal(state.apply('native', { nativeRefresh: true, ok: false,
                accountPresentation: '1:1', location: { ...state.location, locationRevision: state.locationRevision },
                ...details }), false)
            assert.equal(state.ready, false)
            assert.equal(f.packets.at(-1).available, false)
            assert.equal(f.packets.at(-1).canUnmark, false)
        }
        if (interruption === 'sync before reply') withdraw({ publicationReconciling: true })
        if (interruption === 'retired before reply') assert.equal(f.reader.testRetireOffer(2), false)
        assert.equal(complete(markMessage, {
            stateSnapshotSequence: 2, recentMarkUndoAvailable: true,
            manualSupportRevision: 'rev-2', recentMarkUndoRemainingMilliseconds: 9000,
        }), true)
        assert.equal(await mark, true)
        const reply = book.response(2, '1:1', ['page-segment'])
        Object.assign(reply.state, { manualSupportRevision: 'rev-2', manualOverlayUnmarkEnabled: true,
            ownedManualSegmentIDs: ['page-segment'], ownedManualSentenceIDs: [] })
        const publish = projection => {
            book.runtime.state.refresh()
            assert.equal(book.runtime.state.apply(book.requests.at(-1).requestID, projection), true)
        }
        publish(reply)
        if (['temporary sync', 'blocked publication', 'changed support'].includes(interruption)) {
            withdraw({ publicationReconciling: interruption !== 'blocked publication' })
            if (interruption === 'changed support') reply.state.manualSupportRevision = 'rev-3'
            publish(reply)
        } else if (['chapter return', 'missing catalog', 'changed chapter pass', 'changed content'].includes(interruption)) {
            f.doc.location.href = 'ebook://fixture/neighbor.xhtml'
            book.runtime.updateLocation()
            const neighbor = structuredClone(reply)
            neighbor.state.scope.chapterKey = 'b'.repeat(64)
            neighbor.context.sectionLocation = 'neighbor.xhtml'
            neighbor.state.revision = 3
            publish(neighbor)
            assert.equal(f.packets.at(-1).canUnmark, false)
            f.doc.location.href = 'ebook://fixture/chapter.xhtml'
            book.runtime.updateLocation()
            if (interruption === 'missing catalog') withdraw({ awaitingChapterCatalog: true })
            if (interruption === 'changed content') f.doc.body.dataset.mnbNativeSidecarContentFingerprint = 'changed'
            if (interruption === 'changed chapter pass') reply.state.scope.chapterEpochID = 'replacement'
            reply.state.revision = 4
            publish(reply)
        }
        assert.equal(f.reader.articleReadingProgress.manualSupportRevision, reply.state.manualSupportRevision)
        assert.equal(f.reader.testRetireOffer(1), false)
        Object.assign(f.context, { visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead,
            segmentEntryIDsForMetadata: () => [7] })
        const start = source.indexOf('const buildVisiblePageTrackingStates = ')
        const end = source.indexOf('const isZip = ', start)
        vm.runInContext(source.slice(start, end), f.context)
        f.installPage('page', true)
        Object.assign(f.reader.visiblePageSegmentSnapshot.result, {
            visibleSegments: [{ segmentIdentifier: 'page-segment' }],
            segmentMetadataBootstrap: {
                byID: new Map([['page-segment', { i: 'runtime', sid: 'page-segment', sentenceID: 'page' }]]),
                segmentIDsBySentenceID: new Map([['page', ['runtime']]]),
            },
        })
        if (interruption === 'timer suspended') {
            assert.equal((await f.reader.testSample()).canUnmark, true)
            f.context.Date = { now: () => Date.now() + 10000 }
            f.reader.testRender('foreground')
            assert.equal(f.packets.at(-1).canUnmark, false)
        } else if (interruption === 'expired') {
            const expiry = [...f.timers.values()].find(timer => timer.delay === 9000)
            assert.ok(expiry)
            expiry.callback()
        } else if (interruption === 'retired') {
            assert.equal(f.reader.testRetireOffer(2), true)
        } else if (interruption === 'replaced account') {
            book.runtime.state.setAccountPresentation('2:1')
        }
        const unmark = f.reader.unmarkVisiblePageAsRead('page', '1:1')
        // Demand hydration crosses the VM Promise boundary before posting.
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(f.requests.length, canUndo ? 2 : 1)
        if (canUndo) {
            const { message } = f.requests[1]
            if (['chapter return', 'missing catalog'].includes(interruption)) {
                assert.notEqual(message.sectionId, markMessage.sectionId)
                assert.equal(message.sectionId, 'ebook-page:visible-screen:' + f.reader.visiblePageCollectionGeneration)
            } else {
                assert.equal(message.sectionId, markMessage.sectionId)
            }
            assert.notEqual(message.requestID, markMessage.requestID)
            assert.equal(message.desiredState, 'unmarked')
            assert.equal(message.expectedManualSupportRevision, 'rev-2')
            assert.deepEqual(Array.from(message.stableSegmentIDs), ['page-segment'])
            assert.equal(complete(message, { stateSnapshotSequence: reply.state.revision + 1 }), true)
        }
        assert.equal(await unmark, canUndo)
        if (canUndo) {
            assert.equal(f.reader.testRetireOffer(2), false)
            const after = book.response(reply.state.revision + 1, '1:1', [], [])
            Object.assign(after.state, { manualSupportRevision: 'rev-after', manualOverlayUnmarkEnabled: true,
                ownedManualSegmentIDs: [], ownedManualSentenceIDs: [] })
            publish(after)
            const restored = await f.reader.testSample()
            assert.equal(restored.isRead, false)
            assert.equal(restored.canUnmark, false)
            assert.equal(f.packets.at(-1).requestOutcome, 'committed')
            assert.equal(f.packets.at(-1).requestAction, 'unmark')
        }
        assert.deepEqual(f.moves, [])
    })
}

test('the native sheet binding retires only the matching progress owner', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    assert.equal(f.context.manabiBeginReaderProgressScrub('sheet', 'first'), true)
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.4, 'sheet', 'first'), true)
    assert.equal(f.context.manabiBeginReaderProgressScrub('sheet', 'second'), true)
    const current = hud.scrubSession
    assert.equal(f.context.manabiRetireReaderProgressScrub(['first']), false)
    assert.equal(await f.context.manabiEndReaderProgressScrub(0.5, false, 'sheet', 'first'), false)
    assert.equal(hud.scrubSession, current)
    assert.equal(f.context.manabiRetireReaderProgressScrub(['second']), true)
    assert.equal(hud.scrubSession, null)
    assert.equal(f.context.manabiBeginReaderProgressScrub('sheet', 'second'), false)
    assert.deepEqual(f.moves, [])
})

test('a TOC jump to the chapter behind the endcap reaches the renderer', async () => {
    const { reader } = fixture()
    const { renderer } = reader.view
    const target = { index: renderer.displayedIndex, anchor: doc => doc.body }
    const options = { relocationID: 'toc-last-chapter' }
    const calls = []
    renderer.goTo = async (...args) => { calls.push(args); return true }
    reader.testInstallGoToGuard()
    reader.bookEndcap = { visible: true }
    assert.equal(await renderer.goTo(target, options), true)
    assert.equal(calls.length, 1)
    assert.equal(calls[0][0], target)
    assert.equal(calls[0][1].relocationID, options.relocationID)
    assert.equal(calls[0][1].requireNavigationReceipt, true)
    assert.equal(options.requireNavigationReceipt, undefined, 'caller options stay reusable')
    reader.bookEndcap.visible = false
    await renderer.goTo({ index: target.index }, options)
    assert.equal(calls.length, 1, 'an already visible page still skips redundant navigation')
})
