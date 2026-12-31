import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import test from 'node:test'
import vm from 'node:vm'
import { NativeSlidePaintGate } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-slide-paint.js'
import { PageMarkAdvance } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-page-mark-advance.js'
import { bookScopeKey } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/book-reading-state.js'
import { statusHydrationRadius } from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-visible-status-hydration.js'
import {
    refreshCommittedVisibleMarkReadState,
    pageCommandHasFullPublication,
    PageActionReceipt,
} from '../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/native-mark-read-request.js'

const source = readFileSync(
    new URL('../../Sources/LakeOfFireReader/Resources/Resources/foliate-js/ebook-viewer.js', import.meta.url),
    'utf8',
)

function createReaderHarness() {
    const classStart = source.indexOf('class Reader {')
    const classEnd = source.indexOf('\n}\n', classStart)
    assert.ok(classStart > 0 && classEnd > classStart, 'expected Reader class in ebook-viewer.js')
    const readerClass = source.slice(classStart, classEnd) + `
        invalidateVisibleForTest(reason) { this.#invalidateVisiblePageSegmentSnapshot(reason) }
        restoreSnapshotPeekForTest(saved) { this.#restoreSnapshotPeekDomState(saved, { refreshNavPaint: false }) }
        renderButtonsForTest(reason) { this.#renderPageTrackingButtons(reason) }
        submitPayloadForTest(payload, options) { return this.#submitMarkReadPayload(payload, options) }
        applyProjectionForTest(state) { this.#applyNativeBookReadProjection(state, { passChanged: false }) }
        setUndoOfferForTest(offer) { this.#recentPageMarkUndoOffer = offer }
        setLastPageReadAppearanceForTest(value) { this.#lastPageReadAppearance = value }
        setDeferredNativeSlideStateReadyReasonForTest(value) { this.#deferredNativeSlideStateReadyReason = value }
        deferredTrackingStatusRefreshReasonForTest() { return this.#deferredTrackingStatusRefreshReason }
        ensureVisiblePageTrackingStateForTest(reason) { return this.#ensureVisiblePageTrackingState(reason) }
        syncPageTrackingButtonsForTest(reason) { return this.#syncPageTrackingButtons(reason) }
        markReadOwnerForTest(options) { return this.#markReadOwner(options) }
    }`

    const postedControlStates = []
    const scheduledAnimationFrames = []
    let nextAnimationFrameID = 1
    const sharedVisibleRange = { collapsed: false }
    const docWin = {
        __manabiVisiblePageLookupIndex: { idsByEntryID: new Map([['100', ['seg-1']]]) },
        __manabiVisibleSegmentCollectionGeneration: 0,
        getSelection: () => ({ isCollapsed: true }),
    }
    const doc = {
        nodeType: 9,
        URL: 'ebook://ebook/load/icloud/Books/test.epub#chapter1',
        location: { href: 'ebook://ebook/load/icloud/Books/test.epub#chapter1' },
        defaultView: docWin,
        body: {
            dataset: {
                mnbTrackingEnabled: 'true',
                mnbNativeSidecarContentFingerprint: 'fp-1',
            },
            style: {},
            getAttribute: () => null,
            setAttribute: () => {},
            removeAttribute: () => {},
        },
        manabiVisiblePageLookupIndex: { idsByEntryID: new Map([['100', ['seg-1']]]) },
        manabi_lastVisibleTrackingStatusHydrationSignature: 'sig-before',
        __manabiLastVisibleStatusHydrationRequestSignature: 'req-before',
        manabi_trackingModelVersion: 2,
    }
    const renderer = {
        scrolled: false,
        pageTurnPreviewActive: false,
        navigationInFlight: false,
        snapshotPeekActive: false,
        settledSlideMetricsSnapshot: { index: 0, page: 1, pages: 4 },
        getAttribute: () => null,
        getContents: () => [{ doc }],
    }
    const HTMLElement = class {}
    const context = vm.createContext({
        NativeSlidePaintGate,
        PageMarkAdvance,
        bookScopeKey,
        statusHydrationRadius,
        refreshCommittedVisibleMarkReadState,
        pageCommandHasFullPublication,
        PageActionReceipt,
        HTMLElement,
        Map,
        Set,
        Number,
        String,
        Array,
        Boolean,
        Promise,
        JSON,
        MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS: false,
        shouldInvalidateVisibleSegmentGeometryForReason: () => true,
        isDocumentLike: value => Boolean(value && value.body),
        getPrimaryRendererContent: () => ({ doc }),
        getCurrentRendererDocument: () => doc,
        applyBookReadingProjection: (_reader, state, apply) => apply(state),
        visibleRangeForNavigationHUDDocument: () => sharedVisibleRange,
        visiblePageSegmentCollectionOptions: (_mode, opts = {}) => ({ ...opts }),
        visibleTrackingSignatureForResult: (_doc, _res, extras) => extras.join('|'),
        performance: { now: () => 0 },
        performanceNowMs: () => 0,
        manabiTimelineMeasure: () => {},
        buildVisiblePageTrackingStates: (_doc, progress) => {
            const isRead = Array.isArray(progress?.readSegmentIdentifiers)
                && progress.readSegmentIdentifiers.includes('seg-1')
            return {
                states: [{ id: 'visible-screen', isRead, canUnmark: false }],
                diagnostics: { stateCount: 1, visibleSegmentCount: 1, totalSegmentCount: 1, clusterCount: 1 },
            }
        },
        normalizeArticleReadingProgress: p => ({
            readSegmentIdentifiers: Array.isArray(p?.readSegmentIdentifiers) ? [...p.readSegmentIdentifiers] : [],
            sentenceIdentifiersRead: Array.isArray(p?.sentenceIdentifiersRead) ? [...p.sentenceIdentifiersRead] : [],
            manualSupportRevision: p?.manualSupportRevision ?? null,
        }),
        stableEbookSegmentIdentityVersion: 1,
        nativeMarkReadCommandMessage: payload => payload,
        readerDocumentStartedAtMs: () => 1000,
        readerArticleProducerIsOptional: ({ producer = context.manabiArticleProducer } = {}) =>
            producer == null && typeof context.webkit?.messageHandlers?.readerArticleProducerReady?.postMessage !== 'function',
        readerArticleProducerOwnerIsCurrent: () => true,
        $: () => null,
        debounce: fn => { const wrapped = (...args) => fn(...args); wrapped.cancel = () => {}; return wrapped },
        NavigationHUD: class { refreshAuxiliaryLayout() {} },
        getComputedStyle: () => ({ backgroundColor: 'rgb(255, 255, 255)' }),
        presentNativeMarkReadPending() {},
        refreshNativeMarkReadBookStateForRecovery() {},
        createNativeMarkReadRequestCoordinator: () => ({ cancelAll() {} }),
        getNativeSlideControllerBridge: () => ({ postMessage() {} }),
        addEventListener() {},
        removeEventListener() {},
        applyStoredChromeInsets: () => {},
        cancelAnimationFrame: id => {
            const idx = scheduledAnimationFrames.findIndex(entry => entry.id === id)
            if (idx >= 0) scheduledAnimationFrames.splice(idx, 1)
        },
        requestAnimationFrame: cb => {
            const id = nextAnimationFrameID++
            scheduledAnimationFrames.push({ id, cb })
            return id
        },
        clearTimeout: () => {},
        setTimeout: () => 1,
        window: null,
        document: {
            body: {
                dataset: {},
                style: {},
                classList: { contains: () => false },
                getAttribute: () => null,
                setAttribute: () => {},
            },
            documentElement: { dataset: {}, style: {} },
            getElementById: () => null,
            querySelector: () => null,
        },
        webkit: {
            messageHandlers: {
                ebookNativeMarkReadState: {
                    postMessage: payload => postedControlStates.push(payload),
                },
                nativeLookupHitTargetsUpdated: { postMessage: () => {} },
            },
        },
        screen: { orientation: { addEventListener: () => {} } },
    })
    context.window = {
        webkit: context.webkit,
        location: { href: 'ebook://ebook/load/icloud/Books/test.epub' },
        top: { location: { href: 'ebook://ebook/load/icloud/Books/test.epub' } },
        visualViewport: { scale: 1, width: 390, height: 844 },
        addEventListener: () => {},
        removeEventListener: () => {},
    }
    context.globalThis = context
    const Reader = vm.runInContext(`(() => {\n${readerClass}\nreturn Reader;\n})()`, context)
    const reader = Object.create(Reader.prototype)
    // Initialize minimal instance fields needed for targeted method calls.
    const instance = new Reader()
    instance.view = { renderer }
    instance.navHUD = {
        rendererPageSnapshot: { index: 0, current: 1, total: 4 },
        refreshAuxiliaryLayout: () => {},
    }
    instance.visiblePageSegmentSnapshot = {
        generation: instance.visiblePageCollectionGeneration,
        doc,
        visibleRange: sharedVisibleRange,
        includeSegmentMetadata: true,
        includeClientRects: false,
        result: { visibleSegments: [] },
    }
    context.reader = instance
    const flushAnimationFrames = () => {
        while (scheduledAnimationFrames.length > 0) {
            const batch = scheduledAnimationFrames.splice(0)
            for (const entry of batch) entry.cb()
        }
    }
    return { reader: instance, doc, docWin, postedControlStates, flushAnimationFrames }
}

