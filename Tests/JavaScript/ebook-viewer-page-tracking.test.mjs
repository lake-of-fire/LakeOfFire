import { confirmedPageTurnProgressDecision } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/confirmed-page-turn-progress.js'
import { createReaderProgressScrubController } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/reader-progress-scrub.js'
import * as restoreCoordination from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-restore-coordination.js'
import { committedNativeEbookSection } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-native-source-request.js'
import { NativeSlidePaintGate } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-slide-paint.js'
import { statusHydrationRadius } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-status-hydration.js'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'
import { PAGE_TURN_MOVEMENT_DISPOSITION, pageTurnMovementDisposition } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/page-turn-coordination.js'
import { installBookReadingRuntime } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-runtime.js'
import { shouldPublishForDocumentFrame } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-document-frame-identity.js'
import { activeRendererContentsForLookup, getPrimaryRendererContentIndex } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/renderer-content.js'
import { PageMarkUndoOffer } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-page-undo.js'
import { bookScopeKey } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-state.js'
import { visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-mark-read-selection.js'
import { applyBookReadingProjection } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-projection.js'
import { PageMarkAdvance } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-page-mark-advance.js'
import { createNativeMarkReadRequestCoordinator, refreshCommittedVisibleMarkReadState, PageActionReceipt, captureVisibleMarkReadNavigation } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/native-mark-read-request.js'
import { refreshNativeMarkReadBookStateForRecovery } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/native-mark-read-request.js'
import { isLookupPresented } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/lookup-interaction-state.js'

// Evaluate the complete shipping Reader class. Only the module/startup adapter
// and DOM/native collaborators are replaced; no command or render method is
// copied into a second implementation.
const source = readFileSync(process.env.MANABI_EBOOK_VIEWER_SOURCE || new URL(
    '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url
), 'utf8')
const classStart = source.indexOf('class Reader {')
const classEnd = source.indexOf('\n}\n', classStart)
const readerClass = source.slice(classStart, classEnd)

function productionVisibleTrackingSignature() {
    function declaration(marker, ending) {
        const start = source.indexOf(marker)
        assert.ok(start >= 0, 'Missing production declaration: ' + marker)
        const end = source.indexOf(ending, start)
        assert.ok(end >= 0, 'Missing production declaration end: ' + marker)
        return source.slice(start, end + ending.length)
    }
    const context = vm.createContext({})
    const production = [
        declaration('const visibleSegmentPreparedEntrySignature =', '\n);'),
        declaration('const isEbookContentDocument =', '\n};'),
        declaration('const visibleTrackingSignatureForResult =', '\n};'),
        'globalThis.__visibleTrackingSignature = visibleTrackingSignatureForResult;',
    ].join('\n')
    vm.runInContext(production, context)
    return context.__visibleTrackingSignature
}

test('shipping EPUB status signature tracks visibility preferences', () => {
    const signature = productionVisibleTrackingSignature()
    const doc = {
        location: { href: 'ebook://fixture/chapter.xhtml' },
        defaultView: { manabi_isEbook: true },
        body: { dataset: {
            mnbTrackingHighlightsEnabled: 'true',
            mnbLearningStatusVisibility: 'automatic',
            mnbShowFamiliar: 'true',
            mnbShowKnown: 'false',
        } },
    }
    const result = { visibleSegments: [{
        segmentIdentifier: 'fixture-segment',
        primaryEntryIDs: ['fixture-entry'],
    }] }
    const baseline = signature(doc, result)
    assert.equal(signature(doc, result), baseline, 'stable preferences should reuse the signature')

    doc.body.dataset.mnbTrackingHighlightsEnabled = 'false'
    const highlightsDisabled = signature(doc, result)
    assert.notEqual(highlightsDisabled, baseline, 'highlight toggle should change the signature')
    assert.equal(signature(doc, result), highlightsDisabled, 'stable disabled preference should reuse the signature')
    doc.body.dataset.mnbTrackingHighlightsEnabled = 'true'
    assert.equal(signature(doc, result), baseline, 'restoring highlights should restore the signature')

    doc.body.dataset.mnbLearningStatusVisibility = 'hidden'
    const learningHidden = signature(doc, result)
    assert.notEqual(learningHidden, baseline, 'learning-status visibility toggle should change the signature')
    assert.equal(signature(doc, result), learningHidden, 'stable hidden preference should reuse the signature')
    doc.body.dataset.mnbLearningStatusVisibility = 'automatic'
    assert.equal(signature(doc, result), baseline, 'restoring learning visibility should restore the signature')

    doc.body.dataset.mnbShowKnown = 'true'
    const knownShown = signature(doc, result)
    assert.notEqual(knownShown, baseline, 'known-word visibility toggle should change the signature')
    doc.body.dataset.mnbShowKnown = 'false'
    assert.equal(signature(doc, result), baseline, 'restoring known visibility should restore the signature')

    doc.body.dataset.mnbShowFamiliar = 'false'
    const familiarHidden = signature(doc, result)
    assert.notEqual(familiarHidden, baseline, 'familiar-word visibility toggle should change the signature')
    doc.body.dataset.mnbShowFamiliar = 'true'
    assert.equal(signature(doc, result), baseline, 'restoring familiar visibility should restore the signature')
})

function fixture({ realCoordinator = false, onControl, deferFractionNavigation = false, onProgressTimer } = {}) {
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
    const pendingNotices = []
    let onPendingCallback = null
    class Element {}
    const context = vm.createContext({
        console, Map, Set, Promise, HTMLElement: Element, Element,
        performance: { now: () => 0 },
        performanceNowMs: () => 0,
        document: {
            body: { dataset: {}, setAttribute: (key, value) => attributes.set(key, value) },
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
            if ((deferFractionNavigation && (delay === 250 || delay === 400)) || (onProgressTimer && delay === 400)) {
                const scheduled = (...args) => { scheduled.pending = args }
                scheduled.pending = null
                scheduled.cancel = () => { scheduled.pending = null }
                scheduled.flush = () => {
                    const args = scheduled.pending
                    scheduled.pending = null
                    if (args) callback(...args)
                }
                if (delay === 250) fractionSchedulers.push(scheduled)
                else if (onProgressTimer) onProgressTimer(scheduled)
                return scheduled
            }
            const scheduled = (...args) => callback(...args)
            scheduled.cancel = () => {}
            return scheduled
        },
        runWithNavigationIntent: async (_intent, operation) => operation(),
        applyStoredChromeInsets() {},
        NavigationHUD: class { refreshAuxiliaryLayout() {} },
        createNativeMarkReadRequestCoordinator: options => {
            onPendingCallback = options.onPending
            return realCoordinator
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
                } })
        },
        presentNativeMarkReadPending(state) { pendingNotices.push(state) },
        refreshNativeMarkReadBookStateForRecovery,
        bookScopeKey, PageMarkUndoOffer,
        nativeMarkReadCommandMessage: (payload, identity) => ({ ...identity,
            stableSegmentIDs: payload.segments.map(segment => segment.stableSegmentID),
            sentenceIdentifiers: payload.sentenceIdentifiers }),
        stableEbookSegmentIdentityVersion: 1,
        readerDocumentStartedAtMs: () => 1,
        captureReaderArticleProducerOwner: () => producerOwner,
        readerArticleProducerIsOptional: ({ producer = context.manabiArticleProducer } = {}) =>
            producer == null && typeof context.webkit?.messageHandlers?.readerArticleProducerReady?.postMessage !== 'function',
        readerArticleProducerOwnerIsCurrent: () => true,
        ignoreNextIncomingHideNavigation() {},
        ignoreNextIncomingRevealNavigation() {},
        isDocumentLike: value => value === doc,
        isCacheWarmerDocument: () => false,
        getCurrentRendererDocument: renderer => renderer?.getContents?.()[0]?.doc ?? null,
        getPrimaryRendererContent: renderer => renderer?.getContents?.()[0] ?? null,
        visibleRangeForNavigationHUDDocument: () => visibleRange,
        NativeSlidePaintGate, statusHydrationRadius, committedNativeEbookSection,
        visiblePageSegmentCollectionOptions: (_mode, options) => options,
        visibleTrackingSignatureForResult: (_doc, result) => result.signature,
        buildVisiblePageTrackingStates: (_doc, _progress, _range, result) => ({
            states: result.states, diagnostics: {},
        }),
        segmentMetadataBootstrap: () => ({ byID: new Map(), segmentIDsBySentenceID: new Map() }),
        shouldInvalidateVisibleSegmentGeometryForReason: () => true,
        MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS: false,
        manabiTimelineMeasure() {}, manabiTimelineMark() {}, cancelAnimationFrame() {},
        clearTimeout: id => timers.delete(id),
        pageTurnMovementDisposition: result => result?.movementDisposition ?? 'not-owned',
        shouldRequestConfirmedPageTurnProgress: () => false,
        lastPositionRestoreCoordinator: { current: null },
        resetReaderTransientState() {},
        isLookupPresented,
        markRestorePositionSaveUserInput: reason => userInputMarks.push(reason),
        PAGE_TURN_MOVEMENT_DISPOSITION: { notOwned: 'not-owned' },
        requestAnimationFrame: () => 1,
        setTimeout: (callback, delay) => { const id = ++timerSequence; timers.set(id, { callback, delay }); return id },
    })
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
        testRender(reason) { this.#renderPageTrackingButtons(reason) }
        testSetVisibleBusy(busy) {
            if (busy) this.#markReadBusyOwners.set('visible-screen', this.#markReadOwner({ document: this.view.renderer.getContents()[0].doc }))
            else this.#markReadBusyOwners.delete('visible-screen')
        }
        testLoadDocument(doc) { this.#onLoad({ detail: { doc, index: 0 } }) }
        testCommitLoadedDocument(doc) { this.#onDocumentCommitted({ detail: { doc } }) }
        testInstallGoToGuard() { this.#installVisibleRendererGoToGuard() }
        testStartChapterTurn() { this.#onGoTo({ detail: { willLoadNewIndex: true } }) }
        testInvalidate(reason = 'renderer.relocate') { this.#invalidateVisiblePageSegmentSnapshot(reason) }
        testRefreshState() { return this.#ensureVisiblePageTrackingState('fixture-resample') }
        testInvalidateProjection(details) { this.#invalidateBookReadProjection(details) }
        testNativeRetirement(sequence) { this.#retireRecentPageMarkUndoOfferIfAtOrBefore(sequence) }
        testMarkCluster() { return this.#markPageClusterAsRead('visible-screen') }
        testTouch(event) {
            if (event.type === 'touchstart') return this.#onMainDocumentTouchStart(event)
            if (event.type === 'touchmove') return this.#onMainDocumentTouchMove(event)
            return this.#onMainDocumentTouchEnd(event)
        }
        testRunPageTurn(prepare) {
            return this.#runPageTurn({ stage: 'fixture-native-turn', prepare,
                move: () => { throw new Error('held turn must skip movement') },
                deferVisiblePageResetUntilMovement: true })
        }
        testCommitDocumentScope(doc) {
            return this.#commitDocumentScope(this.#beginDocumentScope({ doc, index: 0 }), 'fixture-document-committed')
        }
        testNativeBookReadProjection(state, details = { passChanged: false }) { return this.#applyNativeBookReadProjection(state, details) }
        testSuccessfulPublication() { return this.#successfulBookReadPublication }
        testDispatchUpdateReadingProgress(message) { return this.#dispatchUpdateReadingProgressMessage(message) }
        testPostUpdateReadingProgress(message) { return this.#postUpdateReadingProgressMessage(message) }
        testPreviewEnded() { return this.#flushReadAloudMarker() }
        testAdvanceRelocation() { this.#relocateSequence++ }
        testOnRelocate(detail) { return this.#onRelocate({ detail }) }
        testIsBookPositionRefreshNeeded() { return this.#bookPositionRefreshNeeded }
        testSyncNativeSlideRelocateReadMarker(doc, visibleSegmentsResult, reason, options) {
            return this.#syncNativeSlideRelocateReadMarker(doc, visibleSegmentsResult, reason, options)
        }
    }; Reader`, context)
    const reader = new Reader()
    context.reader = reader
    context.createReaderProgressScrubController = createReaderProgressScrubController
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
            doc, visibleRange, generation: reader.visiblePageCollectionGeneration,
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
        context, doc, timers, moves, lifecycle, retireNavigation, fractionSchedulers, userInputMarks,
        pendingNotices, getOnPending: () => onPendingCallback }
}

function sidecarFixture() {
    const f = fixture()
    const { context, doc } = f
    const events = new EventTarget()
    doc.addEventListener = events.addEventListener.bind(events)
    doc.removeEventListener = events.removeEventListener.bind(events)
    doc.defaultView.document = doc
    doc.body.dataset = { mnbNativeSidecarDelivery: 'external' }
    Object.assign(context, {
        activeRendererContentsForLookup, shouldPublishForDocumentFrame,
        applyLayoutSettingsToEbookDocument() {}, applyReaderPresentationStateToDocument() {},
        applyNavigationHiddenStateToEbookDocument() {}, classifySingleMediaDocumentForInitialLayout() {},
        normalizeManabiSegmentWhitespace() {}, installRestorePositionSaveUserInputTracking() {},
        MANABI_TEMP_DISABLE_EBOOK_NATIVE_LOOKUP_HIT_TARGETS: false,
        isEbookContentDocument: () => true,
        visiblePageSegmentCollectionOptions: () => ({
            postLookupTargets: false, prepareLookupIndex: false, hydrateStatuses: false,
            includeSegmentMetadata: false,
        }),
        collectVisibleSegmentNodesFromRange: () => ({ visibleSegments: [] }),
    })
    const start = source.indexOf('const shouldInvalidateVisibleSegmentGeometryForReason =')
    context.shouldInvalidateVisibleSegmentGeometryForReason = vm.runInContext(
        source.slice(start, source.indexOf('const cachedVisibleSegmentCollection', start))
            + 'shouldInvalidateVisibleSegmentGeometryForReason', vm.createContext({}))
    return { ...f, ready: () => events.dispatchEvent(new Event('manabi-external-segment-sidecar-ready')) }
}

test('late sidecar refresh discards geometry only for the displayed, committed chapter', () => {
    const { reader, doc, installPage, ready } = sidecarFixture()
    reader.testLoadDocument(doc)
    installPage('before-sidecar')
    const snapshot = reader.visiblePageSegmentSnapshot
    const generation = reader.nativeLookupHitTargetRefreshGeneration
    ready()
    assert.equal(reader.nativeLookupHitTargetRefreshGeneration, generation)
    reader.testCommitLoadedDocument(doc)
    const { renderer } = reader.view
    const contents = renderer.getContents
    renderer.getContents = () => []
    ready()
    assert.equal(reader.nativeLookupHitTargetRefreshGeneration, generation)
    assert.equal(reader.visiblePageSegmentSnapshot, snapshot)
    renderer.getContents = contents
    doc.__manabiVisibleSegmentCollectionCache = { key: 'before-sidecar' }
    ready()
    assert.equal(reader.visiblePageSegmentSnapshot, null)
    assert.equal(doc.__manabiVisibleSegmentCollectionCache, null)
})

test('Read Aloud waiting for chapter metadata survives its delivery but not a real page change', async () => {
    for (const turn of [false, true]) {
        const { reader, context, doc, installPage, ready } = sidecarFixture()
        reader.testLoadDocument(doc)
        reader.testCommitLoadedDocument(doc)
        installPage('provisional')
        context.viewportBoundsForReaderDocument = () => ({ visibleBounds: {} })
        context.positiveClientRectsForNode = () => [{}]
        context.rectIntersectsBounds = () => true
        context.collectVisibleSegmentNodesFromRange = () => ({
            visibleSegments: [{ segmentMetadata: { sentenceID: 'first' }, node: {} }],
        })
        let deliver
        const pending = new Promise(resolve => { deliver = resolve })
        doc.defaultView.manabi_waitForExternalSegmentSidecar = () => pending
        // Paginator starts waiting before the user taps Play.
        pending.then(ready)
        const request = reader.readAloudPage(doc)
        if (turn) reader.testInvalidate('renderer.relocate')
        deliver()
        const page = await request
        if (turn) assert.equal(page, null)
        else assert.deepEqual([...page.sentenceIdentifiers], ['first'])
    }
})

test('a lookup waiting on a sidecar rechecks the visible chapter and preview state', async () => {
    for (const outcome of ['detached', 'preview', 'current']) {
        const { reader, Reader, doc, timers } = sidecarFixture()
        let release
        doc.defaultView.manabi_waitForExternalSegmentSidecar = () => new Promise(resolve => { release = resolve })
        Reader.prototype.refreshNativeLookupHitTargets.call(reader)
        timers.get(reader.nativeLookupHitTargetRefreshFallbackHandle).callback()
        assert.equal(typeof release, 'function')
        if (outcome === 'detached') reader.view.renderer.getContents = () => []
        if (outcome === 'preview') reader.view.renderer.snapshotPeekActive = true
        release()
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(reader.visiblePageSegmentSnapshot?.doc, outcome === 'current' ? doc : undefined, outcome)
        if (outcome === 'preview') assert.ok(reader.pendingNativeLookupHitTargetRefresh)
    }
})

function restoreFixture() {
    const moves = []
    const view = {
        renderer: { localName: 'foliate-paginator' },
        resolveNavigation: ({ fraction }) => ({ index: 0, anchor: fraction }),
        goToFraction: async fraction => {
            moves.push(fraction)
            const page = Math.round(fraction * 3)
            view.lastLocation = { sectionIndex: 0, fraction: (page + 1) / 4,
                fractionInSection: page / 4, pageFraction: 1 / 4 }
            return true
        },
    }
    const context = vm.createContext({
        ...restoreCoordination, console: { error() {} }, manabiLoadEBookToken: 1,
        reader: { view, completeLastPositionLoad() { this.hasLoadedLastPosition = true },
            completeLastPositionLoadAttempt() { this.hasCompletedLastPositionLoadAttempt = true } },
        lastPositionRestoreCoordinator: new restoreCoordination.LatestRestoreTransactionCoordinator(),
        requestAnimationFrame: callback => callback(),
        ensureRestorePositionSaveUserInputTracking() {},
        runWithNavigationIntent: (_intent, operation) => operation(),
        manabiPublishInitialRestoreResult(result) { context.__manabiInitialRestoreResult = result },
        manabiCreateInitialRestoreResult: value => value,
        finishInitialRestoreRenderReadyGateWithTerminalResult() {},
    })
    context.window = context
    vm.runInContext(source.slice(source.indexOf('const resolveBookRestoreLocator ='),
        source.indexOf('const manabiCreateInitialRestoreResult =')), context)
    vm.runInContext(source.slice(source.indexOf('window.loadLastPosition = async'),
        source.indexOf('window.refreshBookReadingProgress = async')), context)
    const restore = fractionalCompletion => context.loadLastPosition({ cfi: '', fractionalCompletion })
    return { restore, view, moves, context }
}

test('fraction-only restore skips an identical request only while its page is still current', async () => {
    const { restore, view, moves } = restoreFixture()
    await restore(0)
    assert.equal(view.lastLocation.fraction, 0.25)
    await restore(0)
    assert.deepEqual(moves, [0])
    view.lastLocation = { ...view.lastLocation }
    await restore(0)
    assert.deepEqual(moves, [0, 0])
    await restore(0.5)
    assert.deepEqual(moves, [0, 0, 0.5])
    view.lastLocation.fractionInSection = 0
    await restore(0.5)
    assert.deepEqual(moves, [0, 0, 0.5, 0.5])
})

test('an empty native follow-up leaves a pending restore and later relocation alone', async () => {
    const { restore, view, context, moves } = restoreFixture()
    const pending = restore(0.5)
    await context.loadLastPosition({})
    await pending
    assert.equal(context.__manabiInitialRestoreResult.terminalState, 'satisfied')
    await view.goToFraction(1)
    const relocated = view.lastLocation
    await context.loadLastPosition({})
    assert.equal(view.lastLocation, relocated)
    assert.deepEqual(moves, [0.5, 1])
})

test('retrying the current position after a refused restore clears the failure', async () => {
    const { restore, view, context } = restoreFixture()
    await restore(0)
    const navigate = view.goToFraction
    view.goToFraction = async () => false
    await assert.rejects(restore(1), /not accepted/)
    assert.equal(context.__manabiInitialRestoreResult.terminalState, 'failed')
    view.goToFraction = navigate
    await restore(0)
    assert.equal(context.__manabiInitialRestoreResult.terminalState, 'satisfied')
    assert.equal(context.reader.hasLoadedLastPosition, true)
})

test('a navigation receipt for the wrong page cannot authorize position saving', async () => {
    const { restore, view, context } = restoreFixture()
    await restore(0)
    const original = context.__manabiInitialRestoreHandled
    view.goToFraction = async () => true
    context.reader.waitForNextDisplaySettled = async () => ({ reason: 'wrong-page' })
    await assert.rejects(restore(1), /requested position/)
    assert.equal(context.reader.hasLoadedLastPosition, false)
    assert.equal(context.reader.hasCompletedLastPositionLoadAttempt, true)
    assert.equal(context.__manabiInitialRestoreHandled, original)
    assert.equal(context.__manabiInitialRestoreResult.terminalState, 'failed')
})

function readAloudFixture() {
    const result = fixture()
    const { context } = result
    const start = source.indexOf('const rectHasPositiveFiniteSize =')
    const end = source.indexOf('const visibleClientRectsForNode =', start)
    assert.ok(start >= 0 && end > start)
    vm.runInContext(source.slice(start, end), context)
    context.viewportBoundsForReaderDocument = () => ({
        visibleBounds: { left: 360, right: 720, top: 0, bottom: 640 },
    })
    context.CSS = { escape: value => value }
    return result
}

test('Read Aloud follows only a visible previous sentence in the playing chapter', async () => {
    const { reader, doc, context, installPage, retireNavigation } = readAloudFixture()
    installPage('current')
    const marked = new Set()
    const makeSentence = (id, left) => ({
        ownerDocument: doc, isConnected: true, id, left,
        classList: { add: () => marked.add(id), remove: () => marked.delete(id) },
    })
    const nodes = [makeSentence('first', 680), makeSentence('second', 610), makeSentence('third', 320)]
    doc.querySelector = selector => nodes.find(node => selector === `m-s[sid="${node.id}"]`) ?? null
    doc.createRange = () => ({
        selectNodeContents(node) { this.node = node },
        getClientRects() {
            const { left } = this.node
            return [{ left, right: left + 20, top: 10, bottom: 50, width: 20, height: 40 }]
        },
    })
    const moves = []
    const renderer = reader.view.renderer
    let beforeMove = () => {}
    renderer.scrollToReadAloudSentence = async (node, requireCurrent) => {
        beforeMove()
        requireCurrent()
        moves.push(node.id)
    }
    context.DOMException = DOMException
    const mark = (id, follow = true) => reader.setReadAloudSentence(id, 0, 'queue', follow)
    assert.equal(await mark('first', false), true)
    assert.equal(await mark('second'), true)
    assert.deepEqual([...marked], ['second'])
    assert.equal(await reader.setReadAloudSentence('third', 1, 'queue', true), false)
    assert.deepEqual([...marked], ['second'])
    assert.deepEqual(moves, [])
    assert.equal(await mark('third'), true)
    assert.deepEqual(moves, ['third'])
    assert.deepEqual([...marked], ['third'])
    assert.equal(reader.clearReadAloudSentence('retired'), false)
    assert.deepEqual([...marked], ['third'])
    // The user has moved away from the previous sentence. Never snap back.
    nodes[0].left = 740
    await mark('first')
    await mark('second')
    await mark('third', false)
    assert.deepEqual(moves, ['third'])
    await mark('second')
    renderer.scrolled = true
    await mark('third')
    assert.deepEqual([...marked], ['third'])
    assert.deepEqual(moves, ['third'], 'page turns only apply to paginated books')
    renderer.scrolled = false
    await mark('second')
    renderer.pageTurnPreviewActive = true
    assert.equal(await mark('third'), false)
    renderer.pageTurnPreviewActive = false
    // The opening word arrives while the renderer measures the next page.
    // Its sentence already owns a turn from the visible page.
    beforeMove = () => { void reader.setReadAloudSentence('third', 0, 'queue', true, 0, 1) }
    await mark('third')
    assert.deepEqual(moves, ['third', 'third'])
    moves.pop()
    await mark('second')
    beforeMove = retireNavigation
    await mark('third')
    assert.deepEqual(moves, ['third'], 'newer user navigation must win during an asynchronous turn')
    assert.equal(reader.clearReadAloudSentence('queue'), true)
    assert.deepEqual([...marked], [])
})

test('Read Aloud follows a word across a split sentence and keeps the latest preview offset', async () => {
    const { reader, doc, installPage } = readAloudFixture()
    installPage('split')
    const renderer = reader.view.renderer
    const moves = []
    const offsets = []
    const sentence = { ownerDocument: doc, isConnected: true, classList: { add() {}, remove() {} } }
    doc.querySelector = () => sentence
    let cleared = 0
    doc.defaultView.manabi_clearReadAloudWord = () => { cleared++ }
    doc.defaultView.manabi_updateReadAloudWord = (node, start, length) => {
        assert.equal(node, sentence)
        offsets.push([start, length])
        if (!length) return null
        const left = start === 3 ? 540 : 300
        return { startContainer: node, start, getClientRects: () => [
            { left, right: left + 20, top: 10, bottom: 50, width: 20, height: 40 },
        ] }
    }
    renderer.scrollToReadAloudSentence = async (target, requireCurrent) => {
        requireCurrent()
        moves.push(target.start)
    }
    const mark = (start, length) => reader.setReadAloudSentence('split', 0, 'voice', true, start, length)
    await mark(0, 0)
    await mark(0, 3)
    assert.deepEqual(moves, [], 'never return to an offscreen opening word')
    await mark(3, 2)
    await mark(5, 1)
    assert.deepEqual(moves, [5])
    renderer.pageTurnPreviewActive = true
    await mark(6, 2)
    await mark(8, 1)
    renderer.pageTurnPreviewActive = false
    await reader.testPreviewEnded()
    assert.deepEqual(offsets, [[0, 0], [0, 3], [3, 2], [5, 1], [8, 1]])
    assert.deepEqual(moves, [5])
    reader.clearReadAloudSentence('voice')
    assert.equal(cleared, 1)
})

test('pausing an unchanged spoken range cancels its pending page turn and keeps it highlighted', async () => {
    const { reader, doc, context, installPage } = readAloudFixture()
    installPage('split')
    context.DOMException = DOMException
    const sentence = { ownerDocument: doc, isConnected: true, classList: { add() {}, remove() {} } }
    doc.querySelector = () => sentence
    const painted = []
    doc.defaultView.manabi_updateReadAloudWord = (node, start, length) => {
        painted.push([start, length])
        const left = start === 3 ? 540 : 300
        return { startContainer: node, start, getClientRects: () => [
            { left, right: left + 20, top: 10, bottom: 50, width: 20, height: 40 },
        ] }
    }
    const moves = []
    let allowMove
    reader.view.renderer.scrollToReadAloudSentence = async (target, requireCurrent) => {
        await new Promise(resolve => { allowMove = resolve })
        requireCurrent()
        moves.push(target.start)
    }
    const mark = (start, follow, paused = false) =>
        reader.setReadAloudSentence('split', 0, 'voice', follow, start, 1, paused)

    for (const paused of [false, true]) {
        await mark(3, true)
        const pending = mark(5, true)
        assert.equal(typeof allowMove, 'function', 'the renderer must be waiting before the update')
        assert.equal(await mark(5, false, paused), true)
        allowMove()
        allowMove = undefined
        assert.equal(await pending, !paused)
        assert.deepEqual(moves, [5], 'a paint-only update preserves the first turn; a pause cancels the second')
    }
    assert.deepEqual(painted, [[3, 1], [5, 1], [3, 1], [5, 1]], 'pause preserves the current highlight')
})

test('a split spoken word stays on either visible page and anchors a turn at its first fragment', async () => {
    const { reader, doc, installPage } = readAloudFixture()
    installPage('split')
    const sentence = { ownerDocument: doc, isConnected: true, classList: { add() {}, remove() {} } }
    doc.querySelector = () => sentence
    doc.createRange = () => ({
        selectNodeContents(node) { this.node = node },
        getClientRects() { return this.node.getClientRects() },
    })
    const fragment = (id, left) => ({ id, left, getClientRects() {
        return [{ left: this.left, right: this.left + 20, top: 10, bottom: 50, width: 20, height: 40 }]
    } })
    const first = fragment('fallback', 400)
    const second = { ...fragment('range', 300), startContainer: sentence }
    const words = [fragment('before', 540), [first, second], fragment('after', 260)]
    doc.defaultView.manabi_updateReadAloudWord = (_, start, length, options) => {
        assert.equal(options.includeFragments, true)
        return length ? words[start] : null
    }
    const moves = []
    reader.view.renderer.scrollToReadAloudSentence = async (target, requireCurrent) => {
        requireCurrent()
        moves.push(target.id)
    }
    const mark = (start, length = 1) => reader.setReadAloudSentence('split', 0, 'voice', true, start, length)
    await mark(0)
    await mark(1, 2)
    assert.deepEqual(moves, [])
    await mark(2)
    assert.deepEqual(moves, ['after'])

    first.left = 740
    second.left = 680
    words[2].left = 640
    words[0].left = 800
    await mark(0, 0)
    await mark(1, 2)
    assert.deepEqual(moves, ['after'], 'the later fragment is visible on the new page')
    await mark(0)
    assert.deepEqual(moves, ['after', 'before'])

    words[0].left = 540
    first.left = 320
    second.left = 280
    await mark(1, 2)
    assert.deepEqual(moves, ['after', 'before', 'fallback'])
})

test('a playing seek within one sentence follows the next spoken word unless navigation intervenes', async () => {
    const { reader, doc, installPage, retireNavigation } = readAloudFixture()
    installPage('split')
    const sentence = { ownerDocument: doc, isConnected: true, classList: { add() {}, remove() {} } }
    doc.querySelector = () => sentence
    doc.defaultView.manabi_updateReadAloudWord = (node, start, length) => {
        if (!length) return null
        const left = start === 3 ? 540 : 300
        return { startContainer: node, start, getClientRects: () => [
            { left, right: left + 20, top: 10, bottom: 50, width: 20, height: 40 },
        ] }
    }
    const moves = []
    reader.view.renderer.scrollToReadAloudSentence = async (target, requireCurrent) => {
        requireCurrent()
        moves.push(target.start)
    }
    const mark = (start, length, follow = true) => reader.setReadAloudSentence('split', 0, 'voice', follow, start, length)
    for (const mode of ['manual', 'paused', 'playing']) {
        await mark(3, 1)
        await mark(0, 0, mode !== 'paused')
        if (mode === 'manual') retireNavigation()
        assert.deepEqual(moves, [], 'the empty marker itself cannot turn a page')
        await mark(25, 2)
        await mark(27, 1)
        assert.deepEqual(moves, mode === 'playing' ? [25] : [])
    }
})

test('Read Aloud restores only the latest preview marker in the same document and queue', async () => {
    const { reader, doc } = readAloudFixture()
    const renderer = reader.view.renderer
    const marked = new Set()
    doc.querySelector = selector => ({
        ownerDocument: doc, isConnected: true,
        classList: { add: () => marked.add(selector), remove: () => marked.delete(selector) },
    })
    renderer.scrollToReadAloudSentence = () => assert.fail('preview ended with an unsolicited turn')
    const mark = (id, owner = 'a') => reader.setReadAloudSentence(id, 0, owner, true)
    await mark('first')
    renderer.pageTurnPreviewActive = true
    await mark('second')
    await mark('third')
    assert.deepEqual([...marked], ['m-s[sid="first"]'])
    renderer.snapshotPeekActive = true
    renderer.pageTurnPreviewActive = false
    await reader.testPreviewEnded()
    renderer.snapshotPeekActive = false
    reader.handleRendererSnapshotPeekEnd()
    assert.deepEqual([...marked], ['m-s[sid="third"]'])

    renderer.pageTurnPreviewActive = true
    await mark('fourth', 'b')
    assert.equal(reader.clearReadAloudSentence('a'), false)
    assert.equal(reader.clearReadAloudSentence('b'), true)
    renderer.pageTurnPreviewActive = false
    await reader.testPreviewEnded()
    assert.equal(marked.size, 0, 'Close during preview retires the old and pending highlights')

    for (const replace of [() => { renderer.displayedIndex = 1 },
        () => { renderer.getContents = () => [{ index: 0, doc: { ...doc } }] }]) {
        renderer.displayedIndex = 0
        renderer.pageTurnPreviewActive = true
        await mark('fifth')
        replace()
        renderer.pageTurnPreviewActive = false
        await reader.testPreviewEnded()
        assert.equal(marked.size, 0, 'a replacement chapter must never inherit a pending highlight')
    }
})

test('Read Aloud clips lookup neighbors and rejects a hidden document or preview', async () => {
    const { reader, doc, installPage } = readAloudFixture()
    const segment = (id, left) => ({
        segmentMetadata: { sentenceID: id },
        node: { getClientRects: () => [{ left, right: left + 20, top: 10, bottom: 50, width: 20, height: 40 }] },
    })
    installPage('current')
    reader.visiblePageSegmentSnapshot.result.visibleSegments = [
        segment('previous', 720), segment('current', 690), segment('current', 650), segment('next', 340),
    ]
    assert.equal(await reader.readAloudPage({}), null)
    const page = await reader.readAloudPage(doc)
    assert.equal(page.sectionIndex, 0)
    assert.deepEqual([...page.sentenceIdentifiers], ['current'])
    const renderer = reader.view.renderer
    for (const outcome of ['restored', 'cancelled', 'relocated', 'peek-during-load']) {
        let finish
        const beginPeek = () => {
            renderer.pendingSlideInput = new Promise(resolve => { finish = resolve })
            renderer.snapshotPeekActive = true
        }
        if (outcome === 'peek-during-load') doc.defaultView.manabi_waitForExternalSegmentSidecar = beginPeek
        else beginPeek()
        const request = reader.readAloudPage(doc)
        await Promise.resolve()
        if (outcome === 'relocated') reader.testAdvanceRelocation()
        renderer.snapshotPeekActive = false
        renderer.pendingSlideInput = null
        finish(outcome !== 'cancelled')
        const expected = outcome === 'restored' || outcome === 'peek-during-load' ? page : null
        assert.deepEqual(await request, expected, outcome)
    }
    let waits = 0
    doc.defaultView.manabi_waitForExternalSegmentSidecar = async () => {
        waits++
        reader.visiblePageCollectionGeneration++
    }
    assert.equal(await reader.readAloudPage({}), null)
    reader.view.renderer.pageTurnPreviewActive = true
    assert.equal(await reader.readAloudPage(doc), null)
    reader.view.renderer.pageTurnPreviewActive = false
    reader.view.renderer.snapshotPeekActive = true
    assert.equal(await reader.readAloudPage(doc), null)
    assert.equal(waits, 0)
    reader.view.renderer.snapshotPeekActive = false
    assert.equal(await reader.readAloudPage(doc), null, 'the page changed while waiting for text')
    assert.equal(waits, 1)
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
    Object.assign(f.reader.view, {
        getAttribute: () => null, setAttribute() {}, removeAttribute() {},
        classList: { add() {}, remove() {} },
    })
    f.context.webkit.messageHandlers.ebookBookAction = { postMessage: request => actionRequests.push(request) }
    f.context.webkit.messageHandlers.ebookBookReadingState = { postMessage: request => requests.push(request) }
    const runtime = installBookReadingRuntime({ reader: f.reader, view: f.reader.view,
        document: { createElement: () => new Element(), getElementById: () => host },
        window: f.context, documentStartedAtMs: 1,
        applyProjection: (state, details) => f.reader.testNativeBookReadProjection(state, details),
        invalidateProjection: details => f.reader.testInvalidateProjection(details),
        onVisibility() {},
    })
    f.reader.bookReadingRuntime = runtime
    f.reader.bookEndcap = runtime.endcap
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
    const mark = f.reader.markVisiblePageAsRead()
    assert.equal(f.packets.at(-1).isBusy, true, 'The admitted tap owns the control while its fresh sample is unavailable')
    assert.equal(await mark, false)
    assert.equal(f.packets.at(-1).isBusy, false)
    assert.equal(f.requests.length, 0)
})

test('an uncached page Mark publishes busy before gathering its visible subjects', async () => {
    const f = fixture()
    f.installPage('current-page')
    const build = f.context.buildVisiblePageTrackingStates
    f.context.buildVisiblePageTrackingStates = (...args) => {
        assert.equal(f.packets.at(-1)?.isBusy, true)
        assert.equal(f.requests.length, 0)
        return build(...args)
    }
    assert.equal(await f.reader.markVisiblePageAsRead(), false)
    assert.equal(f.requests.length, 1)
    assert.equal(f.packets.at(-1).isBusy, false)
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
    assert.equal(f.packets.at(-1).isBusy, false)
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

function holdSlideInput(renderer) {
    renderer.getAttribute = key => key === 'page-turn' ? 'slide' : null
    let release
    renderer.pendingSlideInput = new Promise(resolve => { release = resolve })
    return () => {
        renderer.pendingSlideInput = null
        release(true)
    }
}

for (const superseded of [false, true]) {
    test('Mark advance waits for slide input and rechecks navigation ownership, superseded=' + superseded, async t => {
        const f = fixture(), book = bookRuntimeFixture(f)
        t.after(() => book.runtime.close())
        const { operation, advance } = await successfulMarkAwaitingAdvance(f)
        const release = holdSlideInput(f.reader.view.renderer)
        assert.equal(f.reader.canRunSilentSnapshotHarvest().reason, 'busy')
        advance.callback()
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, [])
        if (superseded) f.retireNavigation()
        release()
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(await operation, true)
        assert.deepEqual(f.moves, superseded ? [] : ['right'])
    })
}

for (const command of ['keyboard', 'lookup', 'superseded lookup']) {
    test(command + ' waits for slide geometry and preserves live targets and read marker on refusal', async () => {
        const f = fixture()
        f.seedPage('page', true)
        const snapshot = f.reader.visiblePageSegmentSnapshot
        const calls = []
        const renderer = f.reader.view.renderer
        const release = holdSlideInput(renderer)
        Object.assign(f.context, {
            PAGE_TURN_MOVEMENT_DISPOSITION, pageTurnMovementDisposition,
            rendererNavigationInFlight: renderer => !!renderer.navigationInFlight,
            markRestorePositionSavePageTurnInput() {},
            postNativeLookupPageTurnAttemptStarted() {},
            $: () => ({ classList: { contains: () => false } }),
        })
        renderer.pageMetrics = async () => { calls.push('sample'); return { page: 3 } }
        f.reader.view.goRight = async options => {
            calls.push('move')
            if (command !== 'keyboard') assert.equal(options.allowBookEndcap, false)
            return { ignored: true }
        }
        const result = command === 'keyboard'
            ? f.reader.handlePhysicalArrowKey('right')
            : f.reader.performLookupNavigationPageTurn({ direction: 'next', navigationToken: 'token' })
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(calls, [])
        if (command === 'superseded lookup') f.reader.testAdvanceRelocation()
        release()
        if (command === 'keyboard') assert.equal(await result, false)
        else {
            const receipt = await result
            assert.equal(receipt.moved, false)
            assert.equal(receipt.navigationToken, 'token')
            assert.equal(receipt.movementDisposition, 'not-owned')
        }
        if (command === 'superseded lookup') assert.equal(calls.includes('move'), false)
        else assert.deepEqual(calls, ['sample', 'move'])
        assert.equal(f.reader.visiblePageSegmentSnapshot, snapshot)
        assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    })
}

for (const stage of ['metrics', 'terminal receipt', 'none']) {
    test(`lookup edge keeps its original page across competing relocation: ${stage}`, async () => {
        const f = fixture()
        const ready = []
        Object.assign(f.context, {
            PAGE_TURN_MOVEMENT_DISPOSITION, pageTurnMovementDisposition,
            rendererNavigationInFlight: renderer => !!renderer.navigationInFlight,
            markRestorePositionSavePageTurnInput() {},
            postNativeLookupPageTurnAttemptStarted() {},
            postNativeLookupPageTurnDisplayReady: reason => ready.push(reason),
            $: () => ({ classList: { contains: () => false } }),
        })
        f.seedPage('origin', true)
        const original = f.reader.visiblePageSegmentSnapshot
        f.reader.view.renderer.pageMetrics = async () => {
            if (stage === 'metrics') f.reader.testAdvanceRelocation()
            return { page: 3 }
        }
        f.reader.view.goRight = async options => {
            assert.equal(options.allowBookEndcap, false)
            f.moves.push('right')
            if (stage === 'terminal receipt') f.reader.testAdvanceRelocation()
            return { authoritativeNoMove: true }
        }

        const result = await f.reader.performLookupNavigationPageTurn({ direction: 'next', navigationToken: 'origin' })
        const unchanged = stage === 'none'
        assert.equal(result.navigationToken, 'origin')
        assert.equal(result.movementDisposition, unchanged ? 'no-move' : 'not-owned')
        assert.deepEqual(f.moves, stage === 'metrics' ? [] : ['right'])
        assert.deepEqual(ready, unchanged ? ['lookup-navigation.terminal-edge'] : [])
        assert.equal(f.reader.visiblePageSegmentSnapshot, original)
        assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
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

// Control the viewer's rendering clock separately from native delivery and
// the JS event loop, including the lazy page sample scheduled on publication.
function pageFrameClock(f) {
    const callbacks = new Map()
    let nextID = 0
    f.context.requestAnimationFrame = callback => {
        callbacks.set(++nextID, callback)
        return nextID
    }
    f.context.cancelAnimationFrame = id => callbacks.delete(id)
    return async (count = 1) => {
        await new Promise(resolve => setImmediate(resolve))
        for (let i = 0; i < count; i++) {
            for (const id of [...callbacks.keys()]) {
                const callback = callbacks.get(id)
                callbacks.delete(id)
                callback?.()
            }
            await new Promise(resolve => setImmediate(resolve))
        }
    }
}

function pendingNativeMark(t, feedbackID = null, metrics = null) {
    const f = fixture({ realCoordinator: true }), book = bookRuntimeFixture(f)
    t.after(() => book.runtime.close())
    f.reader.view.renderer.settledSlideMetricsSnapshot = metrics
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
    const frame = pageFrameClock(f)
    assert.equal(f.deliver(), true)
    assert.equal((await f.join()).value, true)
    const state = f.book.runtime.state
    const readSnapshot = Object.getOwnPropertyDescriptor(Object.getPrototypeOf(state), 'state').get
    let copies = 0
    Object.defineProperty(state, 'state', { get() { copies++; return readSnapshot.call(this) } })
    f.installPage('current-page', true)
    assert.equal(f.book.publish(2, ['current-page-segment'], []), true)
    await frame(2)
    assert.deepEqual(f.moves, ['right'])
    assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
    assert.equal(copies, 0)
})

for (const allowed of [true, false]) {
    test('a slide taking input during origin sampling controls Mark advance, allowed=' + allowed, async t => {
        const f = pendingNativeMark(t, 'origin-tap')
        const frame = pageFrameClock(f)
        assert.equal(f.deliver(), true)
        assert.equal((await f.join()).value, true)
        const renderer = f.reader.view.renderer
        let release
        const build = f.context.buildVisiblePageTrackingStates
        f.context.buildVisiblePageTrackingStates = (...args) => {
            const result = build(...args)
            queueMicrotask(() => {
                renderer.pendingSlideInput = new Promise(resolve => { release = resolve })
            })
            return result
        }
        f.installPage('current-page', true)
        assert.equal(f.book.publish(2, ['current-page-segment']), true)
        await new Promise(resolve => setImmediate(resolve))
        assert.equal(typeof release, 'function')
        assert.deepEqual(f.moves, [], 'Never start a turn underneath an active slide')
        renderer.pendingSlideInput = null
        release(allowed)
        await frame(2)
        assert.deepEqual(f.moves, allowed ? ['right'] : [])
        assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
    })
}

test('a native Mark paints its settled origin and turns in two frames after full coverage', async t => {
    const f = pendingNativeMark(t, 'origin-tap')
    const frame = pageFrameClock(f)
    const recorded = []
    f.reader.view.goRight = async () => {
        recorded.push(f.packets.at(-1))
        f.reader.testInvalidate()
        return true
    }
    assert.equal(f.deliver(), true)
    await frame(2)
    assert.deepEqual(recorded, [])

    // Never fire a wall-clock timer. The originating control should already
    // be settled by the first paint and movement can start on the second.
    f.installPage('current-page', true)
    assert.equal(f.book.publish(2, ['current-page-segment']), true)
    await frame()
    assert.deepEqual(recorded, [])
    assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    assert.equal(f.attributes.get('data-page-read-marker-transition'), 'instant')
    await frame()
    assert.equal(recorded.length, 1)
    assert.equal(recorded[0].available, true)
    assert.equal(recorded[0].isRead, true)
    assert.equal(recorded[0].settledPageActionID, 'origin-tap')
    assert.equal((await f.join()).value, true)
})

test('an equivalent chapter refresh during native Mark paint does not add two more frames', async t => {
    const f = pendingNativeMark(t, 'origin-tap')
    const frame = pageFrameClock(f)
    assert.equal(f.deliver(), true)
    f.installPage('current-page', true)
    assert.equal((await f.join({ publish: true })).value, true)
    await frame()
    assert.deepEqual(f.moves, [])
    assert.equal(f.book.runtime.state.refresh(), true)
    assert.equal(f.book.publish(3, ['current-page-segment'], ['native-completed-current-page']), true)
    await frame()
    assert.deepEqual(f.moves, ['right'])
    await frame(3)
    assert.deepEqual(f.moves, ['right'])
})

test('a native Mark cannot advance a different settled page before relocate is delivered', async t => {
    const f = pendingNativeMark(t, 'origin-tap', { index: 0, page: 2 })
    const frame = pageFrameClock(f)
    assert.equal(f.deliver(), true)
    f.installPage('current-page', true)
    assert.equal((await f.join({ publish: true })).value, true)
    await frame()
    assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
    f.reader.view.renderer.settledSlideMetricsSnapshot = { index: 0, page: 3 }
    await frame(3)
    assert.deepEqual(f.moves, [])
})

for (const interruption of ['navigation', 'withdrawal', 'slide']) {
    test(`a native Mark rechecks ${interruption} between paint and movement`, async t => {
        const f = pendingNativeMark(t, 'origin-tap')
        const frame = pageFrameClock(f)
        assert.equal(f.deliver(), true)
        f.installPage('current-page', true)
        assert.equal((await f.join({ publish: true })).value, true)
        await frame()
        assert.equal(f.packets.at(-1).settledPageActionID, 'origin-tap')
        let release
        if (interruption === 'navigation') f.retireNavigation()
        if (interruption === 'withdrawal') {
            assert.equal(f.book.runtime.state.refresh(), true)
            assert.equal(f.book.publish(3, [], []), true)
        }
        if (interruption === 'slide') release = holdSlideInput(f.reader.view.renderer)
        await frame(2)
        assert.deepEqual(f.moves, [])
        release?.()
        assert.equal(f.book.runtime.state.refresh(), true)
        assert.equal(f.book.publish(4, ['current-page-segment']), true)
        await frame(3)
        assert.deepEqual(f.moves, release ? ['right'] : [])
    })
}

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

for (const timing of ['before reply', 'during animation', 'excluded control']) {
    test(`held margin contact owns Mark navigation (${timing})`, async t => {
        const f = pendingNativeMark(t)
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
                touches: type === 'touchcancel' ? [] : [touch], preventDefault() {} })
        }
        await send('touchstart', 600, 0)
        await send('touchmove', 580, 50)
        if (timing === 'before reply') assert.equal(f.deliver(), true)
        assert.equal((await f.join({ publish: true })).value, true)
        await new Promise(resolve => setImmediate(resolve))
        const expected = excluded ? ['right'] : []
        assert.deepEqual(f.moves, expected)
        await send('touchcancel', 580, 600)
        assert.equal(f.book.native(3), true)
        await new Promise(resolve => setImmediate(resolve))
        assert.deepEqual(f.moves, expected, 'Cancelling the drag cannot replay the old Mark turn')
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
        const frame = pageFrameClock(f)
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
        await frame(2)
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

test('native Go To gestures on one sheet cannot release or retire each other', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    const api = f.context
    assert.equal(api.manabiBeginReaderProgressScrub('sheet', 'a'), true)
    assert.equal(api.manabiScheduleReaderFractionGoTo(0.4, 'sheet', 'a'), true)
    assert.equal(api.manabiBeginReaderProgressScrub('sheet', 'b'), true)
    const current = hud.scrubSession
    assert.equal(api.manabiScheduleReaderFractionGoTo(0.7, 'sheet', 'b'), true)
    assert.equal(api.manabiRetireReaderProgressScrub(['a']), false)
    assert.equal(await api.manabiEndReaderProgressScrub(0.5, false, 'sheet', 'a'), false)
    assert.equal(api.manabiScheduleReaderFractionGoTo(0.1, 'other', 'b'), false)
    assert.equal(hud.scrubSession, current)
    assert.deepEqual(f.fractionSchedulers[0].pending, [0.7, current])
    assert.equal(await api.manabiEndReaderProgressScrub(0.8, false, 'sheet', 'b'), true)
    assert.deepEqual(f.moves, ['fraction:0.8'])
    assert.equal(hud.scrubSession, null)
})

test('Go To dismissal cancels a queued preview and blocks an undelivered owner', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    const api = f.context
    assert.equal(api.manabiScheduleReaderFractionGoTo(0.5, 'sheet', 'drag'), true)
    assert.equal(api.manabiRetireReaderProgressScrub(['drag', 'queued']), true)
    assert.equal(f.fractionSchedulers[0].pending, null)
    assert.equal(hud.scrubSession, null)
    assert.equal(api.manabiBeginReaderProgressScrub('sheet', 'queued'), false)
    assert.equal(await api.manabiEndReaderProgressScrub(0.3, false, 'sheet', 'drag'), false)
    assert.deepEqual(f.moves, [])
})

test('a discrete native Go To release requires no preview and rejects a failed navigation', async () => {
    const f = fixture()
    const hud = installProgressScrubHUD(f.reader)
    const api = f.context
    assert.equal(await api.manabiEndReaderProgressScrub(0.3, false, 'sheet', 'step'), true)
    assert.deepEqual(f.moves, ['fraction:0.3'])
    assert.equal(hud.endings.at(-1).options.releaseFraction, 0.3)
    f.reader.view.goToFraction = async () => false
    assert.equal(await api.manabiEndReaderProgressScrub(0.9, false, 'sheet', 'other'), false)
    assert.equal(hud.endings.at(-1).options.cancel, true)
    assert.equal(hud.endings.at(-1).options.releaseFraction, null)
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

test('repeated applyBookReadingProgress on app wake does not flash page read state to unread', () => {
    const f = fixture()
    const postedStates = []
    f.context.webkit.messageHandlers.ebookNativeMarkReadState = {
        postMessage: payload => postedStates.push(payload),
    }
    f.reader.pageTrackingStates = [{
        id: 'visible-screen',
        isRead: true,
        canUnmark: true,
        hasAnyMarkedReadContent: true,
        shortLabel: 'Unmark',
        fullLabel: 'Unmark as Read',
        payload: { segments: [], sentenceIdentifiers: [] },
    }]
    const markerWrites = []
    const originalSetAttribute = f.context.document.body.setAttribute
    f.context.document.body.setAttribute = (key, value) => {
        if (key === 'data-page-read-marker-read') markerWrites.push(value)
        originalSetAttribute(key, value)
    }
    f.context.document.body.setAttribute('data-page-read-marker-read', 'true')
    markerWrites.length = 0
    f.reader.applyBookReadingProgress({
        readSegmentIdentifiers: ['seg-1'],
        sentenceIdentifiersRead: [],
        manualSupportRevision: 'rev-1',
    }, 'app-wake-1', true)
    f.reader.applyBookReadingProgress({
        readSegmentIdentifiers: ['seg-1'],
        sentenceIdentifiersRead: [],
        manualSupportRevision: 'rev-1',
    }, 'app-wake-2', true)

    assert.deepEqual(markerWrites, [])
    assert.equal(postedStates.some(item => item.available === false || item.isRead === false), false)
    assert.equal(f.reader.pageTrackingStates.length, 1)
    assert.equal(f.reader.pageTrackingStatesGeneration, -1)
})

test('read marker changes publish updated native slide state and survive transient nativeSlideCommitActive relocate invalidation', () => {
    const f = fixture()
    const slideMessages = []
    f.context.getNativeSlideControllerBridge = () => ({
        postMessage: payload => slideMessages.push(payload),
    })
    f.context.getComputedStyle = () => ({ getPropertyValue: () => '' })
    f.context.document.body.getAttribute = key => (f.attributes.has(key) ? f.attributes.get(key) : null)
    f.context.document.documentElement = { dataset: { mnbReaderRenderReady: '1' } }
    f.context.manabiLoadEBookURL = 'ebook://fixture/book'
    f.reader.view.renderer.getAttribute = name => (name === 'page-turn' ? 'slide' : null)
    f.reader.view.renderer.scrolled = false
    f.reader.view.renderer.settledSlideMetricsSnapshot = {
        index: 0,
        page: 2,
        pages: 8,
        reading: 'ltr',
        hasPrevSection: false,
        hasNextSection: true,
    }

    // Marking the page read updates data-page-read-marker-read and notifies native slide state.
    f.seedPage('read-page', true)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    assert.equal(slideMessages.at(-1)?.action, 'stateReady')
    assert.equal(slideMessages.at(-1)?.currentPageIsRead, true)

    // During an active native slide commit, transient renderer.relocate invalidation must not flash the bar off.
    f.reader.view.renderer.nativeSlideCommitActive = true
    f.reader.testInvalidate()
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    f.reader.view.renderer.nativeSlideCommitActive = false

    // Entering End of Book clears the green read bar even if pageTrackingStates still holds a read page.
    f.seedPage('read-page-2', true)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    f.reader.bookEndcap = { visible: true }
    f.reader.testRender('book-endcap')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
})

test('sync-empty and terminal unavailable reasons are not swallowed by renderSignature after transient invalidation', () => {
    const f = fixture()
    f.seedPage('read-page', true)
    assert.equal(f.packets.at(-1)?.available, true)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')

    // Transient slide relocate invalidation clears states and posts available: false (deferring read marker during slide commit).
    f.reader.view.renderer.nativeSlideCommitActive = true
    f.reader.testInvalidate()
    assert.equal(f.packets.at(-1)?.available, false)
    assert.equal(f.packets.at(-1)?.reason, 'invalidation:renderer.relocate')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    f.reader.view.renderer.nativeSlideCommitActive = false

    // Confirming an empty destination page with sync-empty:* must NOT be deduplicated away,
    // and must clear the deferred read marker.
    const countBeforeSyncEmpty = f.packets.length
    f.reader.testRender('sync-empty:invalidation:renderer.relocate')
    assert.equal(f.packets.length, countBeforeSyncEmpty + 1)
    assert.equal(f.packets.at(-1)?.available, false)
    assert.equal(f.packets.at(-1)?.reason, 'sync-empty:invalidation:renderer.relocate')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')

    // Duplicate same unavailable reason is still deduplicated.
    f.reader.testRender('sync-empty:invalidation:renderer.relocate')
    assert.equal(f.packets.length, countBeforeSyncEmpty + 1)

    // Transitioning from transient invalidation directly to a terminal reason (e.g. chapter-state-unavailable) also posts.
    f.reader.testRender('invalidation:renderer.relocate')
    const countBeforeTerminal = f.packets.length
    f.reader.testRender('chapter-state-unavailable')
    assert.equal(f.packets.length, countBeforeTerminal + 1)
    assert.equal(f.packets.at(-1)?.available, false)
    assert.equal(f.packets.at(-1)?.reason, 'chapter-state-unavailable')
})

test('guardedVisibleRendererGoTo forwards same-page targets during navigationInFlight and in scrolled mode', async () => {
    const { reader } = fixture()
    const { renderer } = reader.view
    const calls = []
    renderer.goTo = async (...args) => { calls.push(args); return true }
    renderer.scrolled = false
    renderer.navigationInFlight = false
    reader.navHUD = {
        rendererTextPage: 2,
        rendererPageSnapshot: { current: 2, total: 5, scrolled: false },
    }
    reader.testInstallGoToGuard()

    // Idle paginated same-page jump legitimately short-circuits (returning undefined / not-accepted).
    assert.equal(await renderer.goTo({ index: 0, anchor: 0.25 }), undefined)
    assert.equal(calls.length, 0)

    // Returning to the currently displayed page while another navigation is in flight must reach the renderer.
    renderer.navigationInFlight = true
    assert.equal(await renderer.goTo({ index: 0, anchor: 0.25 }), true)
    assert.equal(calls.length, 1)
    renderer.navigationInFlight = false

    // Continuous scrolled mode must never short-circuit based on coarse viewport page bands.
    renderer.scrolled = true
    reader.navHUD.rendererPageSnapshot.scrolled = true
    assert.equal(await renderer.goTo({ index: 0, anchor: 0.25 }), true)
    assert.equal(calls.length, 2)
    assert.equal(await renderer.goTo({ index: 0 }), true)
    assert.equal(calls.length, 3)
})

test('a page turn posts before immediate close and retires an older scroll save', () => {
    let timer
    const f = fixture({ onProgressTimer: scheduled => { timer = scheduled } })
    const posts = []
    f.context.parent = f.context
    f.context.document.location = { href: 'ebook://fixture/book.epub' }
    f.context.visibleRangeForNavigationHUDDocument = () => f.visibleRange
    f.context.getVisibleJapaneseTextStateForRenderer = () => ({
        hasVisibleJapaneseText: true, visibleSegmentCount: 1, observedSegmentCount: 1,
    })
    f.context.carryReaderArticleProducerOwner = payload => payload
    f.context.safeRound = value => value
    f.context.webkit.messageHandlers.updateReadingProgress = { postMessage: payload => posts.push(payload) }
    f.reader.hasLoadedLastPosition = true
    const move = (reason, fraction) => {
        f.reader.view.lastLocation = { index: 0, fraction }
        f.reader.testPostUpdateReadingProgress({ fraction, cfi: 'epubcfi(/6/4!)', reason, sectionIndex: 0 })
    }
    move('scroll', 0.4)
    assert.equal(posts.length, 0)
    assert.ok(timer.pending)
    move('page', 0.6)
    assert.equal(timer.pending, null)
    f.reader.close('immediate-book-switch')
    timer.flush()
    assert.deepEqual(posts.map(post => post.fractionalCompletion), [0.6])
})

test('scheduleGoToFraction in reflowable mode supersedes navigationInFlight and exits visible endcap', async () => {
    const f = fixture({ deferFractionNavigation: true })
    const hud = installProgressScrubHUD(f.reader)
    f.context.manabiBeginReaderProgressScrub('sheet')
    const scheduler = f.fractionSchedulers[0]

    // Idle reflowable scrub to the current fraction (0.2) skips redundant navigation.
    f.reader.view.renderer.navigationInFlight = false
    f.reader.bookEndcap = { visible: false }
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.2, 'sheet'), true)
    scheduler.flush()
    assert.deepEqual(f.moves, [])

    // While navigationInFlight is true, scrubbing back to 0.2 must supersede the in-flight load.
    f.reader.view.renderer.navigationInFlight = true
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.2, 'sheet'), true)
    scheduler.flush()
    assert.deepEqual(f.moves, ['fraction:0.2'])
    f.reader.view.renderer.navigationInFlight = false

    // While bookEndcap is visible, scrubbing back to 0.2 must reach goToFraction to leave the endcap.
    f.reader.bookEndcap = { visible: true }
    assert.equal(f.context.manabiScheduleReaderFractionGoTo(0.2, 'sheet'), true)
    scheduler.flush()
    assert.deepEqual(f.moves, ['fraction:0.2', 'fraction:0.2'])
    assert.equal(hud.scrubSession?.active, true)
})

test('discrete jumps and turns post before close with separate reset and KOReader receipts', () => {
    const f = fixture({ deferFractionNavigation: true })
    const posts = []
    f.context.parent = f.context
    f.context.document.location = { href: 'ebook://fixture/book.epub' }
    f.context.visibleRangeForNavigationHUDDocument = () => f.visibleRange
    f.context.getVisibleJapaneseTextStateForRenderer = () => ({
        hasVisibleJapaneseText: true, visibleSegmentCount: 1, observedSegmentCount: 1,
    })
    f.context.carryReaderArticleProducerOwner = payload => payload
    f.context.safeRound = value => value
    f.context.webkit.messageHandlers.updateReadingProgress = { postMessage: payload => posts.push(payload) }
    f.reader.hasLoadedLastPosition = true
    f.reader.view.lastLocation = { fraction: 0.6, index: 0 }
    for (const relocationID of ['kosync-7', 'book-reset-ab', undefined, 'page-9']) {
        f.reader.testPostUpdateReadingProgress({
            fraction: 0.6, cfi: 'epubcfi(/6/4!)', reason: 'navigation', sectionIndex: 0, relocationID,
        })
    }
    f.reader.close('immediate-book-switch')
    assert.deepEqual(posts.map(post => post.koSyncRelocation), [true, false, false, false])
    assert.deepEqual(posts.map(post => post.bookResetRelocation), [false, true, false, false])
    assert.deepEqual(posts.map(post => post.koSyncCommitID), ['7', null, null, null])
})

test('snapshotPeekActive blocks reading-progress before #visibleRangeForDocument and re-arms observationOnly refresh', () => {
    const f = fixture()
    let visibleRangeCalls = 0
    const progressPosts = []
    f.context.parent = f.context
    f.context.document.location = { href: 'ebook://fixture/book.epub' }
    f.context.visibleRangeForNavigationHUDDocument = () => {
        visibleRangeCalls += 1
        return f.visibleRange
    }
    f.context.getVisibleJapaneseTextStateForRenderer = () => ({
        hasVisibleJapaneseText: true,
        visibleSegmentCount: 1,
        observedSegmentCount: 1,
    })
    f.context.carryReaderArticleProducerOwner = payload => payload
    f.context.safeRound = value => value
    f.context.confirmedPageTurnProgressDecision = () => ({
        shouldPost: true,
        fraction: 0.25,
        persistedLocator: 'epubcfi(/6/4!)',
        progressReason: 'current-location-observation',
        sectionIndex: 0,
        currentDocumentURL: f.doc.location.href,
        cfi: 'epubcfi(/6/4!)',
    })
    f.context.webkit.messageHandlers.updateReadingProgress = {
        postMessage: payload => progressPosts.push(payload),
    }

    f.reader.hasLoadedLastPosition = true
    f.reader.view.lastLocation = { cfi: 'epubcfi(/6/4!)', fraction: 0.25, index: 0 }
    f.reader.view.renderer.snapshotPeekActive = true
    f.reader.bookReadingRuntime = {
        captureEvent: () => ({ scope: { articleProgressID: 'a' }, locationRevision: 1 }),
        isEventCurrent: () => true,
        state: { locationRevision: 1 },
    }

    // During snapshot peek, observationOnly must abort before reading visibleRange and re-arm refresh.
    f.reader.testDispatchUpdateReadingProgress({
        fraction: 0.25,
        cfi: 'epubcfi(/6/4!)',
        reason: 'current-location-observation',
        sectionIndex: 0,
        expectedDocumentURL: f.doc.location.href,
        expectedSectionIndex: 0,
        expectedLocationCFI: 'epubcfi(/6/4!)',
        expectedLocationFraction: 0.25,
        observationOnly: true,
    })
    assert.equal(visibleRangeCalls, 0)
    assert.equal(progressPosts.length, 0)
    assert.equal(f.reader.testIsBookPositionRefreshNeeded(), true)

    // Once the peek ends, cleanupPendingPeekTransitionSuppression flushes the re-armed observation.
    f.reader.view.renderer.snapshotPeekActive = false
    f.reader.cleanupPendingPeekTransitionSuppression()
    assert.equal(f.reader.testIsBookPositionRefreshNeeded(), false)
    assert.equal(visibleRangeCalls, 1)
    assert.equal(progressPosts.length, 1)
    assert.equal(progressPosts[0].ebookLocationObservationOnly, true)
})

test('a KOReader jump waits for the exact chapter admission and cannot follow another turn', async () => {
    for (const superseded of [false, true]) {
        const posts = []
        const f = await nativeRelocatePaint({ reason: 'anchor', jumpID: 'abc', configure(f) {
            // The projection's paint pass is independent of chapter admission.
            f.context.applyBookReadingProjection = () => {}
            bookRuntimeFixture(f)
            f.reader.hasLoadedLastPosition = true
            f.context.parent = f.context
            f.context.document.location = { href: 'ebook://fixture/book.epub' }
            f.context.visibleRangeForNavigationHUDDocument = () => f.visibleRange
            f.context.getVisibleJapaneseTextStateForRenderer = () => ({
                hasVisibleJapaneseText: true, visibleSegmentCount: 1, observedSegmentCount: 1,
            })
            f.context.carryReaderArticleProducerOwner = payload => payload
            f.context.confirmedPageTurnProgressDecision = confirmedPageTurnProgressDecision
            f.context.isForwardEbookPageTurn = () => false
            f.context.webkit.messageHandlers.updateReadingProgress = { postMessage: payload => posts.push(payload) }
        } })
        assert.equal(posts.length, 0)
        if (superseded) f.reader.view.lastLocation = { ...f.reader.view.lastLocation, relocationID: 'page-2' }
        assert.equal(f.book.publish(2), true)
        const durable = posts.filter(post => !post.ebookLocationObservationOnly)
        assert.deepEqual(durable.map(post => post.koSyncCommitID), superseded ? [] : ['abc'])
        f.book.runtime.close()
    }
})

async function nativeRelocatePaint({ reason = 'page', mutatedCount = 1, interrupt, configure, jumpID } = {}) {
    const f = fixture()
    const suppression = []
    Object.assign(f.context, {
        safeRound: value => value,
        requestLookupCloseForPageMotion() {},
        pageTurnSentinelSegmentSeedNodes: () => [],
        postNativeLookupPageTurnDisplayReady() {},
        visibleRenderableContentStateForDocument: () => ({ hasVisibleJapaneseText: true }),
        removeSVGImageFailureRecovery() {},
        requestAnimationFrame: callback => setImmediate(callback),
    })
    f.reader.view.renderer.nativeSlideCommitActive = true
    f.reader.navHUD = {
        hideNavigationDueToScroll: false,
        async handleRelocate() { this.hideNavigationDueToScroll = true },
        refreshAuxiliaryLayout() {},
    }
    f.reader.visiblePageSegmentResult = () => null
    f.doc.defaultView.manabi_refreshEbookTrackingPaintNavigationState = (_, options) => {
        const previousTransitionSuppressed = suppression.at(-1) ?? false
        suppression.push(options.suppressTransition)
        return { previousTransitionSuppressed, mutatedCount }
    }
    f.reader.clearLoadingForRelocatedVisibleContent = async () => {
        f.reader.testInvalidate()
        interrupt?.(f)
        f.reader.testAdvanceRelocation()
    }
    configure?.(f)
    const detail = { reason, index: 0, fraction: 0.5, location: { current: 2, total: 6 } }
    if (jumpID) {
        f.context.navigateKOSyncLocation = async () => {
            f.doc.location.href += '?destination'
            detail.relocationID = 'kosync-' + jumpID
            detail.cfi = 'epubcfi(/6/4!)'
            f.reader.view.lastLocation = detail
            await f.reader.testOnRelocate(detail)
        }
        await f.reader.navigateKOSync({ commitID: jumpID })
    } else await f.reader.testOnRelocate(detail)
    await f.reader.waitForPendingNativeSlideRelocatePaint()
    return { ...f, suppression }
}

test('native relocation publishes lookup once and keeps paint visible-only across the HUD await', async () => {
    const passes = []
    const visible = { visibleSegments: [{ node: { id: 'visible' } }], nativeLookupTargetCount: 1 }
    await nativeRelocatePaint({ configure(f) {
        const renderer = f.reader.view.renderer
        renderer.getAttribute = () => 'slide'
        f.reader.visiblePageSegmentResult = (_doc, _range, _reason, options) => {
            passes.push(['lookup', options.postLookupTargets, options.hydrateStatuses])
            return visible
        }
        f.reader.navHUD.handleRelocate = async () => { renderer.nativeSlideCommitActive = false }
        f.context.hydrateVisibleTrackingStatusesForVisibleSegments = (_doc, result, _reason, options) => {
            passes.push(['paint', result === visible, options.adjacentSegmentCount, options.synchronous])
        }
    } })
    assert.deepEqual(passes, [['lookup', true, false], ['paint', true, 0, true]])
})

test('native relocation releases paint suppression despite tracking invalidation', async () => {
    assert.deepEqual((await nativeRelocatePaint()).suppression, [true, true, false])
    for (const mutatedCount of [0, 1]) {
        const result = await nativeRelocatePaint({ reason: 'relocate', mutatedCount })
        assert.deepEqual(result.suppression, [true, false])
    }
})

test('an intervening peek inherits the original suppression baseline until it ends', async () => {
    const f = await nativeRelocatePaint({ interrupt: f => { f.reader.view.renderer.snapshotPeekActive = true } })
    assert.deepEqual(f.suppression, [true, true])
    f.reader.view.renderer.snapshotPeekActive = false
    f.reader.cleanupPendingPeekTransitionSuppression()
    assert.deepEqual(f.suppression, [true, true, false])
})

test('native relocation leaves the next stage or replacement document alone', async () => {
    const staged = await nativeRelocatePaint({ interrupt: f => {
        f.doc.defaultView.manabi_prepareEbookTrackingPaintNavigationTransition = () => ({ staged: true, token: 3 })
        assert.equal(f.reader.stageNativeSlideHighlights(f.doc, true, false), true)
    } })
    assert.deepEqual(staged.suppression, [true, true])
    const replaced = await nativeRelocatePaint({ interrupt: f => {
        f.reader.view.renderer.getContents = () => [{ index: 1, doc: {} }]
    } })
    assert.deepEqual(replaced.suppression, [true, true])
})

test('a peek interrupting relocation defers the live page control until the snapshot is restored', async () => {
    const f = fixture()
    let pageMetricsCalls = 0
    let handleRelocateCalled = false
    f.seedPage('outgoing-page')
    f.reader.visiblePageSegmentResult = () => ({ visibleSegments: [] })
    f.context.safeRound = value => value
    f.context.requestLookupCloseForPageMotion = () => {}
    f.context.requestClearSelectionForPageMotion = () => {}
    f.context.syncEbookSlidePageTurnState = () => {}
    f.context.getPrimaryRendererContentIndex = () => 0
    f.context.visibleRenderableContentStateForDocument = () => ({
        hasVisibleJapaneseText: true,
        hasVisibleMedia: false,
        hasTerminalVisibleSVGFailure: false,
        failedVisibleSVGImages: [],
        hasTerminalVisibleHTMLImageFailure: false,
        failedVisibleHTMLImages: [],
    })
    f.context.removeSVGImageFailureRecovery = () => {}
    f.reader.view.renderer.snapshotPeekActive = false
    f.reader.view.renderer.pageMetrics = async () => {
        pageMetricsCalls += 1
        return { page: 2, pages: 6 }
    }
    f.reader.navHUD = {
        async handleRelocate() {
            handleRelocateCalled = true
            f.reader.view.renderer.snapshotPeekActive = true
        },
        refreshAuxiliaryLayout() {},
    }
    f.reader.clearLoadingForRelocatedVisibleContent = async () => {}

    await f.reader.testOnRelocate({
        fraction: 0.5,
        location: { current: 2, total: 6 },
        tocItem: null,
        pageItem: null,
        cfi: 'epubcfi(/6/4!)',
        index: 0,
        reason: 'relocate',
    })
    assert.equal(handleRelocateCalled, true)
    assert.equal(pageMetricsCalls, 0)
    assert.equal(f.packets.at(-1).available, false)

    // No later nav-button update or chapter publication is guaranteed.
    // Ending the peek must sample the restored page without another swipe.
    const frames = []
    f.context.requestAnimationFrame = callback => frames.push(callback)
    f.installPage('returned-page', true)
    f.reader.view.renderer.snapshotPeekActive = false
    f.reader.cleanupPendingPeekTransitionSuppression()
    for (let frame = 0; frame < 2; frame++) frames.shift()?.()
    assert.equal(f.packets.at(-1).available, true)
    assert.equal(f.packets.at(-1).isRead, true)
    assert.equal(f.reader.pageTrackingStates[0].payload.segments[0].sentenceIdentifier, 'returned-page')
})

test('runNativeSlideCommitWithTelemetry discards deferred page progress when finalized peek commit does not move', async () => {
    const f = fixture()
    const progressPosts = []
    f.context.getVisibleJapaneseTextStateForRenderer = () => ({
        hasVisibleJapaneseText: true,
        visibleSegmentCount: 1,
        observedSegmentCount: 1,
    })
    f.context.carryReaderArticleProducerOwner = payload => payload
    f.context.safeRound = value => value
    f.context.webkit.messageHandlers.updateReadingProgress = {
        postMessage: payload => progressPosts.push(payload),
    }

    const fnStart = source.indexOf('async function runNativeSlideCommitWithTelemetry(')
    const fnEnd = source.indexOf('\nwindow.manabiInvalidateEBookSlideSnapshots =', fnStart)
    assert.ok(fnStart >= 0 && fnEnd > fnStart)
    const runNativeSlideCommitWithTelemetry = vm.runInContext(
        `${source.slice(fnStart, fnEnd)}; runNativeSlideCommitWithTelemetry`,
        f.context
    )

    f.reader.hasLoadedLastPosition = true
    f.reader.view.lastLocation = { cfi: 'epubcfi(/6/4!)', fraction: 0.25, index: 0 }
    f.reader.view.renderer.snapshotPeekActive = true
    f.reader.view.renderer.endSnapshotPeek = () => {
        f.reader.view.renderer.snapshotPeekActive = false
    }

    // Queue a deferred page progress message while peek is active.
    f.reader.testPostUpdateReadingProgress({
        fraction: 0.25,
        cfi: 'epubcfi(/6/4!)',
        reason: 'page-turn',
        sectionIndex: 0,
        expectedDocumentURL: f.doc.location.href,
        expectedSectionIndex: 0,
        expectedLocationCFI: 'epubcfi(/6/4!)',
        expectedLocationFraction: 0.25,
    })
    assert.equal(progressPosts.length, 0)

    const frames = []
    f.context.requestAnimationFrame = callback => frames.push(callback)
    f.reader.testInvalidate()
    f.installPage('temporary-neighbor', true)
    assert.equal(await f.reader.testRefreshState(), null)

    // Commit finalizes peek without restoring scroll, then runCommit reports moved: false.
    const result = await runNativeSlideCommitWithTelemetry(f.reader, f.reader.view.renderer, {
        seq: 1,
        kind: 'sameSection',
        committed: true,
        runCommit: async () => ({ moved: false }),
    })
    assert.equal(result.moved, false)
    assert.equal(progressPosts.length, 0, 'deferred page progress must not flush from an unrestored peeked scroll position')
    for (let frame = 0; frame < 2; frame++) frames.shift()?.()
    assert.equal(f.packets.at(-1).available, false, 'the temporary neighbor cannot become the live page control')
})

test('beginSilentSnapshotPeek returns positionChanged (not aborted) when atTarget flips false during post-paint rAF while snapshotPeekActive remains true', async () => {
    const f = fixture()
    const attrs = new Map()
    f.doc.body.dataset = {}
    f.doc.body.getAttribute = name => (attrs.has(name) ? attrs.get(name) : null)
    f.doc.body.setAttribute = (name, value) => attrs.set(name, String(value))
    f.doc.body.removeAttribute = name => attrs.delete(name)
    f.doc.body.offsetHeight = 0
    f.doc.documentElement = { getBoundingClientRect: () => ({}) }
    f.doc.getElementById = () => null
    f.doc.querySelectorAll = () => []
    f.doc.body.querySelectorAll = () => []
    f.context.document.documentElement = { classList: { add() {}, remove() {} } }
    f.context.document.body.getAttribute = () => null
    f.context.setTimeout = () => 1
    f.context.clearTimeout = () => {}
    f.context.requestAnimationFrame = cb => {
        queueMicrotask(cb)
        return 1
    }
    f.context.collectVisibleSegmentNodesFromRange = () => ({ visibleSegments: [] })
    f.context.prepareVisibleSegmentsResult = result => result
    f.context.hydrateVisibleTrackingStatusesForVisibleSegments = () => {}

    let pendingDocRaf = null
    f.doc.defaultView.Set = Set
    f.doc.defaultView.getSelection = () => ({ isCollapsed: true })
    f.doc.defaultView.requestAnimationFrame = cb => {
        pendingDocRaf = cb
        return 1
    }
    f.doc.defaultView.manabi_refreshEbookTrackingPaintNavigationState = () => ({
        previousTransitionSuppressed: false,
    })

    let atTarget = true
    f.reader.view.renderer.getContents = () => [{ doc: f.doc, index: 0 }]
    f.reader.view.renderer.beginSnapshotPeek = page => {
        f.reader.view.renderer.snapshotPeekActive = true
        return { ok: true, page, totalPages: 6, atTarget: () => atTarget }
    }
    f.reader.view.renderer.endSnapshotPeek = () => {
        f.reader.view.renderer.snapshotPeekActive = false
        return { ok: true, restored: true }
    }
    f.reader.view.renderer.finishSnapshotPeekSuppression = () => {
        f.reader.view.renderer.snapshotPeekActive = false
    }

    // 1. Target position drifts during the post-paint rAF wait while snapshotPeekActive is still true.
    // Must return positionChanged (not aborted) so Swift still invokes endSilentSnapshotPeek().
    const peekPromise = f.reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(typeof pendingDocRaf, 'function', 'beginSilentSnapshotPeek should await docWin rAF')
    atTarget = false
    pendingDocRaf()
    pendingDocRaf = null
    const drifted = await peekPromise
    assert.equal(drifted.ok, false)
    assert.equal(drifted.reason, 'positionChanged')
    assert.equal(f.reader.view.renderer.snapshotPeekActive, true)

    const endPromise = f.reader.endSilentSnapshotPeek()
    for (let i = 0; i < 2; i += 1) {
        for (let tick = 0; tick < 10 && typeof pendingDocRaf !== 'function'; tick += 1) {
            await Promise.resolve()
        }
        assert.equal(typeof pendingDocRaf, 'function', 'endSilentSnapshotPeek should await docWin rAF')
        const cb = pendingDocRaf
        pendingDocRaf = null
        cb()
        await Promise.resolve()
    }
    await endPromise
    assert.equal(f.reader.view.renderer.snapshotPeekActive, false)

    // 2. When snapshotPeekActive itself becomes false during the rAF wait, reason remains aborted.
    atTarget = true
    const abortedPromise = f.reader.beginSilentSnapshotPeek({ page: 3, simulatedNavHidden: true })
    assert.equal(typeof pendingDocRaf, 'function')
    f.reader.view.renderer.snapshotPeekActive = false
    pendingDocRaf()
    pendingDocRaf = null
    const aborted = await abortedPromise
    assert.equal(aborted.ok, false)
    assert.equal(aborted.reason, 'aborted')
})

for (const hidden of [true, false]) {
    test(`a native Mark with navigation hidden=${hidden} never swallows the next blank tap`, async () => {
        const f = fixture()
        f.seedPage('mark-page')
        f.reader.navHUD.hideNavigationDueToScroll = hidden
        f.reader.navHUD.setHideNavigationDueToScroll = next => { f.reader.navHUD.hideNavigationDueToScroll = next }
        f.context.postEbookNavigationVisibilityToNative = () => {}
        vm.runInContext(source.slice(source.indexOf('const ignoreNextIncomingHideNavigation ='),
            source.indexOf('};', source.indexOf('const ignoreNextIncomingRevealNavigation =')) + 3)
            + source.slice(source.indexOf('const setNativeHideNavigationState ='),
                source.indexOf('const isCompactNavigationSheetSidePaginationDisabled =')), f.context)
        // A rejected Mark or an in-chapter move need never send didDisplay.
        await f.reader.markVisiblePageAsRead()
        assert.equal(f.reader.navHUD.hideNavigationDueToScroll, hidden)
        f.context.manabiSetHideNavigationDueToScroll(!hidden, 'touchstartCallbackHandler.noElement.nativeToggle')
        assert.equal(f.reader.navHUD.hideNavigationDueToScroll, !hidden)
    })
}

test('endcap return holds the card until the live button has a producer', () => {
    const f = fixture()
    const readiness = []
    f.reader.view.renderer.pageTrackingDidPublish = ready => readiness.push(ready)
    f.reader.bookReadingRuntime = { state: { ready: true } }
    f.context.manabiArticleProducer = {}
    f.seedPage('last-page', true)
    assert.equal(f.packets.at(-1).available, false)
    assert.deepEqual(readiness, [false])
    f.context.manabiArticleProducer = null
    f.reader.testRender('producer-ready')
    assert.equal(f.packets.at(-1).available, true)
    assert.deepEqual(readiness, [false, true])
})

test('endcap return with hidden Mark Read buttons restores read marker and publishes readiness immediately', () => {
    const f = fixture()
    const readiness = []
    f.reader.view.renderer.pageTrackingDidPublish = ready => readiness.push(ready)
    f.reader.bookReadingRuntime = { state: { ready: true } }
    f.context.document.body.dataset.mnbMarkReadButtonsVisible = 'false'
    f.context.document.body.getAttribute = key => (f.attributes.has(key) ? f.attributes.get(key) : null)
    f.seedPage('last-page', true)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    readiness.length = 0

    // Enter endcap with buttons hidden on a read last page, then return backward.
    f.reader.bookEndcap = { visible: true }
    f.reader.testRender('book-endcap')
    assert.deepEqual(readiness, [false])
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
    f.reader.bookEndcap.visible = false
    f.reader.testRender('book-endcap')
    assert.deepEqual(readiness, [false, true], 'hidden control must still hand off immediately without waiting for the 500ms timeout')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true', 'returning from endcap with hidden buttons must restore the read marker')

    // A deduplicated renderSignature when bookReadingRuntime becomes ready still publishes readiness.
    readiness.length = 0
    f.reader.bookReadingRuntime = { state: { ready: false } }
    f.reader.testRender('runtime-sync')
    assert.deepEqual(readiness, [false])
    f.reader.bookReadingRuntime.state.ready = true
    f.reader.testRender('runtime-sync')
    assert.deepEqual(readiness, [false, true])
})

test('#updatePageReadMarker skips #reader-stage layout reads while marker stays hidden, and fallback read sync populates side geometry', () => {
    const f = fixture()
    f.doc.body.classList = { contains: name => name === 'reader-vertical-writing' }
    f.context.document.body.getAttribute = key => (f.attributes.has(key) ? f.attributes.get(key) : null)
    let stageRectReads = 0
    const stageProps = new Map()
    const fakeStage = Object.assign(new f.context.HTMLElement(), {
        style: {
            removeProperty(name) { stageProps.delete(name) },
            setProperty(name, value) { stageProps.set(name, value) },
        },
        getBoundingClientRect() {
            stageRectReads += 1
            return { left: 0, top: 0, width: 390, height: 844 }
        },
    })
    const prevGetElementById = f.context.document.getElementById
    f.context.document.getElementById = id => (id === 'reader-stage' ? fakeStage : prevGetElementById(id))
    f.context.resolveFoliatePaginator = () => null
    f.context.getComputedStyle = () => ({ getPropertyValue: () => '' })
    f.context.segmentMetadataBootstrap = () => null
    f.context.visibleMarkReadSegmentIsRead = visibleMarkReadSegmentIsRead

    f.seedPage('unread-1', false)
    f.seedPage('unread-2', false)
    assert.equal(stageRectReads, 0, 'unread pages must not force #reader-stage layout reads')
    assert.equal(stageProps.has('--mnb-ebook-read-marker-side-left'), false)

    // Native slide commit fallback revealing a read page after unread pages must populate #reader-stage geometry.
    f.doc.body.classList = { contains: () => false }
    f.reader.articleReadingProgress = { readSegmentIdentifiers: ['seg-read-fallback'], sentenceIdentifiersRead: [] }
    f.reader.visiblePageCollectionGeneration += 1
    f.visibleRange.collapsed = true
    const changed = f.reader.testSyncNativeSlideRelocateReadMarker(
        f.doc,
        { visibleSegments: [{ segmentIdentifier: 'seg-read-fallback', segmentIdentifierAliases: ['seg-read-fallback'] }] },
        'page',
    )
    assert.equal(changed, true)
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'inline')
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    assert.equal(stageRectReads, 1, 'fallback read marker reveal must compute #reader-stage marker geometry')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-left'), '30px')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-height'), '844px')

    // A staged relocation can keep the read bit while the committed
    // chapter changes writing mode and geometry.
    fakeStage.getBoundingClientRect = () => ({ left: 0, top: 0, width: 390, height: 600 })
    f.doc.body.classList = { contains: name => name === 'reader-vertical-writing' }
    assert.equal(f.reader.testSyncNativeSlideRelocateReadMarker(
        f.doc, { visibleSegments: [{ segmentIdentifier: 'seg-read-fallback' }] }, 'navigation',
    ), false)
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-height'), '600px')

    fakeStage.getBoundingClientRect = () => {
        stageRectReads += 1
        return { left: 0, top: 0, width: 390, height: 844 }
    }
    // Returning to an unread page and then seeding a read page via #updatePageReadMarker recomputes geometry.
    f.visibleRange.collapsed = false
    f.seedPage('unread-3', false)
    stageRectReads = 0
    f.seedPage('read-4', true)
    assert.equal(stageRectReads, 1, 'read page must compute #reader-stage marker geometry')

    // The visible page contains one sentence. The rule still spans the
    // paginator viewport and uses its physical insets in both writing modes.
    fakeStage.getBoundingClientRect = () => ({ left: 10, top: 15, width: 390, height: 844 })
    const pageViewport = { left: 42, top: 72, width: 318, height: 730 }
    f.context.resolveFoliatePaginator = () => ({ getPageContentViewportRect: () => pageViewport })
    f.doc.body.classList = { contains: name => name === 'reader-vertical-writing' }
    f.seedPage('one-vertical-line')
    f.seedPage('one-vertical-line', true)
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-top-left'), '32px')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-top-right'), '40px')

    f.doc.body.classList = { contains: () => false }
    f.seedPage('one-horizontal-line')
    f.seedPage('one-horizontal-line', true)
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'inline')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-left'), '30px')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-top'), '57px')
    assert.equal(stageProps.get('--mnb-ebook-read-marker-side-height'), '730px')
})

test('foreground refresh waits for the live page while a neighboring card is captured', async () => {
    const f = fixture()
    const renderer = f.reader.view.renderer
    renderer.settledSlideMetricsSnapshot = { index: 0, page: 2, pages: 9 }
    f.seedPage('read-page', true)
    f.reader.testInvalidate('font-family-change')
    const count = f.packets.length
    renderer.snapshotPeekActive = true
    f.installPage('unread-neighbor')
    assert.equal(await f.reader.testRefreshState(), null)
    assert.equal(f.reader.pageTrackingStates.length, 0)
    assert.equal(f.packets.length, count)
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')

    const frames = []
    f.context.requestAnimationFrame = callback => frames.push(callback)
    f.installPage('read-page', true)
    renderer.snapshotPeekActive = false
    f.reader.cleanupPendingPeekTransitionSuppression()
    frames.shift()()
    assert.equal(frames.length, 0)
    assert.equal(f.packets.at(-1).available, true)
    assert.equal(f.packets.at(-1).isRead, true)
    assert.equal(f.reader.pageTrackingStates[0].payload.segments[0].sentenceIdentifier, 'read-page')
})

test('Mark completion holds the green marker while the same card is resampled', async () => {
    const f = fixture()
    const { renderer } = f.reader.view
    renderer.settledSlideMetricsSnapshot = { index: 0, page: 2, pages: 9 }
    f.doc.body.classList = { contains: name => name === 'reader-vertical-writing' }
    const body = f.context.document.body
    body.getAttribute = key => f.attributes.get(key) ?? null
    const writes = []
    const setAttribute = body.setAttribute
    body.setAttribute = (key, value) => {
        if (key === 'data-page-read-marker-read') writes.push(value)
        setAttribute(key, value)
    }

    f.seedPage('current-card')
    assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
    writes.length = 0
    f.reader.testSetVisibleBusy(true)
    f.reader.lastNativeMarkReadRequestOutcome = 'pending'
    f.reader.testRender('mark-read-busy')
    f.seedPage('current-card', true)
    f.reader.testInvalidate('renderer.relocate')
    f.reader.testSetVisibleBusy(false)
    f.reader.lastNativeMarkReadRequestOutcome = 'committed'
    f.reader.testRender('mark-read-finished')
    assert.equal(f.reader.pageTrackingStates.length, 0)
    assert.equal(f.packets.at(-1)?.available, false)
    assert.equal(f.packets.at(-1)?.isRead, true)
    assert.equal(f.packets.at(-1)?.canUnmark, false)
    assert.equal(f.packets.at(-1)?.requestOutcome, 'committed')

    f.installPage('current-card', true)
    await f.reader.testRefreshState()
    assert.equal(f.packets.at(-1)?.available, true)
    assert.deepEqual(writes, ['true'])

    // The chapter load starts before the outgoing iframe is replaced.
    // Producer setup can resample that same card between invalidations.
    f.context.requestLookupCloseForPageMotion = () => {}
    renderer.pageTurnPreviewCovering = true
    f.reader.testStartChapterTurn()
    assert.equal(f.packets.at(-1).available, false)
    assert.equal(f.packets.at(-1).isRead, true)
    f.installPage('current-card', true)
    await f.reader.testRefreshState()
    const outgoing = renderer.settledSlideMetricsSnapshot
    renderer.stagingDifferentSection = true
    renderer.displayedIndex = outgoing.index
    renderer.settledSlideMetricsSnapshot = null
    f.reader.testInvalidate('font-family-change-child')
    assert.equal(f.packets.at(-1).isRead, true)
    f.installPage('current-card', true)
    await f.reader.testRefreshState()
    f.reader.testInvalidate('document-load')
    renderer.stagingDifferentSection = false
    renderer.settledSlideMetricsSnapshot = outgoing
    f.installPage('current-card', true)
    await f.reader.testRefreshState()
    assert.deepEqual(writes, ['true'])

    renderer.settledSlideMetricsSnapshot.page = 3
    f.reader.testInvalidate('renderer.relocate')
    f.seedPage('unread-destination')
    assert.deepEqual(writes, ['true', 'false'])
})

test('same-page foreground reflow withdraws subjects without flashing read chrome', async () => {
    const f = fixture()
    f.reader.view.renderer.settledSlideMetricsSnapshot = { index: 0, page: 2, pages: 9 }
    f.seedPage('read-page', true)
    // Typography changes can repaginate the chapter under the same page.
    f.reader.view.renderer.settledSlideMetricsSnapshot.pages = 10
    for (const reason of ['font-size-change', 'renderer.relocate']) {
        f.reader.testInvalidate(reason)
        assert.equal(f.reader.pageTrackingStates.length, 0)
        assert.equal(f.packets.at(-1).available, false)
        assert.equal(f.packets.at(-1).isRead, true)
        assert.equal(f.packets.at(-1).reason, 'invalidation:same-page')
        assert.equal(f.packets.at(-1).canUnmark, false)
        assert.equal(f.attributes.get('data-page-read-marker-read'), 'true')
    }
    f.reader.view.renderer.settledSlideMetricsSnapshot.page = 3
    f.reader.testInvalidate()
    assert.equal(f.attributes.get('data-page-read-marker-read'), 'false')
})

for (const phase of ['during', 'after', 'account', 'expired', 'layout', 'neighbor', 'failed', 'new-pass', 'retired', 'older-retirement']) {
    test(`pending Mark requires the original chapter and a live receipt (${phase})`, async t => {
        const f = pendingNativeMark(t)
        const { reader, book } = f
        const runtime = book.runtime
        const segment = { i: 'runtime', sid: 'current-page-segment', sentenceID: 'sentence' }
        Object.assign(f.context, { visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead,
            visibleTrackingSignatureForResult: productionVisibleTrackingSignature() })
        vm.runInContext(source.slice(source.indexOf('const buildVisiblePageTrackingStates ='),
            source.indexOf('const isZip =')) + 'globalThis.buildVisiblePageTrackingStates = buildVisiblePageTrackingStates;', f.context)
        const publish = revision => {
            const sample = book.response(revision, undefined, [segment.sid])
            sample.state.manualSupportRevision = 'support'
            sample.state.manualOverlayUnmarkEnabled = true
            if (phase === 'new-pass') sample.state.scope.chapterEpochID = 'successor'
            assert.equal(runtime.state.apply('native', { ...sample, nativeRefresh: true,
                location: { ...runtime.state.location, locationRevision: runtime.state.locationRevision } }), true)
        }
        const reflow = ['layout', 'neighbor', 'failed', 'new-pass'].includes(phase)
        if (reflow) {
            reader.testInvalidate(phase === 'layout' ? 'font-size-change' : 'renderer.relocate')
            if (phase !== 'layout') {
                runtime.updateLocation(true)
                f.seedPage('neighbor')
            }
            if (phase === 'neighbor') {
                const requestID = f.requests[0].message.requestID
                assert.equal(reader.nativeMarkReadRequestCoordinator.cancel(requestID), false)
                assert.equal(f.controls.length, 0)
                const poll = [...f.timers.values()].find(timer => timer.delay === 15_000)
                poll.callback()
                assert.equal(f.controls.at(-1).manualReadPendingOperation, 'status')
                assert.equal(f.controls.at(-1).manualReadPendingHistoryRecovery, undefined)
            }
            if (phase === 'new-pass') publish(3)
        } else {
            assert.equal(runtime.state.apply('native', { ok: false, nativeRefresh: true,
                publicationReconciling: true, accountPresentation: runtime.state.accountPresentation,
                location: { ...runtime.state.location, locationRevision: runtime.state.locationRevision } }), false)
            assert.equal(f.packets.at(-1).available, false)
        }
        if (phase === 'account') runtime.accountDidChange('2:1')
        if (phase === 'after') publish(3)
        if (phase === 'retired') reader.testNativeRetirement(2)
        if (phase === 'older-retirement' || phase === 'retired') reader.testNativeRetirement(1)
        const queriesBeforeDelivery = book.requests.length
        assert.equal(f.deliver({ recentMarkUndoAvailable: true, recentMarkUndoRemainingMilliseconds: 12345,
            manualSupportRevision: 'support', ...(phase === 'failed' ? { success: false, errorCode: 'writeFailed' } : {}) }), true)
        assert.equal((await f.join()).value, phase !== 'failed')
        if (phase === 'layout' || phase === 'neighbor') assert.equal(book.requests.length, queriesBeforeDelivery + 1)
        if (phase === 'expired') [...f.timers.values()].find(timer => timer.delay === 12345).callback()
        if (!reflow && phase !== 'after') {
            assert.equal(f.packets.at(-1).available, false)
            publish(3)
        }
        assert.deepEqual(f.moves, [])
        if (phase === 'neighbor') {
            // Demand hydration now resamples the neighbor after the reply.
            reader.visiblePageSegmentSnapshot.result.segmentMetadataBootstrap = {
                byID: new Map(), segmentIDsBySentenceID: new Map(),
            }
            assert.equal(await reader.unmarkVisiblePageAsRead(), false)
        }
        reader.testInvalidate()
        runtime.updateLocation(true)
        f.seedPage('neighbor')
        reader.testInvalidate()
        runtime.updateLocation(true)
        publish(4)
        f.installPage('current-page', true)
        Object.assign(reader.visiblePageSegmentSnapshot.result, {
            visibleSegments: [{ segmentIdentifier: segment.sid }],
            segmentMetadataBootstrap: { byID: new Map([[segment.sid, segment]]),
                segmentIDsBySentenceID: new Map([[segment.sentenceID, [segment.i]]]) },
        })
        const state = await reader.testRefreshState()
        assert.equal(state.isRead, true)
        assert.equal(state.canUnmark, ['during', 'after', 'layout', 'neighbor', 'older-retirement'].includes(phase))
        assert.equal(f.requests.length, 1)
    })
}

for (const route of [
    'early-read', 'early-layout', 'early-neighbor', 'page', 'page-expired', 'timer-delayed', 'tap-before-repaint', 'peek-expired', 'neighbor-revoked', 'sync', 'sync-support-change', 'sync-account-change', 'sync-expired', 'failure',
    'endcap', 'endcap-account-change', 'endcap-chapter-reset', 'endcap-support-change',
    'chapter', 'chapter-url-only', 'chapter-new-content', 'chapter-new-pass', 'chapter-support-change',
    'chapter-late-sidecar', 'chapter-no-catalog', 'chapter-error',
    'reloaded-frame', 'reloaded-frame-new-content', 'mixed-viewport', 'mixed-viewport-hydrating', 'mixed-viewport-collapsed-undo',
]) {
    test(`recent native Mark revalidates only the original offer after returning from ${route}`, async t => {
        const f = fixture()
        const { runtime, requests, response } = bookRuntimeFixture(f)
        t.after(() => runtime.close())
        const { reader } = f
        const slideMessages = []
        f.context.getNativeSlideControllerBridge = () => ({ postMessage: payload => slideMessages.push(payload) })
        f.context.getComputedStyle = () => ({ getPropertyValue: () => '' })
        f.context.document.body.getAttribute = key => f.attributes.get(key) ?? null
        f.context.document.documentElement = { dataset: { mnbReaderRenderReady: '1' } }
        reader.view.renderer.getAttribute = name => name === 'page-turn' ? 'slide' : null
        const metrics = reader.view.renderer.settledSlideMetricsSnapshot = { index: 0, page: 2, pages: 8 }
        const segment = { i: 'runtime', sid: 'marked-segment', sentenceID: 'sentence', j: [1], x: 'word' }
        const collapsedUndo = route === 'mixed-viewport-collapsed-undo'
        const hydrating = route === 'mixed-viewport-hydrating' || collapsedUndo
        const mixedViewport = route === 'mixed-viewport' || hydrating
        const markerWrites = []
        if (hydrating) {
            f.doc.body.classList = { contains: name => name === 'reader-vertical-writing' }
            const body = f.context.document.body
            const setAttribute = body.setAttribute
            body.setAttribute = (name, value) => {
                if (name === 'data-page-read-marker-read') markerWrites.push(value)
                setAttribute(name, value)
            }
        }
        const priorSegments = mixedViewport ? Array.from({ length: 7 }, (_, index) => ({
            i: `prior-runtime-${index}`, sid: `prior-stable-${index}`, sentenceID: `prior-sentence-${index}`,
        })) : []
        const pageSegments = [segment, ...priorSegments]
        const publish = (revision, { isEndPage = false, resetChapter = false, support = 'support', enabled = true, marked = true } = {}) => {
            const sample = response(revision, undefined, isEndPage || !marked ? [] : [segment.sid],
                isEndPage ? [] : priorSegments.map(item => item.sentenceID))
            sample.state.manualSupportRevision = support
            sample.state.manualOverlayUnmarkEnabled = enabled
            if (isEndPage) {
                sample.state.scope = null
                Object.assign(sample.context, { isEndPage: true, scope: null, sectionLocation: null })
            } else if (resetChapter) sample.state.scope.chapterEpochID = 'next-pass'
            const request = requests.at(-1)
            assert.equal(runtime.state.apply(request.requestID, { ...sample,
                location: { sectionURL: request.sectionURL, isEndPage, locationRevision: request.locationRevision } }), true)
        }
        Object.assign(f.context, { visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead,
            segmentEntryIDsForMetadata: (item, lexicon) => lexicon === 'jmdict' ? item.j ?? [] : [],
            visibleTrackingSignatureForResult: productionVisibleTrackingSignature() })
        vm.runInContext(source.slice(source.indexOf('const buildVisiblePageTrackingStates ='),
            source.indexOf('const isZip =')) + 'globalThis.buildVisiblePageTrackingStates = buildVisiblePageTrackingStates;', f.context)
        let displayedDocument = f.doc
        const samplePage = async (visible = pageSegments) => {
            f.installPage('marked', true)
            reader.visiblePageSegmentSnapshot.doc = displayedDocument
            Object.assign(reader.visiblePageSegmentSnapshot.result, {
                visibleSegments: visible.map(item => ({ segmentIdentifier: item.sid })),
                missingIdentifierCount: 0,
                segmentMetadataBootstrap: { byID: new Map(pageSegments.map(item => [item.sid, item])),
                    segmentIDsBySentenceID: new Map(pageSegments.map(item => [item.sentenceID, [item.i]])) },
            })
            return reader.testRefreshState()
        }
        f.seedPage('marked')
        if (mixedViewport) {
            runtime.state.refresh()
            publish(1, { marked: false })
            const unreadState = await samplePage()
            assert.deepEqual(Array.from(unreadState.payload.segments, item => item.stableSegmentID), [segment.sid])
        }
        markerWrites.length = 0
        if ((route.startsWith('chapter') && route !== 'chapter-url-only') || route.startsWith('reloaded-frame')) {
            f.doc.body.dataset = { mnbNativeSidecarContentFingerprint: 'chapter-one' }
            reader.pageTrackingStates[0].payload.nativeSidecarContentFingerprint = 'chapter-one'
        }
        let acknowledge
        reader.nativeMarkReadRequestCoordinator.request = request => {
            f.requests.push(request)
            return new Promise(resolve => { acknowledge = nativeResult => resolve({
                success: true, presentationAllowed: true, nativeResult, context: request.context,
            }) })
        }
        const mark = reader.markVisiblePageAsRead('native', null, hydrating ? 'phone-feedback' : null)
        // A full native chapter refresh can arrive before the command reply.
        runtime.state.refresh()
        publish(3)
        assert.equal((await samplePage()).canUnmark, false)
        if (hydrating) {
            assert.deepEqual(markerWrites, ['true'])
            assert.equal(f.packets.at(-1).isBusy, true)
            assert.deepEqual(f.moves, [])
        }
        if (route.startsWith('early-')) {
            const packet = f.packets.at(-1)
            assert.equal(packet.isRead, true)
            assert.equal(packet.isBusy, true, 'a progress publication cannot finish the pending command')
            assert.equal(packet.canUnmark, false, 'Undo still requires the native receipt')
            if (route !== 'early-read') {
                reader.testInvalidate('layout-change')
                assert.equal(f.packets.at(-1).isRead, true)
                assert.equal(f.packets.at(-1).isBusy, true)
                assert.equal(f.packets.at(-1).canUnmark, false)
                if (route === 'early-neighbor') {
                    metrics.page += 1
                    reader.testInvalidate('renderer.relocate')
                    f.seedPage('neighbor', true)
                    assert.equal(f.packets.at(-1).isBusy, false, 'a different page must not inherit the pending state')
                } else {
                    await samplePage()
                    assert.equal(f.packets.at(-1).isBusy, true)
                }
            }
        }
        const frame = hydrating ? pageFrameClock(f) : null
        if (hydrating) f.doc.__manabiVisibleStatusHydrationActiveCount = 1
        acknowledge({ stateSnapshotSequence: 2, recentMarkUndoAvailable: true,
            recentMarkUndoRemainingMilliseconds: 12345, manualSupportRevision: 'support' })
        assert.equal(await mark, true)
        if (hydrating) {
            assert.equal(f.packets.at(-1).canUnmark, true)
            assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
            assert.deepEqual(markerWrites, ['true'], 'the receipt must not reset the published green bar')
            assert.deepEqual(f.moves, [])
            await frame()
            assert.equal(f.attributes.get('data-page-read-marker-transition'), 'instant',
                'an early publication must finish its fade before capture')
            assert.deepEqual(f.moves, [])
            await frame()
            assert.deepEqual(f.moves, ['right'])
            const offer = slideMessages.at(-1)
            assert.equal(offer.currentPageCanUnmark, true, 'the outgoing card must get Undo before advance')
            assert.equal(offer.pageUndoSequence, 2)
            assert.equal(offer.action, 'pageUndoOffered', 'hydration must still block pixel capture')
            assert.equal(offer.sectionIndex, metrics.index)
            assert.equal(offer.pageIndex, 2)
            assert.equal(offer.totalPages, metrics.pages)
            assert.equal(offer.currentPageIsRead, true)
            assert.equal(slideMessages.filter(m => m.action === 'pageUndoOffered').length, 1)
            assert.deepEqual(markerWrites, ['true'], 'starting the turn leaves the green bar on the outgoing page')
            f.doc.__manabiVisibleStatusHydrationActiveCount = 0
            await frame(2)
            assert.deepEqual(f.moves, ['right'])
        }
        if (route === 'early-neighbor') {
            assert.equal(f.packets.at(-1).canUnmark, false)
            return
        }
        if (route.startsWith('early-')) {
            assert.equal(f.packets.at(-1).isBusy, false)
            assert.equal(f.packets.at(-1).canUnmark, true, 'no extra animation frame is required')
            assert.equal(slideMessages.at(-1)?.currentPageCanUnmark, true)
            return
        }
        if (route === 'tap-before-repaint') {
            // A full read projection beat Mark's reply. Tap before the next frame.
            const undo = reader.unmarkVisiblePageAsRead()
            await Promise.resolve()
            assert.equal(f.requests.length, 2)
            assert.equal(f.requests.at(-1).context.payload.desiredState, 'unmarked')
            acknowledge({ stateSnapshotSequence: 6 })
            assert.equal(await undo, true)
            return
        }
        assert.equal((await samplePage()).canUnmark, true)
        assert.equal(slideMessages.at(-1)?.currentPageCanUnmark, true)
        if (route === 'mixed-viewport') {
            const advance = [...f.timers.values()].find(timer => timer.delay === 430)
            advance.callback()
            await new Promise(resolve => setImmediate(resolve))
            assert.deepEqual(f.moves, ['right'])
        }
        if (route === 'timer-delayed') {
            // A suspended WebView can render again before the expiry task runs.
            f.context.Date = { now: () => Date.now() + 20000 }
            reader.testRender('producer-ready')
            assert.equal(slideMessages.at(-1).pageUndoSequence, 0, 'cached neighbors must also lose Undo')
            assert.equal(f.packets.at(-1).isRead, true)
            assert.equal(f.packets.at(-1).canUnmark, false)
            assert.equal(await reader.unmarkVisiblePageAsRead(), false)
            assert.equal(f.requests.length, 1)
            return
        }
        if (route === 'peek-expired') {
            reader.view.renderer.snapshotPeekActive = true
            const expiry = [...f.timers.values()].find(timer => timer.delay === 12345)
            expiry.callback()
            assert.equal(slideMessages.at(-1)?.action, 'pageUndoRetired')
            assert.equal(slideMessages.at(-1)?.pageUndoSequence, 2)
            return
        }
        if (route === 'page-expired') {
            const signature = reader.getNativeSlideTrackingSignature()
            const expiry = [...f.timers.values()].find(timer => timer.delay === 12345)
            expiry.callback()
            assert.equal(reader.getNativeSlideTrackingSignature(), signature, 'expiry must not invalidate page images')
            assert.equal(slideMessages.at(-1)?.currentPageCanUnmark, false)
            assert.equal(slideMessages.at(-1)?.pageUndoSequence, 0)
            assert.equal(await reader.unmarkVisiblePageAsRead(), false)
            assert.equal(f.requests.length, 1)
            return
        }
        if (mixedViewport || ['page', 'neighbor-revoked', 'failure'].includes(route) || route.startsWith('sync')) {
            metrics.page = 3
            reader.testInvalidate()
            runtime.updateLocation(true)
            publish(4)
            if (route === 'mixed-viewport') {
                assert.equal((await samplePage(priorSegments.slice(-1))).canUnmark, false)
            } else {
                f.seedPage('neighbor')
            }
            if (hydrating) assert.deepEqual(markerWrites, ['true', 'false'])
            assert.equal(slideMessages.at(-1)?.currentPageCanUnmark, false)
            if (route === 'neighbor-revoked') {
                const signature = reader.getNativeSlideTrackingSignature()
                assert.equal(slideMessages.at(-1)?.pageUndoSequence, 2)
                runtime.state.refresh()
                publish(5, { enabled: false })
                assert.equal(reader.getNativeSlideTrackingSignature(), signature)
                assert.equal(slideMessages.at(-1)?.pageUndoSequence, 0)
                return
            }
            if (route !== 'page' && !mixedViewport) {
                const expiry = [...f.timers.values()].find(timer => timer.delay === 12345)
                const rejectSample = () => runtime.state.apply('native', {
                    ok: false, nativeRefresh: true, publicationReconciling: route !== 'failure',
                    accountPresentation: runtime.state.accountPresentation,
                    location: { ...runtime.state.location, locationRevision: runtime.state.locationRevision },
                })
                assert.equal(rejectSample(), false)
                assert.equal(f.packets.at(-1)?.available, false)
                assert.equal(await reader.unmarkVisiblePageAsRead(), false)
                assert.equal(f.requests.length, 1)
                if (route === 'sync-expired') expiry.callback()
                if (route === 'sync-account-change') runtime.accountDidChange('2:1')
            }
            metrics.page = 2
            reader.testInvalidate()
            runtime.updateLocation(true)
        } else if (route.startsWith('reloaded-frame')) {
            metrics.page = 3
            reader.testInvalidate()
            runtime.updateLocation(true)
            publish(4)
            metrics.page = 2
            displayedDocument = { ...f.doc, body: { ...f.doc.body, dataset: {
                mnbNativeSidecarContentFingerprint: route === 'reloaded-frame' ? 'chapter-one' : 'changed',
            } } }
            f.context.isDocumentLike = doc => doc === displayedDocument || doc === f.doc
            reader.view.renderer.getContents = () => [{ index: 0, doc: displayedDocument }]
            reader.testInvalidate('document-load')
            runtime.updateLocation(true)
            assert.equal(await reader.unmarkVisiblePageAsRead(), false, 'Replacement has no chapter authority before a new publication')
            assert.equal(f.requests.length, 1)
        } else if (route.startsWith('chapter')) {
            const other = { location: { href: 'ebook://fixture/second.xhtml' }, body: {}, defaultView: {
                manabi_applyBookReadingPresentation: () => true,
            } }
            f.context.isDocumentLike = doc => doc === other || doc === f.doc
            reader.view.renderer.getContents = () => [{ index: 1, doc: other }]
            reader.view.renderer.displayedIndex = 1
            runtime.updateLocation(true)
            if (route === 'chapter-no-catalog' || route === 'chapter-error') {
                assert.equal(runtime.state.apply(requests.at(-1).requestID, {
                    ok: false, awaitingChapterCatalog: route === 'chapter-no-catalog',
                    accountPresentation: runtime.state.accountPresentation,
                }), false)
                runtime.state.refresh()
            }
            const next = response(4, undefined, [])
            next.state.scope.chapterKey = 'b'.repeat(64)
            next.state.manualSupportRevision = 'support'
            next.state.manualOverlayUnmarkEnabled = true
            next.context.sectionLocation = 'second.xhtml'
            assert.equal(runtime.state.apply(requests.at(-1).requestID, { ...next,
                location: { ...runtime.state.location, locationRevision: runtime.state.locationRevision } }), true)
            f.seedPage('other-chapter', true)
            assert.equal(await reader.unmarkVisiblePageAsRead(), false)
            reader.view.renderer.getContents = () => [{ index: 0, doc: f.doc }]
            reader.view.renderer.displayedIndex = 0
            if (route === 'chapter-new-content') f.doc.body.dataset.mnbNativeSidecarContentFingerprint = 'changed'
            if (route === 'chapter-late-sidecar') delete f.doc.body.dataset.mnbNativeSidecarContentFingerprint
            runtime.updateLocation(true)
        } else {
            assert.equal(runtime.endcap.enter(), true)
            publish(4, { isEndPage: true })
            assert.equal(f.packets.at(-1).available, false)
            if (route === 'endcap-account-change') runtime.accountDidChange('2:1')
            assert.equal(runtime.endcap.leave(), true)
        }
        publish(5, { resetChapter: route === 'endcap-chapter-reset' || route === 'chapter-new-pass',
            support: route.endsWith('-support-change') ? 'other' : 'support' })
        if (route === 'chapter-late-sidecar') {
            assert.equal((await samplePage()).canUnmark, false)
            assert.equal(await reader.unmarkVisiblePageAsRead(), false)
            f.doc.body.dataset.mnbNativeSidecarContentFingerprint = 'chapter-one'
        }
        const state = await samplePage(route === 'mixed-viewport' ? priorSegments : pageSegments)
        const eligible = mixedViewport || ['page', 'sync', 'endcap', 'chapter', 'chapter-url-only', 'chapter-late-sidecar', 'chapter-no-catalog', 'reloaded-frame'].includes(route)
        assert.equal(state.canUnmark, eligible)
        assert.equal(slideMessages.at(-1)?.currentPageCanUnmark, eligible)
        assert.equal(f.packets.at(-1).canUnmark, eligible)
        if (!eligible) return
        if (hydrating) {
            assert.deepEqual(markerWrites, ['true', 'false', 'true'])
            const state = runtime.state
            assert.equal(state.apply('native', {
                ok: false, nativeRefresh: true, publicationReconciling: true,
                accountPresentation: state.accountPresentation,
                location: { ...state.location, locationRevision: state.locationRevision },
            }), false)
            assert.equal(f.packets.at(-1).available, false)
            assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
            assert.deepEqual(markerWrites, ['true', 'false', 'true'], 'reconciliation must retain the returned page’s bar')
            assert.equal(await reader.unmarkVisiblePageAsRead(), false)
            assert.equal(f.requests.length, 1, 'a retained read marker must not authorize Undo')
            state.refresh()
            publish(6)
            reader.testRender('producer-ready')
            assert.deepEqual(markerWrites, ['true', 'false', 'true'], 'producer readiness must wait for the fresh sample')
            assert.equal((await samplePage()).canUnmark, true)
            assert.deepEqual(markerWrites, ['true', 'false', 'true'])
        }
        const frames = new Map()
        if (collapsedUndo) {
            // The displayed page has a valid sidecar sample. Its live DOM
            // Range can collapse before the post-Undo publication arrives.
            f.visibleRange.collapsed = true
            let nextFrame = 0
            f.context.requestAnimationFrame = callback => {
                frames.set(++nextFrame, callback)
                return nextFrame
            }
            f.context.cancelAnimationFrame = id => frames.delete(id)
        }
        const undo = reader.unmarkVisiblePageAsRead('native', null, 'returned-page-undo')
        assert.equal(f.requests.length, 2)
        const payload = f.requests.at(-1).context.payload
        assert.equal(payload.desiredState, 'unmarked')
        assert.equal(payload.expectedManualSupportRevision, 'support')
        assert.deepEqual(Array.from(payload.segments, item => item.stableSegmentID), [segment.sid])
        const undoRevision = hydrating ? 7 : 6
        acknowledge({ stateSnapshotSequence: undoRevision })
        assert.equal(await undo, true)
        if (hydrating) {
            assert.deepEqual(markerWrites, ['true', 'false', 'true'])
            publish(undoRevision, { marked: false })
            if (collapsedUndo) {
                for (let i = 0; i < 4 && frames.size; i++) {
                    const callbacks = Array.from(frames.values())
                    frames.clear()
                    for (const frame of callbacks) frame(0)
                    await Promise.resolve()
                }
                // No demand resample, tap, or new navigation may be needed.
                const settled = f.packets.at(-1)
                assert.equal(settled.available, true)
                assert.equal(settled.isBusy, false)
                assert.equal(settled.isRead, false)
                assert.equal(settled.canUnmark, false)
                assert.equal(settled.settledPageActionID, 'returned-page-undo')
                assert.deepEqual(markerWrites, ['true', 'false', 'true', 'false'])
                return
            }
            const afterUndo = await samplePage()
            assert.equal(f.attributes.get('data-page-read-marker-axis'), 'block')
            assert.equal(afterUndo.isRead, false)
            assert.equal(afterUndo.canUnmark, false)
            assert.deepEqual(markerWrites, ['true', 'false', 'true', 'false'])
            assert.deepEqual(f.moves, ['right'], 'later publications and Undo cannot replay the automatic turn')
        }
    })
}

test('a chapter projection before relocation detaches Undo and requires a verified return document', () => {
    const scope = { articleProgressID: 'book', articleEpochID: 'pass', chapterKey: 'one', chapterEpochID: 'visit' }
    const progress = { ...scope, scope, manualOverlayUnmarkEnabled: true, manualSupportRevision: 'support' }
    const doc = href => ({ location: { href } })
    const receipt = { document: doc('ebook://fixture/one.xhtml#a'), scope, accountPresentation: '1:1',
        manualSupportRevision: 'support', segments: [{ stableSegmentID: 'seg' }] }
    const accept = (offer, state, document) => offer.acceptProjection(state, { accountPresentation: '1:1', document })
    for (const [href, accepted] of [['ebook://fixture/one.xhtml#b', true], ['ebook://fixture/two.xhtml', false],
        [undefined, false], ['about:blank', false]]) {
        const offer = new PageMarkUndoOffer(receipt, 10000)
        assert.equal(accept(offer, { ...progress, scope: { ...scope, chapterKey: 'two' } }, doc('ebook://fixture/two.xhtml')), true)
        assert.equal(offer.document, null)
        const returning = doc(href)
        assert.equal(accept(offer, progress, returning), accepted)
        assert.equal(offer.document, accepted ? returning : null)
        assert.equal(offer.expiresAtMs, 10000)
    }
    const blank = new PageMarkUndoOffer({ ...receipt, document: doc('about:blank') }, 10000)
    assert.equal(blank.retainOnInvalidation({ chapterTransition: true }), false)
})

test('viewer suppresses top DOM pending notices for ordinary saves while keeping recovery-failed and finished', () => {
    const f = fixture()
    const onPending = f.getOnPending()
    assert.equal(typeof onPending, 'function')

    onPending({ requestID: 'req-1', phase: 'pending', recoveryOnly: false, cancel() {} })
    onPending({ requestID: 'req-1', phase: 'cancelling', recoveryOnly: false, cancel() {} })
    onPending({ requestID: 'req-1', phase: 'pending', recoveryOnly: true, cancel() {} })
    assert.deepEqual(f.pendingNotices, [], 'ordinary slow/pending/recovery saves must not inject top DOM notice')

    onPending({ requestID: 'req-1', phase: 'recovery-failed', recoveryOnly: true, outcomeKnown: false })
    onPending({ requestID: 'req-1', phase: 'finished' })
    assert.deepEqual(
        f.pendingNotices.map(entry => entry.phase),
        ['recovery-failed', 'finished']
    )
})

test('a slow native page Mark keeps polling without inserting a banner or repeating the write', async t => {
    const f = pendingNativeMark(t, 'slow-tap')
    const slow = [...f.timers.values()].find(timer => timer.delay === 15_000)
    assert.ok(slow)
    slow.callback()
    assert.deepEqual(f.pendingNotices, [])
    assert.equal(f.controls.at(-1).manualReadPendingOperation, 'status')
    assert.equal(f.packets.at(-1).isBusy, true)
    assert.equal(f.requests.length, 1)
    assert.equal(f.deliver(), true)
    f.installPage('current-page', true)
    assert.equal((await f.join({ publish: true })).value, true)
    assert.deepEqual(f.pendingNotices.map(state => state.phase), ['finished'])
    assert.equal(f.requests.length, 1)
    assert.equal(f.packets.at(-1).isBusy, false)
})

test('EPUB hit targets retain live writing direction and scope when cached words omit lookupPayload', () => {
    const start = source.indexOf('const postNativeLookupHitTargetsForVisibleSegments =')
    const end = source.indexOf('const postNativeLookupPageTurnDisplayReady =', start)
    assert.ok(start > 0 && end > start, 'expected postNativeLookupHitTargetsForVisibleSegments in ebook-viewer.js')
    const fnSource = source.slice(start, end)
    const scope = {
        articleProgressID: 'book-article-1',
        articleEpochID: 'epoch-1',
        chapterKey: 'chapter-key-1',
        chapterEpochID: null,
    }
    const posted = []
    const ctx = vm.createContext({
        performanceNowMs: () => 0,
        ebookDocumentFrameIdentity: () => ({ frameKey: 'ebook://book/ch1.xhtml', documentURL: 'ebook://book/ch1.xhtml' }),
        nativeLookupSharedStylePayloadForDocument: () => ({ isVerticalWriting: true }),
        manabiTimelineMeasure() {},
        document: { documentElement: { clientWidth: 390, clientHeight: 844 } },
        window: {
            innerWidth: 390,
            innerHeight: 844,
            visualViewport: { width: 390, height: 844, scale: 1 },
            webkit: {
                messageHandlers: {
                    nativeLookupHitTargetsUpdated: { postMessage: payload => posted.push(payload) },
                },
            },
        },
        globalThis: {},
    })
    ctx.globalThis = ctx
    ctx.reader = { bookReadingRuntime: { captureScope: () => scope } }
    const postTargets = vm.runInContext(`${fnSource}; postNativeLookupHitTargetsForVisibleSegments`, ctx)

    const doc = {
        defaultView: {
            webkit: ctx.window.webkit,
            manabi_resetNativeLookupHitTargets() {},
            manabi_nativeLookupHitTargetForSegment(node, rects) {
                if (node.id === 'seg-cached') {
                    return { elementId: 'seg-cached', rects, lookupPayload: null }
                }
                return { elementId: node.id, rects, lookupPayload: { isVerticalWriting: true, bookReadingScope: { chapterKey: 'stale' } } }
            },
        },
    }
    const visiblePage = {
        visibleSegments: [
            { node: { id: 'seg-cached' }, rects: [{ left: 10, top: 20, width: 30, height: 18 }] },
            { node: { id: 'seg-style' }, rects: [{ left: 50, top: 20, width: 30, height: 18 }] },
        ],
        frameLeft: 0,
        frameTop: 0,
    }
    const count = postTargets(doc, visiblePage, 'chapter-pass-publication')

    assert.equal(count, 2)
    assert.equal(posted.length, 1)
    const published = JSON.parse(JSON.stringify(posted[0]))
    assert.deepEqual(published.bookReadingScope, scope)
    assert.deepEqual(published.targets[0].lookupPayload, { isVerticalWriting: true, bookReadingScope: scope })
    assert.deepEqual(published.targets[1].lookupPayload, { isVerticalWriting: true, bookReadingScope: scope })

    ctx.reader = null
    ctx.nativeLookupSharedStylePayloadForDocument = () => ({ isVerticalWriting: false })
    postTargets(doc, visiblePage, 'relayout')
    const [cached, explicit] = JSON.parse(JSON.stringify(posted[1])).targets
    assert.deepEqual(cached.lookupPayload, { isVerticalWriting: false })
    assert.deepEqual(explicit.lookupPayload, { isVerticalWriting: true, bookReadingScope: null })
})

test('deferred mark-read refresh publishes synchronously before loading-cleared overlay state', async () => {
    const f = fixture()
    const events = []
    const bodyClasses = new Set(['loading', 'loading-visual'])
    f.context.document.body.classList = {
        contains: name => bodyClasses.has(name),
        add: name => { bodyClasses.add(name) },
        remove: name => { bodyClasses.delete(name) },
        toggle: (name, force) => {
            const next = force === undefined ? !bodyClasses.has(name) : Boolean(force)
            if (next) bodyClasses.add(name)
            else bodyClasses.delete(name)
            return next
        },
    }
    f.context.webkit.messageHandlers.ebookNativeMarkReadState = {
        postMessage: payload => events.push({ kind: 'markRead', available: payload.available, isRead: payload.isRead }),
    }
    f.context.webkit.messageHandlers.ebookNativeOverlayState = {
        postMessage: payload => events.push({ kind: 'overlay', isLoading: payload.isLoading, source: payload.source }),
    }
    f.installPage('initial-page', false)
    f.reader.pageTrackingStatesGeneration = -1
    f.reader.loadingPaintPending = true
    f.context.__manabiRestoreInProgress = false

    // Applying progress while still loading must defer rather than drop the refresh.
    f.reader.applyBookReadingProgress({
        readSegmentIdentifiers: [],
        sentenceIdentifiersRead: [],
    }, 'initial-progress', true)
    assert.equal(events.length, 0)

    // Clearing loading synchronously flushes Mark Read BEFORE posting isLoading: false.
    f.reader.setLoadingIndicator(false, 'didDisplay', { paintCommitted: true })
    await Promise.resolve()

    const markReadIndex = events.findIndex(item => item.kind === 'markRead' && item.available === true)
    const overlayClearIndex = events.findIndex(item => item.kind === 'overlay' && item.isLoading === false)
    assert.notEqual(markReadIndex, -1, 'expected markRead(available: true) to publish on loading clear')
    assert.notEqual(overlayClearIndex, -1, 'expected overlay(isLoading: false) to publish on loading clear')
    assert.ok(markReadIndex < overlayClearIndex, 'markRead must publish before loading overlay clears')
})

test('applyNativeBookReadProjection refreshes lookup targets only on pass change or unpublished scope', () => {
    const f = fixture()
    const book = bookRuntimeFixture(f)
    const refreshReasons = []
    f.reader.refreshNativeLookupHitTargets = reason => refreshReasons.push(reason)
    const scope = book.runtime.state.snapshotScope
    const state = book.runtime.state.state

    f.reader.nativeLookupPublishedBookReadingScopeKey = bookScopeKey(scope)
    f.reader.testNativeBookReadProjection(state, { passChanged: false })
    assert.deepEqual(refreshReasons, [])

    f.reader.testNativeBookReadProjection(state, { passChanged: true })
    assert.deepEqual(refreshReasons, ['chapter-pass-publication'])

    refreshReasons.length = 0
    f.reader.nativeLookupPublishedBookReadingScopeKey = null
    f.reader.testNativeBookReadProjection(state, { passChanged: false })
    assert.deepEqual(refreshReasons, ['chapter-pass-publication'])

    refreshReasons.length = 0
    f.reader.nativeLookupPublishedBookReadingScopeKey = bookScopeKey({
        ...scope,
        chapterEpochID: 'chapter-epoch-0',
    })
    f.reader.testNativeBookReadProjection(state, { passChanged: false })
    assert.deepEqual(refreshReasons, ['chapter-pass-publication'])
})