test('invalidating visible page segment snapshot clears stale manabiVisiblePageLookupIndex on doc and window', () => {
    const { reader, doc, docWin } = createReaderHarness()
    assert.ok(doc.manabiVisiblePageLookupIndex)
    assert.ok(docWin.__manabiVisiblePageLookupIndex)

    reader.invalidateVisibleForTest('renderer.relocate')

    assert.equal(doc.manabiVisiblePageLookupIndex, null)
    assert.equal(docWin.__manabiVisiblePageLookupIndex, null)
})

test('restoring snapshot peek preserves hydration signature only if trackingModelVersion did not advance mid-peek', () => {
    const { reader, doc } = createReaderHarness()

    // Case 1: Model version unchanged during peek -> signature restored.
    doc.manabi_trackingModelVersion = 5
    doc.manabi_lastVisibleTrackingStatusHydrationSignature = 'peek-page-sig'
    reader.restoreSnapshotPeekForTest({
        doc,
        body: doc.body,
        subPreviewMnb: null,
        subPreviewManabi: null,
        previousBodyNavHidden: false,
        previousBodyPrevNavHidden: false,
        savedHydrationSignature: 'live-page-sig',
        savedParentHydrationRequestSignature: 'live-req-sig',
        savedTrackingModelVersion: 5,
    })
    assert.equal(doc.manabi_lastVisibleTrackingStatusHydrationSignature, 'live-page-sig')
    assert.equal(doc.__manabiLastVisibleStatusHydrationRequestSignature, 'live-req-sig')

    // Case 2: Tracked-word update arrived mid-peek (model version bumped 5 -> 6) -> signature MUST stay null,
    // and schedules a tracking refresh when no deferred stateReady is already queued.
    doc.manabi_trackingModelVersion = 6
    doc.manabi_lastVisibleTrackingStatusHydrationSignature = null
    reader.restoreSnapshotPeekForTest({
        doc,
        body: doc.body,
        subPreviewMnb: null,
        subPreviewManabi: null,
        previousBodyNavHidden: false,
        previousBodyPrevNavHidden: false,
        savedHydrationSignature: 'stale-live-page-sig',
        savedParentHydrationRequestSignature: 'stale-live-req-sig',
        savedTrackingModelVersion: 5,
    })
    assert.equal(doc.manabi_lastVisibleTrackingStatusHydrationSignature, null)
    assert.equal(doc.__manabiLastVisibleStatusHydrationRequestSignature, null)
    assert.equal(
        reader.deferredTrackingStatusRefreshReasonForTest(),
        'tracking-model-advanced-during-peek'
    )

    // Case 3: Off-page tracked-word update queued deferred stateReady mid-peek ->
    // still refuses to restore stale pre-peek signature, without overriding deferred stateReady.
    const { reader: reader2, doc: doc2 } = createReaderHarness()
    doc2.manabi_trackingModelVersion = 6
    doc2.manabi_lastVisibleTrackingStatusHydrationSignature = null
    reader2.setDeferredNativeSlideStateReadyReasonForTest('trackedWordsUpdated')
    reader2.restoreSnapshotPeekForTest({
        doc: doc2,
        body: doc2.body,
        subPreviewMnb: null,
        subPreviewManabi: null,
        previousBodyNavHidden: false,
        previousBodyPrevNavHidden: false,
        savedHydrationSignature: 'stale-live-page-sig',
        savedParentHydrationRequestSignature: 'stale-live-req-sig',
        savedTrackingModelVersion: 5,
    })
    assert.equal(doc2.manabi_lastVisibleTrackingStatusHydrationSignature, null)
    assert.equal(doc2.__manabiLastVisibleStatusHydrationRequestSignature, null)
    assert.equal(reader2.deferredTrackingStatusRefreshReasonForTest(), null)

    // Case 4: Unrelated deferred stateReady (e.g. undo-appearance or progress-applied) MUST NOT suppress
    // tracking refresh when trackingModelVersion advanced during the peek.
    const { reader: reader3, doc: doc3 } = createReaderHarness()
    doc3.manabi_trackingModelVersion = 6
    doc3.manabi_lastVisibleTrackingStatusHydrationSignature = null
    reader3.setDeferredNativeSlideStateReadyReasonForTest('progress-applied')
    reader3.restoreSnapshotPeekForTest({
        doc: doc3,
        body: doc3.body,
        subPreviewMnb: null,
        subPreviewManabi: null,
        previousBodyNavHidden: false,
        previousBodyPrevNavHidden: false,
        savedHydrationSignature: 'stale-live-page-sig',
        savedParentHydrationRequestSignature: 'stale-live-req-sig',
        savedTrackingModelVersion: 5,
    })
    assert.equal(doc3.manabi_lastVisibleTrackingStatusHydrationSignature, null)
    assert.equal(
        reader3.deferredTrackingStatusRefreshReasonForTest(),
        'tracking-model-advanced-during-peek'
    )
})

test('EPUB committed Undo holds reconciling busy state instead of flashing read=true undo=false busy=false', async () => {
    const { reader, doc, postedControlStates, flushAnimationFrames } = createReaderHarness()
    let refreshCalls = 0
    const scope = { articleProgressID: 'book', articleEpochID: 'epoch-1', chapterKey: 'k', chapterEpochID: null }
    const runtime = {
        state: {
            ready: true,
            accountPresentation: '1:1',
            snapshotRevision: 2,
            noteManualReadSnapshot: () => true,
            refresh: () => { refreshCalls += 1; return true },
            state: { revision: 2, readSegmentIdentifiers: ['seg-1'], sentenceIdentifiersRead: ['sen-1'] },
        },
        captureScope: () => scope,
        isScopeCurrent: () => true,
        isEventCurrent: () => true,
    }
    reader.bookReadingRuntime = runtime
    reader.nativeMarkReadRequestCoordinator = {
        request: async () => ({
            success: true,
            stale: false,
            presentationAllowed: true,
            nativeResult: { stateSnapshotSequence: 3 },
            context: {
                payload: {
                    desiredState: 'unmarked',
                    stableIdentityVersion: 1,
                    segments: [{
                        stableSegmentID: 'seg-1',
                        jmdictEntryIds: [100],
                        jmnedictEntryIds: [],
                        searchString: '語',
                        displayText: '語',
                    }],
                    sentenceIdentifiers: ['sen-1'],
                },
            },
        }),
    }
    const offer = { stateSnapshotSequence: 2, manualSupportRevision: 'page-rev-1' }
    reader.setUndoOfferForTest(offer)
    reader.setLastPageReadAppearanceForTest({ doc, index: 0, page: 1, isRead: true, undoOffer: offer })
    reader.pageTrackingStates = [{ id: 'visible-screen', isRead: true, canUnmark: true }]
    reader.pageTrackingStatesGeneration = reader.visiblePageCollectionGeneration

    const owner = reader.markReadOwnerForTest({
        document: doc,
        requireVisibleGeneration: false,
        bookReadingScope: scope,
    })
    const unmarkPayload = {
        desiredState: 'unmarked',
        stableIdentityVersion: 1,
        segments: [{
            stableSegmentID: 'seg-1',
            jmdictEntryIds: [100],
            jmnedictEntryIds: [],
            searchString: '語',
            displayText: '語',
        }],
        sentenceIdentifiers: ['sen-1'],
    }
    const submitResult = await reader.submitPayloadForTest(unmarkPayload, {
        sectionID: 'ebook-page-unmark:visible-screen:0',
        owner,
        reason: 'native-unmark-read-committed',
        refreshCommittedVisibleState: true,
        producerOwner: { token: 'p1' },
    })
    assert.equal(submitResult.success, true)
    assert.equal(refreshCalls, 1, 'committed unmark must trigger full book state refresh')

    // Simulate #performPageReadAction's finally block firing before state.refresh() settles.
    reader.renderButtonsForTest('unmark-read-finished')
    const transient = postedControlStates.at(-1)
    assert.ok(transient)
    assert.equal(
        transient.isRead === true && transient.canUnmark === false && transient.isBusy === false,
        false,
        'must not flash read=true, canUnmark=false, isBusy=false while post-Unmark projection is in flight'
    )
    assert.equal(transient.isBusy, true)
    assert.equal(transient.canUnmark, true)

    // Once the fresh native projection lands, it still holds busy until the deferred
    // post-Unmark visible page sample completes, then settles cleanly to unread & idle.
    runtime.state.snapshotRevision = 3
    runtime.state.state = { revision: 3, scope, readSegmentIdentifiers: [], sentenceIdentifiersRead: [] }
    reader.applyProjectionForTest({
        revision: 3,
        scope,
        readSegmentIdentifiers: [],
        sentenceIdentifiersRead: [],
    })
    reader.renderButtonsForTest('unmark-read-finished')
    const duringDeferredSample = postedControlStates.at(-1)
    assert.equal(duringDeferredSample.isBusy, true)
    assert.equal(duringDeferredSample.canUnmark, true)

    flushAnimationFrames()
    await Promise.resolve()
    const settled = postedControlStates.at(-1)
    assert.equal(settled.isRead, false)
    assert.equal(settled.canUnmark, false)
    assert.equal(settled.isBusy, false)
})

test('EPUB committed Undo holds busy when state.refresh() delivers projection synchronously before deferred page sample', async () => {
    const { reader, doc, postedControlStates, flushAnimationFrames } = createReaderHarness()
    const scope = { articleProgressID: 'book', articleEpochID: 'epoch-1', chapterKey: 'k', chapterEpochID: null }
    const runtime = {
        state: {
            ready: true,
            accountPresentation: '1:1',
            snapshotRevision: 2,
            noteManualReadSnapshot: () => true,
            refresh: () => {
                // Synchronous delivery schedules a 2-rAF page sample without rebuilding pageTrackingStates yet.
                runtime.state.snapshotRevision = 3
                runtime.state.state = { revision: 3, scope, readSegmentIdentifiers: [], sentenceIdentifiersRead: [] }
                reader.applyProjectionForTest({
                    revision: 3,
                    scope,
                    readSegmentIdentifiers: [],
                    sentenceIdentifiersRead: [],
                })
                return true
            },
            state: { revision: 2, readSegmentIdentifiers: ['seg-1'], sentenceIdentifiersRead: ['sen-1'] },
        },
        captureScope: () => scope,
        isScopeCurrent: () => true,
        isEventCurrent: () => true,
    }
    reader.bookReadingRuntime = runtime
    reader.nativeMarkReadRequestCoordinator = {
        request: async () => ({
            success: true,
            stale: false,
            presentationAllowed: true,
            nativeResult: { stateSnapshotSequence: 3 },
            context: {
                payload: {
                    desiredState: 'unmarked',
                    stableIdentityVersion: 1,
                    segments: [{
                        stableSegmentID: 'seg-1',
                        jmdictEntryIds: [100],
                        jmnedictEntryIds: [],
                        searchString: '語',
                        displayText: '語',
                    }],
                    sentenceIdentifiers: ['sen-1'],
                },
            },
        }),
    }
    const offer = { stateSnapshotSequence: 2, manualSupportRevision: 'page-rev-1' }
    reader.setUndoOfferForTest(offer)
    reader.setLastPageReadAppearanceForTest({ doc, index: 0, page: 1, isRead: true, undoOffer: offer })
    reader.pageTrackingStates = [{ id: 'visible-screen', isRead: true, canUnmark: true }]
    reader.pageTrackingStatesGeneration = reader.visiblePageCollectionGeneration
    const owner = reader.markReadOwnerForTest({
        document: doc,
        requireVisibleGeneration: false,
        bookReadingScope: scope,
    })
    const unmarkPayload = {
        desiredState: 'unmarked',
        stableIdentityVersion: 1,
        segments: [{
            stableSegmentID: 'seg-1',
            jmdictEntryIds: [100],
            jmnedictEntryIds: [],
            searchString: '語',
            displayText: '語',
        }],
        sentenceIdentifiers: ['sen-1'],
    }
    const submitResult = await reader.submitPayloadForTest(unmarkPayload, {
        sectionID: 'ebook-page-unmark:visible-screen:0',
        owner,
        reason: 'native-unmark-read-committed',
        refreshCommittedVisibleState: true,
        producerOwner: { token: 'p1' },
    })
    assert.equal(submitResult.success, true)

    // Before the 2-rAF sample completes, must NOT flash stale read=true, canUnmark=false, isBusy=false.
    reader.renderButtonsForTest('unmark-read-finished')
    const beforeSample = postedControlStates.at(-1)
    assert.equal(beforeSample.isBusy, true)
    assert.equal(beforeSample.canUnmark, true)

    // Once the scheduled page sample runs, settles cleanly to unread & idle.
    flushAnimationFrames()
    await Promise.resolve()
    const finalState = postedControlStates.at(-1)
    assert.equal(finalState.isRead, false)
    assert.equal(finalState.canUnmark, false)
    assert.equal(finalState.isBusy, false)
})

test('EPUB Undo does not strand isBusy when chapter projection revision already reached snapshot sequence', async () => {
    const { reader, doc, postedControlStates } = createReaderHarness()
    reader.view.renderer.getContents = () => [{ doc, index: 0 }]
    reader.pageTrackingStates = [{ id: 'visible-screen', isRead: false, canUnmark: false }]
    reader.pageTrackingStatesGeneration = reader.visiblePageCollectionGeneration
    const scope = { chapterIndex: 0, passID: 'pass-1' }
    let refreshCalls = 0
    const runtime = {
        state: {
            ready: true,
            accountPresentation: 'acct-1',
            scope,
            snapshotRevision: 5,
            noteManualReadSnapshot: () => false,
            refresh: () => { refreshCalls += 1; return true },
            state: { revision: 5, readSegmentIdentifiers: [], sentenceIdentifiersRead: [] },
        },
        isScopeCurrent: () => true,
    }
    reader.bookReadingRuntime = runtime
    reader.nativeMarkReadRequestCoordinator = {
        request: async () => ({
            success: true,
            stale: false,
            presentationAllowed: true,
            nativeResult: { stateSnapshotSequence: 3 },
            context: {
                payload: {
                    desiredState: 'unmarked',
                    stableIdentityVersion: 1,
                    segments: [{
                        stableSegmentID: 'seg-1',
                        jmdictEntryIds: [100],
                        jmnedictEntryIds: [],
                        searchString: '語',
                        displayText: '語',
                    }],
                    sentenceIdentifiers: ['sen-1'],
                },
            },
        }),
    }
    const owner = reader.markReadOwnerForTest({
        document: doc,
        requireVisibleGeneration: false,
        bookReadingScope: scope,
    })
    const unmarkPayload = {
        desiredState: 'unmarked',
        stableIdentityVersion: 1,
        segments: [{
            stableSegmentID: 'seg-1',
            jmdictEntryIds: [100],
            jmnedictEntryIds: [],
            searchString: '語',
            displayText: '語',
        }],
        sentenceIdentifiers: ['sen-1'],
    }
    const submitResult = await reader.submitPayloadForTest(unmarkPayload, {
        sectionID: 'ebook-page-unmark:visible-screen:0',
        owner,
        reason: 'native-unmark-read-committed',
        refreshCommittedVisibleState: true,
        producerOwner: { token: 'p1' },
    })
    assert.equal(submitResult.success, true)
    assert.equal(refreshCalls, 0)

    reader.renderButtonsForTest('unmark-read-already-projected')
    const finalState = postedControlStates.at(-1)
    assert.equal(finalState.isRead, false)
    assert.equal(finalState.canUnmark, false)
    assert.equal(finalState.isBusy, false)
})

test('EPUB Undo holds busy when chapter projection arrived before reply but deferred page sample has not run yet', async () => {
    const { reader, doc, postedControlStates, flushAnimationFrames } = createReaderHarness()
    reader.view.renderer.getContents = () => [{ doc, index: 0 }]
    const offer = { stateSnapshotSequence: 2, manualSupportRevision: 'page-rev-1' }
    reader.setUndoOfferForTest(offer)
    reader.setLastPageReadAppearanceForTest({ doc, index: 0, page: 1, isRead: true, undoOffer: offer })
    // Projection arrived ahead of the reply and invalidated pageTrackingStatesGeneration,
    // leaving stale read=true pageTrackingStates until the 2-rAF sample runs.
    reader.articleReadingProgress = { readSegmentIdentifiers: [], sentenceIdentifiersRead: [] }
    reader.pageTrackingStates = [{ id: 'visible-screen', isRead: true, canUnmark: true }]
    reader.pageTrackingStatesGeneration = -1
    const scope = { chapterIndex: 0, passID: 'pass-1' }
    const runtime = {
        state: {
            ready: true,
            accountPresentation: 'acct-1',
            scope,
            snapshotRevision: 5,
            noteManualReadSnapshot: seq => seq >= 5,
            refresh: () => true,
            state: { revision: 5, readSegmentIdentifiers: [], sentenceIdentifiersRead: [] },
        },
        captureScope: () => scope,
        isScopeCurrent: () => true,
        isEventCurrent: () => true,
    }
    reader.bookReadingRuntime = runtime
    reader.nativeMarkReadRequestCoordinator = {
        request: async () => ({
            success: true,
            stale: false,
            presentationAllowed: true,
            nativeResult: { stateSnapshotSequence: 3 },
            context: {
                payload: {
                    desiredState: 'unmarked',
                    stableIdentityVersion: 1,
                    segments: [{
                        stableSegmentID: 'seg-1',
                        jmdictEntryIds: [100],
                        jmnedictEntryIds: [],
                        searchString: '語',
                        displayText: '語',
                    }],
                    sentenceIdentifiers: ['sen-1'],
                },
            },
        }),
    }
    const owner = reader.markReadOwnerForTest({
        document: doc,
        requireVisibleGeneration: false,
        bookReadingScope: scope,
    })
    const unmarkPayload = {
        desiredState: 'unmarked',
        stableIdentityVersion: 1,
        segments: [{
            stableSegmentID: 'seg-1',
            jmdictEntryIds: [100],
            jmnedictEntryIds: [],
            searchString: '語',
            displayText: '語',
        }],
        sentenceIdentifiers: ['sen-1'],
    }
    const submitResult = await reader.submitPayloadForTest(unmarkPayload, {
        sectionID: 'ebook-page-unmark:visible-screen:0',
        owner,
        reason: 'native-unmark-read-committed',
        refreshCommittedVisibleState: true,
        producerOwner: { token: 'p1' },
    })
    assert.equal(submitResult.success, true)

    reader.renderButtonsForTest('unmark-read-finished')
    const duringSample = postedControlStates.at(-1)
    assert.equal(duringSample.isBusy, true)
    assert.equal(duringSample.canUnmark, true)

    flushAnimationFrames()
    await Promise.resolve()
    const finalState = postedControlStates.at(-1)
    assert.equal(finalState.isRead, false)
    assert.equal(finalState.canUnmark, false)
    assert.equal(finalState.isBusy, false)
})

test('EPUB committed Undo resists premature clearing by pre-projection visible-status button syncs', async () => {
    const { reader, doc, postedControlStates, flushAnimationFrames } = createReaderHarness()
    const scope = { articleProgressID: 'book', articleEpochID: 'epoch-1', chapterKey: 'k', chapterEpochID: null }
    const runtime = {
        state: {
            ready: true,
            accountPresentation: '1:1',
            snapshotRevision: 2,
            noteManualReadSnapshot: () => true,
            refresh: () => true,
            state: { revision: 2, readSegmentIdentifiers: ['seg-1'], sentenceIdentifiersRead: ['sen-1'] },
        },
        captureScope: () => scope,
        isScopeCurrent: () => true,
        isEventCurrent: () => true,
    }
    reader.bookReadingRuntime = runtime
    reader.articleReadingProgress = { readSegmentIdentifiers: ['seg-1'], sentenceIdentifiersRead: ['sen-1'] }
    reader.nativeMarkReadRequestCoordinator = {
        request: async () => ({
            success: true,
            stale: false,
            presentationAllowed: true,
            nativeResult: { stateSnapshotSequence: 3 },
            context: {
                payload: {
                    desiredState: 'unmarked',
                    stableIdentityVersion: 1,
                    segments: [{
                        stableSegmentID: 'seg-1',
                        jmdictEntryIds: [100],
                        jmnedictEntryIds: [],
                        searchString: '語',
                        displayText: '語',
                    }],
                    sentenceIdentifiers: ['sen-1'],
                },
            },
        }),
    }
    const offer = { stateSnapshotSequence: 2, manualSupportRevision: 'page-rev-1' }
    reader.setUndoOfferForTest(offer)
    reader.setLastPageReadAppearanceForTest({ doc, index: 0, page: 1, isRead: true, undoOffer: offer })
    reader.pageTrackingStates = [{ id: 'visible-screen', isRead: true, canUnmark: true }]
    reader.pageTrackingStatesGeneration = reader.visiblePageCollectionGeneration

    const owner = reader.markReadOwnerForTest({
        document: doc,
        requireVisibleGeneration: true,
        bookReadingScope: scope,
    })
    await reader.submitPayloadForTest({
        desiredState: 'unmarked',
        stableIdentityVersion: 1,
        segments: [{
            stableSegmentID: 'seg-1',
            jmdictEntryIds: [100],
            jmnedictEntryIds: [],
            searchString: '語',
            displayText: '語',
        }],
        sentenceIdentifiers: ['sen-1'],
    }, {
        sectionID: 'ebook-page-unmark:visible-screen:0',
        owner,
        reason: 'native-unmark-read-committed',
        refreshCommittedVisibleState: true,
        producerOwner: { token: 'p1' },
    })

    // Immediate native tracked-word refresh fires #syncPageTrackingButtons and #ensureVisiblePageTrackingState
    // BEFORE snapshotRevision advances from 2 to 3. Neither may clear the pending unmark projection or
    // sample stale pre-Unmark articleReadingProgress (which still has seg-1 marked read without an undo offer).
    await reader.syncPageTrackingButtonsForTest('visible-status:tracked-words-updated')
    const ensuredBeforeProjection = await reader.ensureVisiblePageTrackingStateForTest('native-demand')
    assert.equal(ensuredBeforeProjection, null)
    const afterPrematureSync = postedControlStates.at(-1)
    assert.equal(afterPrematureSync.isBusy, true, 'must stay busy until snapshotRevision >= 3 arrives')
    assert.equal(afterPrematureSync.canUnmark, true, 'must retain undo appearance until post-Unmark projection')

    // Now the post-Unmark projection (revision 3) arrives and its deferred sample runs.
    runtime.state.snapshotRevision = 3
    runtime.state.state = { revision: 3, scope, readSegmentIdentifiers: [], sentenceIdentifiersRead: [] }
    reader.applyProjectionForTest({
        revision: 3,
        scope,
        readSegmentIdentifiers: [],
        sentenceIdentifiersRead: [],
    })
    flushAnimationFrames()
    await Promise.resolve()
    const settled = postedControlStates.at(-1)
    assert.equal(settled.isRead, false)
    assert.equal(settled.canUnmark, false)
    assert.equal(settled.isBusy, false)
})
