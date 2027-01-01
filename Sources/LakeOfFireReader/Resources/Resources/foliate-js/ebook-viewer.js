import { createReaderProgressScrubController } from './reader-progress-scrub.js'
import { readerDocumentStartedAtMs } from './reader-document-clock.js'
import { committedNativeEbookSection, makeNativeEbookSource, nativeEbookRequest, normalizeEbookPackageSessionID } from './ebook-native-source-request.js'
import { installEbookViewerInitialization } from './ebook-viewer-initialization.js'
import { createVisibleStatusHydrator, statusHydrationRadius } from './ebook-visible-status-hydration.js'
import { NativeSlidePaintGate } from './ebook-slide-paint.js'
import './view.js'
import { normalizeBookWritingDirection } from './paginator-writing-direction.js'
import { installBookReadingRuntime } from './book-reading-runtime.js'
import { bookScopeKey } from './book-reading-state.js'
import { PageMarkUndoOffer } from './ebook-page-undo.js'
import { applyBookReadingProjection } from './book-reading-projection.js'
import { NavigationHUD, historyPageAnchor } from './ebook-viewer-nav.js'
import { processedSectionURLForHref } from './ebook-direct-section.js'
import { visibleMarkReadSidecarSelection, visibleMarkReadSegmentIsRead } from './ebook-visible-mark-read-selection.js'
import { forwardCustomReaderFontStyleToDocuments } from './ebook-font-forwarding.js'
import { ebookProgressFractionForRelocate, isForwardEbookPageTurn } from './ebook-reading-progress.js'
import {
    captureKOSyncLocation,
    navigateKOSyncLocation,
} from './kosync-location-bridge.js'
import {
    createNativeMarkReadRequestCoordinator,
    presentNativeMarkReadPending,
    nativeMarkReadCommandMessage,
    refreshNativeMarkReadBookStateForRecovery,
    refreshCommittedVisibleMarkReadState,
    PageActionReceipt,
    captureVisibleMarkReadNavigation,
} from './native-mark-read-request.js'
import { PageMarkAdvance } from './ebook-page-mark-advance.js'
import {
    ebookSegmentIdentity,
    ebookSegmentIdentifierAliases,
    stableEbookSegmentIdentityVersion,
} from './ebook-segment-identity.js'
import {
    stableSegmentID,
    manabiSegmentSidecarParserVersion,
    manabiCanParseCompactSegmentSidecar,
    manabiSidecarTableValue,
    manabiSidecarTableArray,
    manabiExpandSegmentIDToken,
    manabiExpandCompactSegmentMetadata,
    manabiCompactSegmentMetadataTables,
    manabiSegmentMetadataAliases,
    ManabiLazySegmentMetadataMap,
    ManabiLazySegmentScopeMap,
    manabiSegmentMetadataSidecarSnapshot,
    manabiSidecarNumberArray,
} from './ebook-segment-sidecar-runtime.js'
import {
    ebookDocumentFrameIdentity,
    nativeLookupFramePublicationTransition,
    shouldPublishForDocumentFrame,
} from './ebook-document-frame-identity.js'
import {
    PAGE_TURN_MOVEMENT_DISPOSITION,
    nativeEBookSlideBridge,
    observedPageTurnMovementDisposition,
    pageTurnMovementDisposition,
} from './page-turn-coordination.js'
import {
    confirmedPageTurnProgressDecision,
    shouldRequestConfirmedPageTurnProgress,
} from './confirmed-page-turn-progress.js'
import { beginNavigationIntent } from './navigation-intent.js'
import { beginOwnedElementOperation, finishOwnedElementOperation } from './owned-element-operation.js'
import { createOwnedAsyncCache } from './owned-async-cache.js'
import {
    captureReaderArticleProducerOwner,
    carryReaderArticleProducerOwner,
    observeReaderArticleProducerReadiness,
    readerArticleProducerIsOptional,
    readerArticleProducerOwnerIsCurrent,
} from './reader-producer-evidence.js'
import { resetReaderTransientState } from './reader-transient-state.js'
import {
    extendLookupPaginationSuppression,
    isLookupPresented,
    setLookupPresentationState,
} from './lookup-interaction-state.js'
import { bindSideNavPagination } from './side-nav-pagination.js'
import {
    activeRendererContentsForLookup,
    getCurrentRendererDocument,
    getPrimaryRendererContent,
    getPrimaryRendererContentIndex,
    hasSingleMediaWithoutText,
} from './renderer-content.js'
import {
    advanceCurrentRendererSection,
    rendererNavigationAccepted,
    rendererNavigationInFlight,
} from './renderer-navigation.js'
import {
    LatestRestoreTransactionCoordinator,
    PendingInitialRestoreMailbox,
    isRestoreTransactionSupersededError,
    makeSyntheticRestoreLocator,
    makeRestoreTransactionSupersededError,
    parseSyntheticRestoreLocator,
    coerceRestoreFraction,
    resolveRestoreLocator,
    fractionRestoreLocationSatisfied,
    runLocatorWithFractionFallback,
    runAcceptedRestoreNavigation,
    commitAfterMatchingRestoreTransactionsSettle,
} from './ebook-restore-coordination.js'
import {
    Overlayer
} from '../foliate-js/overlayer.js'

// Required for EPUB page clipping after iframe/chrome layout settles.
const MANABI_DISABLE_INITIAL_PAGINATOR_SETTLE = false;
const MANABI_ENABLE_DID_DISPLAY_POST_FRAME_SETTLE = false;
const MANABI_DISABLE_NAV_HIDDEN_LAYOUT_CLASSES = false;
const MANABI_DISABLE_DYNAMIC_CHROME_INSETS = true;
const MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS = false;

const manabiReaderSegmentSelector = 'm-m';
const manabiReaderSurfaceSelector = 'm-t';
const manabiReaderSentenceSelector = 'm-s';
const manabiBlankNavigationMoveThreshold = 12;
const manabiSyntheticTouchMouseDistanceThreshold = 24;
const lastPositionRestoreCoordinator = new LatestRestoreTransactionCoordinator();

// These messages are posted by the viewer window, including taps forwarded
// from a content iframe. Keep that physical posting Document's immutable clock;
// a retired callback must never borrow a replacement WindowProxy's identity.
const touchPostingDocument = window.document
const touchPostingDocumentStartedAtMs = readerDocumentStartedAtMs(window)
const postViewerTouchStart = payload => {
    if (window.document !== touchPostingDocument) return
    const documentStartedAtMs = touchPostingDocumentStartedAtMs ?? readerDocumentStartedAtMs(window)
    window.webkit?.messageHandlers?.touchstartCallbackHandler?.postMessage?.({
        ...payload,
        documentStartedAtMs,
    })
}

const resetRestoreTransactionGlobals = ({ clearHandled = false } = {}) => {
    globalThis.__manabiRequestedRestoreFraction = null;
    globalThis.__manabiRestoreInProgress = false;
    globalThis.__manabiSuppressNextRestoreRelocateSave = false;
    globalThis.__manabiRequireUserInputBeforePositionSave = false;
    if (clearHandled) {
        globalThis.__manabiInitialRestoreHandled = null;
    }
};
const manabiEventScreenPoint = event => {
    const point = event?.changedTouches?.[0] ?? event?.touches?.[0] ?? event;
    if (!point) return null;
    return {
        x: point.screenX ?? point.clientX ?? null,
        y: point.screenY ?? point.clientY ?? null,
    };
};

const manabiMaxExampleSentenceCodePointCount = 7000;
const manabiHighSurrogateMinimum = 0xD800;
const manabiHighSurrogateMaximum = 0xDBFF;
const manabiLowSurrogateMinimum = 0xDC00;
const manabiLowSurrogateMaximum = 0xDFFF;
const manabiAmpersandCodeUnit = 0x26;
const manabiApostropheCodeUnit = 0x27;
const manabiQuotationMarkCodeUnit = 0x22;
const manabiLessThanCodeUnit = 0x3C;
const manabiGreaterThanCodeUnit = 0x3E;

const manabiEscapedExampleSentenceHTML = (text) => {
    const escapedParts = [];
    let chunkStart = 0;
    let index = 0;
    let codePointCount = 0;
    while (index < text.length && codePointCount < manabiMaxExampleSentenceCodePointCount) {
        const codeUnit = text.charCodeAt(index);
        let replacement = null;
        switch (codeUnit) {
        case manabiAmpersandCodeUnit:
            replacement = '&amp;';
            break;
        case manabiLessThanCodeUnit:
            replacement = '&lt;';
            break;
        case manabiGreaterThanCodeUnit:
            replacement = '&gt;';
            break;
        case manabiQuotationMarkCodeUnit:
            replacement = '&quot;';
            break;
        case manabiApostropheCodeUnit:
            replacement = '&#39;';
            break;
        default:
            break;
        }
        if (replacement !== null) {
            if (chunkStart < index) {
                escapedParts.push(text.slice(chunkStart, index));
            }
            escapedParts.push(replacement);
            chunkStart = index + 1;
        }
        let codeUnitLength = 1;
        if (
            codeUnit >= manabiHighSurrogateMinimum
            && codeUnit <= manabiHighSurrogateMaximum
            && index + 1 < text.length
        ) {
            const nextCodeUnit = text.charCodeAt(index + 1);
            if (nextCodeUnit >= manabiLowSurrogateMinimum && nextCodeUnit <= manabiLowSurrogateMaximum) {
                codeUnitLength = 2;
            }
        }
        index += codeUnitLength;
        codePointCount += 1;
    }
    if (escapedParts.length === 0) {
        return index === text.length ? text : text.slice(0, index);
    }
    if (chunkStart < index) {
        escapedParts.push(text.slice(chunkStart, index));
    }
    return escapedParts.join('');
};

// The current compact schema derives examples from sidecar tuples on demand. This avoids
// serializing the same sentence facts twice and keeps sentence HTML assembly off the initial
// render path.
const manabiResolveSelectedIdentity = (selectedLexicon, selectedEntryID, jmdictEntryIDs, jmnedictEntryIDs) => {
    const validID = Number.isSafeInteger(selectedEntryID) && selectedEntryID > 0 ? selectedEntryID : null;
    if (selectedLexicon === 'jmdict' && validID !== null && jmdictEntryIDs.includes(validID)) {
        return { selectedLexicon: 'jmdict', selectedEntryID: validID };
    }
    if (selectedLexicon === 'jmnedict' && validID !== null && jmnedictEntryIDs.includes(validID)) {
        return { selectedLexicon: 'jmnedict', selectedEntryID: validID };
    }
    return { selectedLexicon: null, selectedEntryID: null };
};

const manabiSentenceArchiveEntryFromSidecarSegments = (sentenceID, segments) => {
    if (Array.isArray(sentenceID)) {
        segments = sentenceID;
        sentenceID = segments[0]?.sentenceID ?? null;
    }
    let text = '';
    const sentenceJMDictIDs = [];
    const sentenceJMDictIDSet = new Set();
    const vocabularyCandidateGroups = [];
    const archiveSegments = [];
    for (const segment of segments) {
        if (!segment) continue;
        const primarySearchString = segment.s || segment.ns || '';
        const displayText = segment.x || primarySearchString;
        const scopeText = segment.scopeText ?? displayText;
        text += scopeText;
        const jmdictEntryIDs = manabiSidecarNumberArray(segment.j);
        const jmnedictEntryIDs = manabiSidecarNumberArray(segment.n);
        const semanticSelection = manabiResolveSelectedIdentity(
            segment.selectedLexicon,
            segment.selectedEntryID,
            jmdictEntryIDs,
            jmnedictEntryIDs
        );
        const primaryEntryID = semanticSelection.selectedLexicon === 'jmdict'
            ? semanticSelection.selectedEntryID
            : segment?.requiresCommittedDictionarySelection === true
                ? null
                : semanticSelection.selectedLexicon === 'jmnedict'
                    ? null
                    : jmdictEntryIDs[0];
        if (Number.isSafeInteger(primaryEntryID) && !sentenceJMDictIDSet.has(primaryEntryID)) {
            sentenceJMDictIDSet.add(primaryEntryID);
            sentenceJMDictIDs.push(primaryEntryID);
        }
        if (semanticSelection.selectedLexicon === 'jmdict' && semanticSelection.selectedEntryID !== null) {
            vocabularyCandidateGroups.push({
                jmdictEntryIds: [semanticSelection.selectedEntryID],
                jmnedictEntryIds: [],
            });
        } else if (semanticSelection.selectedLexicon === 'jmnedict' && semanticSelection.selectedEntryID !== null) {
            vocabularyCandidateGroups.push({
                jmdictEntryIds: [],
                jmnedictEntryIds: [semanticSelection.selectedEntryID],
            });
        } else if (segment?.requiresCommittedDictionarySelection !== true
            && (jmdictEntryIDs.length > 0 || jmnedictEntryIDs.length > 0)) {
            vocabularyCandidateGroups.push({
                jmdictEntryIds: jmdictEntryIDs,
                jmnedictEntryIds: jmnedictEntryIDs,
            });
        }
        const stableSegmentID = typeof segment.sid === 'string' && segment.sid.length > 0
            ? segment.sid
            : null;
        if (stableSegmentID) {
            archiveSegments.push({
                jmdictEntryIds: jmdictEntryIDs,
                jmnedictEntryIds: jmnedictEntryIDs,
                selectedEntryID: semanticSelection.selectedEntryID,
                selectedLexicon: semanticSelection.selectedLexicon,
                searchString: primarySearchString,
                displayText,
                scopeText,
                runtimeElementID: typeof segment.i === 'string' && segment.i.length > 0 ? segment.i : null,
                stableSegmentID,
                segmentIdentifier: stableSegmentID,
                sentenceIdentifier: sentenceID ?? segment.sentenceID ?? null,
            });
        }
    }

    const sentenceHTML = manabiEscapedExampleSentenceHTML(text);
    for (const segment of archiveSegments) {
        segment.exampleSentence = sentenceHTML;
        segment.exampleSentenceJMDictIDs = sentenceJMDictIDs;
    }
    return {
        text,
        sentenceHTML,
        sentenceJMDictIDs,
        vocabularyCandidateGroups,
        segments: archiveSegments,
    };
};

class ManabiLazySentenceArchiveMap extends Map {
    constructor(segmentIDsBySentenceID, byID) {
        super();
        this.segmentIDsBySentenceID = segmentIDsBySentenceID;
        this.byID = byID;
    }

    get size() {
        return this.segmentIDsBySentenceID?.size ?? super.size;
    }

    has(sentenceID) {
        return super.has(sentenceID) || (this.segmentIDsBySentenceID?.has(sentenceID) === true);
    }

    get(sentenceID) {
        const cachedEntry = super.get(sentenceID);
        if (cachedEntry !== undefined) return cachedEntry;
        const sentenceSegmentIDs = this.segmentIDsBySentenceID?.get(sentenceID);
        if (!Array.isArray(sentenceSegmentIDs) || sentenceSegmentIDs.length === 0) return undefined;
        const sentenceSegments = sentenceSegmentIDs
            .map(segmentID => this.byID.get(segmentID) ?? null)
            .filter(Boolean);
        if (sentenceSegments.length === 0) return undefined;
        const entry = manabiSentenceArchiveEntryFromSidecarSegments(sentenceID, sentenceSegments);
        super.set(sentenceID, entry);
        return entry;
    }

    *keys() {
        if (this.segmentIDsBySentenceID) {
            yield* this.segmentIDsBySentenceID.keys();
            return;
        }
        yield* super.keys();
    }

    *entries() {
        for (const sentenceID of this.keys()) {
            const entry = this.get(sentenceID);
            if (entry !== undefined) {
                yield [sentenceID, entry];
            }
        }
    }

    *values() {
        for (const [, entry] of this.entries()) {
            yield entry;
        }
    }

    [Symbol.iterator]() {
        return this.entries();
    }

    forEach(callback, thisArg) {
        if (typeof callback !== 'function') {
            throw new TypeError('Expected a callback function');
        }
        for (const [sentenceID, entry] of this.entries()) {
            Reflect.apply(callback, thisArg, [entry, sentenceID, this]);
        }
    }
}

const directSegmentMetadataBootstrap = (doc) => {
    if (!doc) return emptySegmentMetadataBootstrap();
    const { sidecars, sidecarTexts, sidecarPayloads = [], sidecarSignature } = manabiSegmentMetadataSidecarSnapshot(doc);
    const cachedByID = doc.__manabiFoliateSegmentMetadataByID;
    if (
        doc.__manabiFoliateSegmentMetadataParserVersion === manabiSegmentSidecarParserVersion
        && doc.__manabiFoliateSegmentMetadataSignature === sidecarSignature
        && cachedByID instanceof Map
    ) {
        return {
            byID: cachedByID,
            idsByEntryID: doc.__manabiFoliateSegmentIDsByEntryID || new Map(),
            hasEntryIDs: doc.__manabiFoliateSegmentMetadataHasEntryIDs === true,
            segmentIDsBySentenceID: doc.__manabiFoliateSegmentIDsBySentenceID || new Map(),
            segmentIDsByParagraphID: doc.__manabiFoliateSegmentIDsByParagraphID || new Map(),
            segments: doc.__manabiFoliateSegmentMetadataSegments || [],
            aggregates: null,
            sentenceArchive: doc.__manabiFoliateSidecarSentenceArchive || new Map(),
        };
    }
    const idsByEntryID = new Map();
    const segments = [];
    let payload = sidecarPayloads[0] ?? null;
    if (!payload && sidecarTexts[0]) {
        try {
            payload = JSON.parse(sidecarTexts[0]);
        } catch (_error) {}
    }
    const byID = new ManabiLazySegmentMetadataMap(payload);
    const segmentIDsBySentenceID = new ManabiLazySegmentScopeMap(
        byID.compactSegments,
        byID.tables?.sid ?? [],
        9
    );
    const segmentIDsByParagraphID = new ManabiLazySegmentScopeMap(
        byID.compactSegments,
        byID.tables?.pid ?? [],
        10
    );
    const tableHasEntryIDs = (table) => table?.some?.(entryIDs => entryIDs?.some?.(Number.isFinite) === true) === true;
    const hasEntryIDs = tableHasEntryIDs(byID.tables?.j) || tableHasEntryIDs(byID.tables?.n);
    const sentenceArchive = new ManabiLazySentenceArchiveMap(segmentIDsBySentenceID, byID);
    doc.__manabiFoliateSegmentMetadataParserVersion = manabiSegmentSidecarParserVersion;
    doc.__manabiFoliateSegmentMetadataSignature = sidecarSignature;
    doc.__manabiFoliateSegmentMetadataByID = byID;
    doc.__manabiFoliateSegmentIDsByEntryID = idsByEntryID;
    doc.__manabiFoliateSegmentMetadataHasEntryIDs = hasEntryIDs;
    doc.__manabiFoliateSegmentIDsBySentenceID = segmentIDsBySentenceID;
    doc.__manabiFoliateSegmentIDsByParagraphID = segmentIDsByParagraphID;
    doc.__manabiFoliateSegmentMetadataSegments = segments;
    doc.__manabiFoliateSidecarSentenceArchive = sentenceArchive;
    // manabi_reader.js owns the general reader cache, but processed EPUB documents are
    // immutable and use this compact bootstrap first. Publish the same lazy structures under
    // that cache contract so a later lookup cannot eagerly expand the entire sidecar again.
    doc.manabiSegmentMetadataParserVersion = manabiSegmentSidecarParserVersion;
    doc.manabiSegmentMetadataByID = byID;
    doc.manabiSegmentIDsByEntryID = idsByEntryID;
    doc.manabiSegmentIDsBySentenceID = segmentIDsBySentenceID;
    doc.manabiSegmentIDsByParagraphID = segmentIDsByParagraphID;
    doc.manabiSegmentMetadataSegments = segments;
    doc.manabiSegmentMetadataAggregates = null;
    doc.manabiSidecarSentenceArchive = sentenceArchive;
    doc.manabiSegmentMetadataSidecars = sidecars;
    doc.manabiSegmentMetadataSidecarTexts = sidecarTexts;
    doc.manabiSegmentMetadataSidecarSignature = sidecarSignature;
    doc.manabiSegmentMetadataCacheGeneration = doc.manabiSegmentMetadataGeneration || 0;
    return {
        byID,
        idsByEntryID,
        hasEntryIDs,
        segmentIDsBySentenceID,
        segmentIDsByParagraphID,
        segments,
        aggregates: null,
        sentenceArchive,
    };
};

const MANABI_TEMP_DISABLE_EBOOK_NATIVE_LOOKUP_HIT_TARGETS = false;
globalThis.__manabiEbookNativeLookupHitTargetsDisabled = MANABI_TEMP_DISABLE_EBOOK_NATIVE_LOOKUP_HIT_TARGETS;

const enableInitialRestoreRenderReadyGate = (reason, payload = {}) => {
    globalThis.__manabiInitialRestoreRenderReadyGate = {
        active: true,
        reason,
        restoreKind: payload.restoreKind ?? null,
        requestedFraction: payload.requestedFraction ?? null,
        cfiLength: payload.cfiLength ?? null,
        startedAtMs: Date.now(),
    };
};

const clearInitialRestoreRenderReadyGate = (_reason) => {
    if (globalThis.__manabiInitialRestoreRenderReadyGate?.active !== true) {
        return false;
    }
    globalThis.__manabiInitialRestoreRenderReadyGate = null;
    return true;
};

const markReaderRenderReady = (reason = 'unspecified') => {
    if (globalThis.__manabiInitialRestoreRenderReadyGate?.active === true) {
        const reasonString = String(reason ?? '');
        const allowedByRestore =
            reasonString.startsWith('initialDisplay.restoreSatisfied')
            || reasonString.startsWith('loadEBook.initialRestoreHandled')
            || reasonString.startsWith('initialDisplay.visible-content')
            || reasonString.startsWith('loadLastPosition.initialRestoreAlreadyHandled')
            || reasonString.startsWith('loadLastPosition.syntheticNavigationSettled')
            || reasonString.startsWith('loadLastPosition.done')
        if (!allowedByRestore) {
            return;
        }
        globalThis.__manabiInitialRestoreRenderReadyGate = null;
    }
    const html = document.documentElement;
    const body = document.body;
    if (html?.dataset) {
        html.dataset.mnbReaderRenderReady = '1';
    }
    if (body?.dataset) {
        body.dataset.mnbReaderRenderReady = '1';
    }
    globalThis.__manabiPostReaderDocStateEvent?.(`renderReady.${reason}`);
    globalThis.reader?.notifyNativeSlideStateReady?.(`renderReady.${reason}`);
};

const finishInitialRestoreRenderReadyGateWithTerminalResult = (reason = 'initialRestore.terminalResult') => {
    clearInitialRestoreRenderReadyGate(reason);
    markReaderRenderReady(reason);
};

const nextEbookLoadRequestID = (prefix) => {
    globalThis.__manabiEBookLoadRequestSeq = (globalThis.__manabiEBookLoadRequestSeq ?? 0) + 1;
    return `${prefix}-${globalThis.__manabiEBookLoadRequestSeq}`;
};

const ignoredWindowErrorMessages = new Set([
    'ResizeObserver loop completed with undelivered notifications.',
]);

const shouldIgnoreWindowError = message => ignoredWindowErrorMessages.has(String(message ?? ''));

window.onerror = function(msg, source, lineno, colno, error) {
    if (shouldIgnoreWindowError(msg)) return true;
    window.webkit?.messageHandlers?.readerOnError?.postMessage?.({
        message: msg,
        source: source,
        lineno: lineno,
        colno: colno,
        error: String(error),
        documentStartedAtMs: readerDocumentStartedAtMs(),
    });
};

window.onunhandledrejection = function(event) {
    window.webkit?.messageHandlers?.readerOnError?.postMessage?.({
        message: event.reason?.message ?? "Unhandled rejection",
        source: window.location.href,
        lineno: null,
        colno: null,
        error: event.reason?.stack ?? String(event.reason),
        documentStartedAtMs: readerDocumentStartedAtMs(),
    });
};

function forwardShadowErrors(root) {
    if (!root) return;
    root.addEventListener('error', e => {
        window.webkit?.messageHandlers?.readerOnError?.postMessage?.({
            message: e.message || e.error?.message || 'Shadow-DOM error',
            source: window.location.href,
            lineno: e.lineno || 0,
            colno: e.colno || 0,
            error: e.error?.stack || String(e.error || e),
            documentStartedAtMs: readerDocumentStartedAtMs(),
        });
    });
    root.addEventListener('unhandledrejection', e => {
        window.webkit?.messageHandlers?.readerOnError?.postMessage?.({
            message: e.reason?.message || 'Shadow-DOM unhandled rejection',
            source: window.location.href,
            lineno: 0,
            colno: 0,
            error: e.reason?.stack || String(e.reason),
            documentStartedAtMs: readerDocumentStartedAtMs(),
        });
    });
}

const roundedDisplayPercent = value => {
    if (typeof value !== 'number' || !Number.isFinite(value)) {
        return null;
    }
    return Math.round(Math.max(0, Math.min(1, value)) * 100);
};

const visibleEntryIDsForMetadata = (metadata) => {
    const jmdictEntryIDs = Array.isArray(metadata?.j) ? metadata.j : [];
    const jmnedictEntryIDs = Array.isArray(metadata?.n) ? metadata.n : [];
    return jmdictEntryIDs.length > 0 ? jmdictEntryIDs : jmnedictEntryIDs;
};

const visiblePrimeMetadataForElementID = (doc, index, elementID) => {
    if (typeof elementID !== 'string' || elementID.length === 0) {
        return null;
    }
    const indexedMetadata = index?.byElementID?.get?.(elementID)
        || index?.bySegmentIdentifier?.get?.(elementID)
        || null;
    if (visibleEntryIDsForMetadata(indexedMetadata).length > 0) {
        return indexedMetadata;
    }
    const segment = doc?.getElementById?.(elementID) ?? null;
    const sidecarMetadata = segmentMetadataForNode(segment)
        || segmentMetadataBootstrap(doc).byID.get(elementID)
        || null;
    if (visibleEntryIDsForMetadata(sidecarMetadata).length > 0) {
        if (index?.byElementID instanceof Map) {
            const mergedMetadata = {
                ...(indexedMetadata || {}),
                ...sidecarMetadata,
            };
            index.byElementID.set(elementID, mergedMetadata);
            const segmentIdentifier = mergedMetadata.sid || null;
            if (typeof segmentIdentifier === 'string' && segmentIdentifier.length > 0 && index.bySegmentIdentifier instanceof Map) {
                index.bySegmentIdentifier.set(segmentIdentifier, mergedMetadata);
            }
            return mergedMetadata;
        }
        return sidecarMetadata;
    }
    return indexedMetadata;
};

const visiblePrimeEntryIDsForIndex = (doc, index, visibleElementIDs) => {
    if (!(index?.byElementID instanceof Map)) {
        return [];
    }
    const entryIDs = [];
    const seen = new Set();
    for (const elementID of visibleElementIDs || []) {
        const metadata = visiblePrimeMetadataForElementID(doc, index, elementID);
        const ids = visibleEntryIDsForMetadata(metadata);
        for (const rawEntryID of ids) {
            const entryID = Number(rawEntryID);
            if (!Number.isFinite(entryID) || seen.has(entryID)) {
                continue;
            }
            seen.add(entryID);
            entryIDs.push(entryID);
        }
    }
    return entryIDs;
};

const visiblePrimeSignatureForIndex = (visibleElementIDs, entryIDs) => {
    return `${(visibleElementIDs || []).join(',')}|${(entryIDs || []).join(',')}`;
};

const visibleLookupIndexNeedsSidecarRefresh = (doc, index) => {
    if (!isDocumentLike(doc) || !index || !(index.byElementID instanceof Map)) {
        return false;
    }
    const visibleElementIDs = Array.isArray(index.visibleElementIDs) ? index.visibleElementIDs : [];
    if (visibleElementIDs.length === 0 || visiblePrimeEntryIDsForIndex(doc, index, visibleElementIDs).length > 0) {
        return false;
    }
    const bootstrap = segmentMetadataBootstrap(doc);
    return bootstrap.hasEntryIDs === true;
};

const requestNativeVisibleTrackedWordsPrime = (doc, index, reason = 'visible-prime') => {
    if (!isDocumentLike(doc) || !index || !isEbookContentDocument(doc)) {
        manabiTimelineMark('visiblePrime.request.skip', { reason, skipReason: 'invalid-context' });
        return false;
    }
    const view = doc.defaultView;
    const visibleElementIDs = Array.isArray(index.visibleElementIDs)
        ? Array.from(new Set(index.visibleElementIDs.filter((elementID) => typeof elementID === 'string' && elementID.length > 0)))
        : [];
    if (visibleElementIDs.length === 0 || !(index.byElementID instanceof Map)) {
        manabiTimelineMark('visiblePrime.request.skip', {
            reason,
            skipReason: visibleElementIDs.length === 0 ? 'empty-visible-elements' : 'missing-element-index',
            visibleElementIDCount: visibleElementIDs.length,
        });
        return false;
    }
    const entryIDs = visiblePrimeEntryIDsForIndex(doc, index, visibleElementIDs);
    if (entryIDs.length === 0) {
        manabiTimelineMark('visiblePrime.request.skip', {
            reason,
            skipReason: 'empty-entry-ids',
            visibleElementIDCount: visibleElementIDs.length,
        });
        return false;
    }
    const signature = visiblePrimeSignatureForIndex(visibleElementIDs, entryIDs);
    if (view.__manabiLastNativeVisiblePrimeSignature === signature) {
        manabiTimelineMark('visiblePrime.request.skip', {
            reason,
            skipReason: 'duplicate-signature',
            visibleElementIDCount: visibleElementIDs.length,
            entryIDCount: entryIDs.length,
        });
        return false;
    }
    try {
        const handler = view.webkit?.messageHandlers?.manabiSegmentsReady;
        if (typeof handler?.postMessage !== 'function') {
            manabiTimelineMark('visiblePrime.request.skip', {
                reason,
                skipReason: 'missing-native-handler',
                visibleElementIDCount: visibleElementIDs.length,
                entryIDCount: entryIDs.length,
            });
            return false;
        }
        const uuid = typeof view.manabiCurrentFrameUUID === 'function'
            ? view.manabiCurrentFrameUUID()
            : doc.body?.dataset?.swiftuiwebviewFrameUuid ?? null;
        handler.postMessage({
            windowURL: window.top.location.href,
            pageURL: doc.location?.href || doc.URL || '',
            isCacheWarmer: doc.body?.dataset?.isCacheWarmer === 'true',
            isReaderMode: doc.body?.classList?.contains?.('readability-mode') === true,
            reason,
            segmentCount: visibleElementIDs.length,
            force: false,
            uuid,
            visiblePrimeOnly: true,
            documentStartedAtMs: readerDocumentStartedAtMs(view),
            visibleElementIDs,
            entryIDs,
        });
        view.__manabiLastNativeVisiblePrimeSignature = signature;
        manabiTimelineMark('visiblePrime.request.sent', {
            reason,
            visibleElementIDCount: visibleElementIDs.length,
            entryIDCount: entryIDs.length,
            uuidPresent: typeof uuid === 'string' && uuid.length > 0,
        });
        return true;
    } catch (error) {
        manabiTimelineMark('visiblePrime.request.error', {
            reason,
            error: String(error),
            visibleElementIDCount: visibleElementIDs.length,
            entryIDCount: entryIDs.length,
        });
        return false;
    }
};

const eventClientPoint = (event) => {
    const touch = event?.changedTouches?.[0] || event?.touches?.[0] || null;
    const clientX = Number(touch?.clientX ?? event?.clientX);
    const clientY = Number(touch?.clientY ?? event?.clientY);
    return Number.isFinite(clientX) && Number.isFinite(clientY) ? { clientX, clientY } : null;
};

const isEventInsideElementCircle = (event, element, slop = 2) => {
    if (!(element instanceof Element)) {
        return true;
    }
    const point = eventClientPoint(event);
    const rect = element.getBoundingClientRect?.();
    if (!point || !rect || rect.width <= 0 || rect.height <= 0) {
        return true;
    }
    const radius = Math.min(rect.width, rect.height) / 2 + slop;
    const dx = point.clientX - (rect.left + rect.width / 2);
    const dy = point.clientY - (rect.top + rect.height / 2);
    return Math.hypot(dx, dy) <= radius;
};

const REPLACE_TEXT_RESULT_CACHE_LIMIT = 64;

const fingerprintReplaceTextInput = (text) => {
    if (typeof text !== 'string') return 'invalid';
    let hash = 2166136261;
    for (let i = 0; i < text.length; i += 1) {
        hash ^= text.charCodeAt(i);
        hash = Math.imul(hash, 16777619);
    }
    return `${text.length}:${(hash >>> 0).toString(16)}`;
};

const makeReplaceTextCacheKey = ({ href, text }) => {
    return `neutral|${href || 'nil'}|${fingerprintReplaceTextInput(text)}`;
};

const adaptReplaceTextHTMLForMode = (html, { href }) => {
    const hasSentences = typeof html === 'string' && /<m-s\b/i.test(html);
    const hasSegments = typeof html === 'string' && /<m-m\b/i.test(html);
    return injectBodyDatasetAttributes(html, {
        'data-mnb-source-href': href,
        'data-mnb-has-sentences': hasSentences ? 'true' : null,
        'data-mnb-has-segments': hasSegments ? 'true' : null,
    });
};

const makeReplaceText = ({
    allowForegroundHTML = true,
    nativeSource = null,
    isCurrent = () => true,
} = {}) => {
    const cache = createOwnedAsyncCache({
        limit: REPLACE_TEXT_RESULT_CACHE_LIMIT,
        shouldRemember: result => result?.isAuthoritativelyProcessed === true,
    });
    let destroyed = false;
    const isActive = () => !destroyed && isCurrent();
    const replaceText = async (href, text, mediaType, { forSearch = false } = {}) => {
        if (!isActive()) return null;
        if (mediaType !== 'application/xhtml+xml' && mediaType !== 'text/html' /* && mediaType !== 'application/xml'*/ ) {
            return text;
        }
        if (!allowForegroundHTML && !forSearch) {
            throw new Error(`Foreground native EPUB section must load through processed-section direct URL: ${href || 'nil'}`);
        }
        const cacheKey = makeReplaceTextCacheKey({
            href,
            text,
        });
        const run = async (signal) => {
            if (!isActive()) return null;
            const replaceTextStartedAt = performanceNowMs();
            const processTextRequestID = nextEbookLoadRequestID('process-text');
            const sourceURL = nativeSource?.url ?? globalThis.reader.view.ownerDocument.defaultView.top.location.href;
            const requestBytes = 0;
            const transport = 'processed-section-get';
            manabiTimelineMark('processText.start', {
                requestID: processTextRequestID,
                href,
                requestBytes,
                transport,
            });
            globalThis.__manabiInflightReplaceTextCount = (globalThis.__manabiInflightReplaceTextCount ?? 0) + 1;
            if (!forSearch) globalThis.__manabiInflightLiveReplaceTextCount = (globalThis.__manabiInflightLiveReplaceTextCount ?? 0) + 1;
            const normalizedHref = normalizeSpineStoragePath(href);
            if (!forSearch && normalizedHref && !firstLiveSectionHref()) {
                globalThis.__manabiFirstLiveSectionHref = normalizedHref;
            }
            const headers = {
                "X-Replaced-Text-Location": href,
                "X-Content-Location": sourceURL,
                "X-Ebook-Source-URL": sourceURL,
            };
            if (nativeSource?.packageSessionID) headers['X-Ebook-Package-Session'] = nativeSource.packageSessionID;
            const requestURL = `ebook://ebook/processed-section?sourceURL=${encodeURIComponent(sourceURL)}&subpath=${encodeURIComponent(href)}${nativeSource?.packageSessionID ? `&packageSessionID=${encodeURIComponent(nativeSource.packageSessionID)}` : ''}`;
            const requestOptions = {
                method: "GET",
                mode: "cors",
                cache: "no-cache",
                headers: headers,
                signal: signal ?? undefined,
            };
            try {
                const fetchStartedAt = performanceNowMs();
                const response = await fetch(requestURL, requestOptions);
                if (!isActive()) return null;
                const responseHeadersElapsedMs = performanceNowMs() - fetchStartedAt;
                manabiTimelineMeasure('processText.fetchHeaders', fetchStartedAt, {
                    requestID: processTextRequestID,
                    href,
                    status: response?.status ?? null,
                    transport,
                }, 50);
                if (!response.ok) {
                    throw new Error(`HTTP error, status = ${response.status}`);
                }
                const textStartedAt = performanceNowMs();
                const html = await response.text();
                if (!isActive()) return null;
                const responseTextElapsedMs = performanceNowMs() - textStartedAt;
                const responseTextLength = html.length;
                const nativeCacheOutcome = response.headers?.get?.('x-manabi-process-cache') || null;
                const isAuthoritativelyProcessed = response.headers?.get?.('x-manabi-processing-authoritative') === 'true';
                const nativeResponseReadyElapsedMs = Number(response.headers?.get?.('x-manabi-response-ready-elapsed-ms'));
                const nativeResponseEncodeElapsedMs = Number(response.headers?.get?.('x-manabi-response-encode-elapsed-ms'));
                const nativeDidCoalesce = response.headers?.get?.('x-manabi-did-coalesce') || null;
                manabiTimelineMeasure('processText.responseText', textStartedAt, {
                    requestID: processTextRequestID,
                    href,
                    responseBytes: responseTextLength,
                    nativeCache: nativeCacheOutcome,
                    transport,
                    nativeResponseReadyElapsedMs: Number.isFinite(nativeResponseReadyElapsedMs) ? nativeResponseReadyElapsedMs : null,
                    nativeResponseEncodeElapsedMs: Number.isFinite(nativeResponseEncodeElapsedMs) ? nativeResponseEncodeElapsedMs : null,
                    nativeDidCoalesce,
                }, 50);
                manabiTimelineMeasure('processText', replaceTextStartedAt, {
                    requestID: processTextRequestID,
                    href,
                    requestBytes,
                    responseBytes: responseTextLength,
                    nativeCache: nativeCacheOutcome,
                    transport,
                    fetchHeadersElapsedMs: responseHeadersElapsedMs,
                    responseTextElapsedMs,
                    nativeResponseReadyElapsedMs: Number.isFinite(nativeResponseReadyElapsedMs) ? nativeResponseReadyElapsedMs : null,
                    nativeResponseEncodeElapsedMs: Number.isFinite(nativeResponseEncodeElapsedMs) ? nativeResponseEncodeElapsedMs : null,
                    nativeDidCoalesce,
                });
                return {
                    html,
                    isAuthoritativelyProcessed,
                };
            } finally {
                globalThis.__manabiInflightReplaceTextCount = Math.max(0, (globalThis.__manabiInflightReplaceTextCount ?? 1) - 1);
                if (!forSearch) globalThis.__manabiInflightLiveReplaceTextCount = Math.max(0, (globalThis.__manabiInflightLiveReplaceTextCount ?? 1) - 1);
            }
        };

        let neutralHTML;
        try {
            const processedResult = await cache.getOrCreate(cacheKey, run);
            if (forSearch && nativeSource && processedResult?.isAuthoritativelyProcessed !== true) {
                throw new Error(`Native EPUB search requires authoritative processed structure: ${href}`);
            }
            neutralHTML = processedResult?.html ?? null;
        } catch (error) {
            if (!isActive()) return null;
            if (forSearch && nativeSource) throw error;
            console.error("Error replacing text:", error);
            neutralHTML = text;
        }
        if (!isActive() || neutralHTML == null) return null;
        const html = adaptReplaceTextHTMLForMode(neutralHTML, { href });
        if (!isActive()) return null;
        if (!forSearch) window.manabi_recordLiveProcessedSection?.(href);
        return html;
    };
    replaceText.destroy = () => {
        if (destroyed) return false;
        destroyed = true;
        cache.clear();
        return true;
    };
    return replaceText;
};

const resolveEpubRelativePath = (url, relativeTo) => {
    try {
        if (String(relativeTo || '').includes(':')) return new URL(url, relativeTo).href;
        const root = 'https://invalid.invalid/';
        const obj = new URL(url, root + relativeTo);
        obj.search = '';
        return decodeURI(obj.href.replace(root, ''));
    } catch (_error) {
        return url;
    }
};

const inlineStyleTargetsRootWritingMode = (cssText) => {
    const stripped = String(cssText ?? '').replace(/\/\*[\s\S]*?\*\//g, '');
    if (!/(?:-webkit-)?writing-mode\s*:/i.test(stripped)) {
        return false;
    }
    const rootSelectorPattern = /(?:^|[\s>+~])(?:html|body|:root)(?:[.#[:][^,\s>+~]*)*\s*$/i;
    const rulePattern = /([^{}@;]+)\{([^{}]*)\}/g;
    let matchedAnyRule = false;
    let match;
    while ((match = rulePattern.exec(stripped)) !== null) {
        matchedAnyRule = true;
        const selectors = match[1];
        const declarations = match[2];
        if (!/(?:^|;)\s*(?:-webkit-)?writing-mode\s*:/i.test(declarations)) {
            continue;
        }
        for (const selector of selectors.split(',')) {
            const trimmed = selector.trim();
            if (trimmed && rootSelectorPattern.test(trimmed)) {
                return true;
            }
        }
    }
    // Fall back safely only if the stylesheet had unparseable/unbalanced braces around writing-mode.
    return !matchedAnyRule;
};

const inlineStylesheetImports = async (
    cssText,
    stylesheetHref,
    loadText,
    signal = null,
    visited = new Set(),
    depth = 0
) => {
    if (!cssText || typeof loadText !== 'function' || depth >= 4 || signal?.aborted) {
        return cssText;
    }
    const strippedCSS = String(cssText).replace(/\/\*[\s\S]*?\*\//g, '');
    const importPattern = /@import\s+(?:url\(\s*(?:"([^"]+)"|'([^']+)'|([^)\s]+))\s*\)|"([^"]+)"|'([^']+)')([^;]*);/gi;
    const matches = Array.from(strippedCSS.matchAll(importPattern));
    if (matches.length === 0) {
        return cssText;
    }
    let output = '';
    let lastIndex = 0;
    for (const match of matches) {
        if (signal?.aborted) return cssText;
        output += strippedCSS.slice(lastIndex, match.index);
        lastIndex = match.index + match[0].length;
        const rawTarget = (match[1] ?? match[2] ?? match[3] ?? match[4] ?? match[5] ?? '').trim();
        const trailingMedia = (match[6] ?? '').trim();
        if (!rawTarget || /^(?:https?:|data:|blob:)/i.test(rawTarget)) {
            output += match[0];
            continue;
        }
        const resolvedImportHref = resolveEpubRelativePath(rawTarget, stylesheetHref);
        if (visited.has(resolvedImportHref)) {
            continue;
        }
        visited.add(resolvedImportHref);
        try {
            const importedCSS = await loadText(resolvedImportHref, { signal });
            if (signal?.aborted) return cssText;
            if (!importedCSS) {
                output += match[0];
                continue;
            }
            const expandedCSS = await inlineStylesheetImports(
                importedCSS,
                resolvedImportHref,
                loadText,
                signal,
                visited,
                depth + 1
            );
            output += trailingMedia
                ? `@media ${trailingMedia} {\n${expandedCSS}\n}`
                : expandedCSS;
        } catch (_error) {
            output += match[0];
        }
    }
    output += strippedCSS.slice(lastIndex);
    return output;
};

const rawSectionStylesheetWritingDirectionCache = new Map();

const computeRawSectionWritingDirectionFromText = async (
    href,
    text,
    loadText,
    signal = null,
    baseHref = null
) => {
    if (signal?.aborted || !text || typeof DOMParser !== 'function') return null;
    let doc = new DOMParser().parseFromString(text, 'application/xhtml+xml');
    if (!doc?.documentElement || doc.querySelector?.('parsererror')) {
        doc = new DOMParser().parseFromString(text, 'text/html');
    }
    if (!doc?.documentElement) return null;

    const inlineWritingMode = [
        doc.body?.getAttribute?.('style') ?? '',
        doc.documentElement?.getAttribute?.('style') ?? '',
    ].map(style => style.match(/(?:^|;)\s*(?:-webkit-)?writing-mode\s*:\s*([^;]+)/i)?.[1]
        ?.trim?.().toLowerCase?.()
    ).find(mode => mode === 'vertical-rl' || mode === 'vertical-lr' || mode === 'horizontal-tb') ?? null;

    if (inlineWritingMode === 'vertical-rl' || inlineWritingMode === 'vertical-lr') {
        return { direction: 'vertical', writingMode: inlineWritingMode };
    }
    if (inlineWritingMode === 'horizontal-tb') {
        return { direction: 'horizontal', writingMode: 'horizontal-tb' };
    }
    const explicitDataDir = doc.body?.getAttribute?.('data-mnb-writing-direction')?.trim?.().toLowerCase?.() ?? null;
    const styleTags = Array.from(doc.querySelectorAll?.('style') || []);
    const hasInlineStyleWritingMode = styleTags.some(node => {
        const css = node.textContent ?? '';
        return inlineStyleTargetsRootWritingMode(css) || /@import\b/i.test(css);
    });
    const rootClasses = (doc.documentElement?.getAttribute?.('class') ?? '').split(/\s+/).filter(Boolean);
    const bodyClasses = (doc.body?.getAttribute?.('class') ?? '').split(/\s+/).filter(Boolean);
    if (!hasInlineStyleWritingMode) {
        if (rootClasses.includes('vltr')) {
            return { direction: 'vertical', writingMode: 'vertical-lr' };
        }
        if (
            explicitDataDir === 'vertical'
            || rootClasses.includes('vrtl')
            || bodyClasses.includes('reader-vertical-writing')
        ) {
            return { direction: 'vertical', writingMode: 'vertical-rl' };
        }
        if (
            explicitDataDir === 'horizontal'
            || rootClasses.includes('hltr')
            || rootClasses.includes('hrtl')
        ) {
            return { direction: 'horizontal', writingMode: 'horizontal-tb' };
        }
    }

    const isStylesheetLink = link => {
        const rel = link?.getAttribute?.('rel');
        if (!rel) return false;
        return rel.trim().toLowerCase().split(/\s+/).includes('stylesheet');
    };

    const rawStylesheetLinks = Array.from(doc.querySelectorAll?.('link[href]') ?? []).filter(isStylesheetLink);
    const resolvedStylesheetKey = styleTags.length === 0 && baseHref
        ? [
            baseHref,
            rootClasses.join(' '),
            bodyClasses.join(' '),
            doc.documentElement?.getAttribute?.('dir') ?? '',
            doc.body?.getAttribute?.('dir') ?? '',
            rawStylesheetLinks.map(link => resolveEpubRelativePath(link.getAttribute('href') || '', href)).join('|'),
        ].join('\0')
        : null;
    if (resolvedStylesheetKey && rawSectionStylesheetWritingDirectionCache.has(resolvedStylesheetKey)) {
        return rawSectionStylesheetWritingDirectionCache.get(resolvedStylesheetKey);
    }

    const cloneDoc = document.implementation.createHTMLDocument();
    const clonedHead = doc.head?.cloneNode?.(true) ?? cloneDoc.createElement('head');
    if (doc.body?.querySelectorAll) {
        for (const bodyStyle of Array.from(doc.body.querySelectorAll('style'))) {
            clonedHead.appendChild(bodyStyle.cloneNode(true));
        }
        for (const bodyLink of Array.from(doc.body.querySelectorAll('link[href]'))) {
            if (isStylesheetLink(bodyLink)) {
                clonedHead.appendChild(bodyLink.cloneNode(true));
            }
        }
    }
    clonedHead.querySelectorAll?.('script')?.forEach?.(el => el.remove());

    const blobURLs = [];
    let iframe = null;
    try {
        if (baseHref && !clonedHead.querySelector?.('base[href]')) {
            try {
                const resolvedBase = new URL(href || '', baseHref).href;
                const baseEl = cloneDoc.createElement('base');
                baseEl.setAttribute('href', resolvedBase);
                clonedHead.insertBefore(baseEl, clonedHead.firstChild);
            } catch (_error) {}
        }
        let hasAnyWritingModeDeclaration = false;
        let canUseStaticCSSWritingMode = true;
        const collectedCSSTexts = [];
        const clonedStyleTags = Array.from(clonedHead.querySelectorAll?.('style') ?? []);
        for (const styleEl of clonedStyleTags) {
            if (signal?.aborted) return null;
            const css = styleEl.textContent ?? '';
            if (!css) continue;
            if (/@import\b/i.test(css)) {
                try {
                    const expandedCSS = await inlineStylesheetImports(
                        css,
                        href,
                        loadText,
                        signal,
                        new Set([href])
                    );
                    if (signal?.aborted) return null;
                    styleEl.textContent = expandedCSS;
                    collectedCSSTexts.push(expandedCSS);
                    if (/@import\b/i.test(expandedCSS)) {
                        canUseStaticCSSWritingMode = false;
                    }
                    if (/writing-mode|@import\b/i.test(expandedCSS)) {
                        hasAnyWritingModeDeclaration = true;
                    }
                } catch (_error) {
                    hasAnyWritingModeDeclaration = true;
                    canUseStaticCSSWritingMode = false;
                }
            } else {
                collectedCSSTexts.push(css);
                if (/writing-mode/i.test(css)) {
                    hasAnyWritingModeDeclaration = true;
                }
            }
        }
        const stylesheetLinks = Array.from(clonedHead.querySelectorAll?.('link[href]') ?? []).filter(isStylesheetLink);
        const linkResults = await Promise.all(stylesheetLinks.map(async link => {
            if (signal?.aborted) return { aborted: true };
            const stylesheetHref = link.getAttribute('href');
            if (!stylesheetHref) return { skip: true };
            if (/^(?:https?:|data:|blob:)/i.test(stylesheetHref)) {
                return { external: true };
            }
            const resolvedHref = resolveEpubRelativePath(stylesheetHref, href);
            try {
                const css = await loadText?.(resolvedHref, { signal });
                if (signal?.aborted) return { aborted: true };
                if (!css) {
                    return { missing: true, resolvedHref, link };
                }
                const expandedCSS = await inlineStylesheetImports(
                    css,
                    resolvedHref,
                    loadText,
                    signal,
                    new Set([resolvedHref])
                );
                if (signal?.aborted) return { aborted: true };
                return { expandedCSS, link };
            } catch (_error) {
                return { failed: true };
            }
        }));
        if (signal?.aborted || linkResults.some(r => r?.aborted)) return null;
        for (const item of linkResults) {
            if (!item || item.skip) continue;
            if (item.external || item.failed) {
                hasAnyWritingModeDeclaration = true;
                canUseStaticCSSWritingMode = false;
                continue;
            }
            if (item.missing) {
                if (baseHref) {
                    try {
                        item.link.setAttribute('href', new URL(item.resolvedHref, baseHref).href);
                    } catch (_error) {}
                }
                hasAnyWritingModeDeclaration = true;
                canUseStaticCSSWritingMode = false;
                continue;
            }
            const expandedCSS = item.expandedCSS;
            collectedCSSTexts.push(expandedCSS);
            if (/@import\b/i.test(expandedCSS)) {
                canUseStaticCSSWritingMode = false;
            }
            if (/writing-mode|@import\b/i.test(expandedCSS)) {
                hasAnyWritingModeDeclaration = true;
            }
        }

        const cacheAndReturnFastResult = result => {
            if (resolvedStylesheetKey) {
                if (rawSectionStylesheetWritingDirectionCache.size >= 64) {
                    rawSectionStylesheetWritingDirectionCache.clear();
                }
                rawSectionStylesheetWritingDirectionCache.set(resolvedStylesheetKey, result);
            }
            return result;
        };

        if (!hasAnyWritingModeDeclaration) {
            const rootClass = String(doc.documentElement?.getAttribute?.('class') ?? '');
            const bodyClass = String(doc.body?.getAttribute?.('class') ?? '');
            let fastResult = null;
            if (rootClass.split(/\s+/).includes('hltr') || bodyClass.length > 0) {
                fastResult = { direction: 'horizontal', writingMode: 'horizontal-tb' };
            } else if (inlineWritingMode === 'vertical-rl' || inlineWritingMode === 'vertical-lr') {
                fastResult = { direction: 'vertical', writingMode: inlineWritingMode };
            } else if (inlineWritingMode === 'horizontal-tb') {
                fastResult = { direction: 'horizontal', writingMode: 'horizontal-tb' };
            }
            return cacheAndReturnFastResult(fastResult);
        }

        // Fast static CSS resolution for unambiguous root/body/class writing-mode rules
        // (e.g. `.class1 { writing-mode: vertical-rl; }` on `<body class="class1">`),
        // avoiding a hidden blob iframe roundtrip on cold open. Falls back to the iframe
        // probe on @media/@supports/@layer/!important/complex selectors/conflicting modes.
        if (canUseStaticCSSWritingMode && collectedCSSTexts.length > 0) {
            const rootClassSet = new Set(rootClasses);
            const bodyClassSet = new Set(bodyClasses);
            const matchedModes = new Set();
            let ambiguousCSS = false;
            const simpleSelectorRe = /^(?:(html|body|:root))?(?:\.([a-zA-Z0-9_-]+))*$/i;
            for (const rawCSS of collectedCSSTexts) {
                const stripped = String(rawCSS).replace(/\/\*[\s\S]*?\*\//g, '');
                if (!/writing-mode/i.test(stripped)) continue;
                if (/@(?:media|supports|layer|container|import)\b|!important/i.test(stripped)) {
                    ambiguousCSS = true;
                    break;
                }
                const ruleRe = /([^{}@;]+)\{([^{}]*)\}/g;
                let matchedRule = false;
                let m;
                while ((m = ruleRe.exec(stripped)) !== null) {
                    matchedRule = true;
                    const decls = m[2];
                    if (!/(?:-webkit-)?writing-mode\s*:/i.test(decls)) continue;
                    let ruleMode = null;
                    for (const dm of decls.matchAll(/(?:^|;)\s*(?:-webkit-)?writing-mode\s*:\s*([^;]+)/gi)) {
                        const val = dm[1].trim().toLowerCase();
                        if (val === 'vertical-rl' || val === 'vertical-lr' || val === 'horizontal-tb') {
                            ruleMode = val;
                        } else {
                            ambiguousCSS = true;
                            break;
                        }
                    }
                    if (ambiguousCSS || !ruleMode) {
                        ambiguousCSS = true;
                        break;
                    }
                    for (const rawSel of m[1].split(',')) {
                        const sel = rawSel.trim();
                        if (!sel) continue;
                        const sm = simpleSelectorRe.exec(sel);
                        if (!sm) {
                            if (/(?:html|body|:root)/i.test(sel)) {
                                ambiguousCSS = true;
                                break;
                            }
                            continue;
                        }
                        const tagPart = sm[1]?.toLowerCase() ?? null;
                        const classes = sel.match(/\.([a-zA-Z0-9_-]+)/g)?.map(c => c.slice(1)) ?? [];
                        const matchesRoot = (tagPart === null || tagPart === 'html' || tagPart === ':root')
                            && (tagPart !== null || classes.length > 0)
                            && classes.every(c => rootClassSet.has(c));
                        const matchesBody = (tagPart === null || tagPart === 'body')
                            && (tagPart !== null || classes.length > 0)
                            && classes.every(c => bodyClassSet.has(c));
                        if (matchesRoot || matchesBody) {
                            matchedModes.add(ruleMode);
                        }
                    }
                    if (ambiguousCSS) break;
                }
                if (ambiguousCSS || !matchedRule) {
                    ambiguousCSS = true;
                    break;
                }
            }
            if (!ambiguousCSS && matchedModes.size === 1) {
                const mode = Array.from(matchedModes)[0];
                if (mode === 'vertical-rl' || mode === 'vertical-lr') {
                    return cacheAndReturnFastResult({ direction: 'vertical', writingMode: mode });
                }
                if (mode === 'horizontal-tb') {
                    const rootClass = String(doc.documentElement?.getAttribute?.('class') ?? '');
                    const bodyClass = String(doc.body?.getAttribute?.('class') ?? '');
                    if (rootClass.split(/\s+/).includes('hltr') || bodyClass.length > 0) {
                        return cacheAndReturnFastResult({ direction: 'horizontal', writingMode: 'horizontal-tb' });
                    }
                }
            }
        }

        // Materialize stylesheet blobs only when falling through to the iframe probe.
        for (const item of linkResults) {
            if (!item || !item.expandedCSS || !item.link) continue;
            const stylesheetBlobURL = URL.createObjectURL(new Blob([item.expandedCSS], { type: 'text/css' }));
            blobURLs.push(stylesheetBlobURL);
            item.link.setAttribute('href', stylesheetBlobURL);
        }

        if (signal?.aborted) return null;
        const bodyClone = doc.body?.cloneNode?.(false) ?? cloneDoc.createElement('body');
        cloneDoc.head.replaceWith(clonedHead);
        cloneDoc.body.replaceWith(bodyClone);
        for (const { name, value } of Array.from(doc.documentElement?.attributes ?? [])) {
            cloneDoc.documentElement.setAttribute(name, value);
        }

        iframe = document.createElement('iframe');
        iframe.name = 'manabi-writing-mode-probe';
        iframe.style.cssText = 'position:fixed;visibility:hidden;width:0;height:0;border:0;contain:strict;';
        document.documentElement.appendChild(iframe);
        const documentBlobURL = URL.createObjectURL(new Blob(
            ['<!doctype html>', cloneDoc.documentElement.outerHTML],
            { type: 'text/html' },
        ));
        blobURLs.push(documentBlobURL);

        const loaded = await new Promise(resolve => {
            let settled = false;
            const finish = value => {
                if (settled) return;
                settled = true;
                signal?.removeEventListener?.('abort', onAbort);
                resolve(value);
            };
            const onAbort = () => finish(false);
            iframe.addEventListener('load', () => finish(true), { once: true });
            iframe.addEventListener('error', () => finish(false), { once: true });
            signal?.addEventListener?.('abort', onAbort, { once: true });
            if (signal?.aborted) {
                finish(false);
                return;
            }
            iframe.src = documentBlobURL;
        });
        if (!loaded || signal?.aborted) return null;
        // getComputedStyle() synchronously flushes styles immediately after the
        // iframe load event; waiting for requestAnimationFrame stalls on macOS
        // when the window is occluded or still launching.
        const probeDoc = iframe.contentDocument;
        const bodyStyle = iframe.contentWindow?.getComputedStyle?.(probeDoc?.body);
        const rootStyle = iframe.contentWindow?.getComputedStyle?.(probeDoc?.documentElement);
        const writingMode = (
            normalizedComputedWritingMode(bodyStyle)
            || normalizedComputedWritingMode(rootStyle)
            || ''
        );
        const hasVerticalWritingClass =
            probeDoc?.body?.classList?.contains?.('reader-vertical-writing') === true
            || probeDoc?.documentElement?.classList?.contains?.('vrtl') === true;
        let probedResult = null;
        if (writingMode === 'vertical-rl' || writingMode === 'vertical-lr') {
            probedResult = { direction: 'vertical', writingMode };
        } else if (hasVerticalWritingClass) {
            probedResult = { direction: 'vertical', writingMode: 'vertical-rl' };
        } else {
            const rootClass = String(probeDoc?.documentElement?.className ?? '');
            const bodyClass = String(probeDoc?.body?.className ?? '');
            if (writingMode === 'horizontal-tb'
                && (
                    rootClass.split(/\s+/).includes('hltr')
                    || bodyClass.length > 0
                )) {
                probedResult = { direction: 'horizontal', writingMode: 'horizontal-tb' };
            } else if (inlineWritingMode === 'vertical-rl' || inlineWritingMode === 'vertical-lr') {
                probedResult = { direction: 'vertical', writingMode: inlineWritingMode };
            } else if (inlineWritingMode === 'horizontal-tb') {
                probedResult = { direction: 'horizontal', writingMode: 'horizontal-tb' };
            }
        }
        if (resolvedStylesheetKey) {
            if (rawSectionStylesheetWritingDirectionCache.size >= 64) {
                rawSectionStylesheetWritingDirectionCache.clear();
            }
            rawSectionStylesheetWritingDirectionCache.set(resolvedStylesheetKey, probedResult);
        }
        return probedResult;
    } finally {
        iframe?.remove?.();
        for (const url of blobURLs) {
            try { URL.revokeObjectURL(url); } catch (_error) {}
        }
    }
};

const computeRawSectionWritingDirection = async (
    sourceURL,
    href,
    loadText = null,
    cache = createOwnedAsyncCache({ shouldRemember: value => value != null }),
    isCurrent = () => true
) => {
    const cacheKey = `${sourceURL || ''}|${href || ''}`;
    return cache.getOrCreate(cacheKey, signal => new Promise((resolve) => {
        if (signal?.aborted || !isCurrent() || !sourceURL || !href) {
            resolve(null);
            return;
        }
        const rawProbeController = typeof AbortController === 'function'
            ? new AbortController()
            : null;
        let settled = false;
        let timeout = null;
        const onAbort = () => finish(null);
        const finish = (value) => {
            if (settled) return;
            settled = true;
            if (timeout) clearTimeout(timeout);
            signal?.removeEventListener?.('abort', onAbort);
            try { rawProbeController?.abort(); } catch (_error) {}
            resolve(isCurrent() && !signal?.aborted ? value : null);
        };
        signal?.addEventListener?.('abort', onAbort, { once: true });
        if (signal?.aborted) {
            finish(null);
            return;
        }
        timeout = setTimeout(() => finish(null), 1200);
        const finishWithRawText = async () => {
            if (!isCurrent() || signal?.aborted || typeof loadText !== 'function') return false;
            try {
                const rawText = await loadText(href, { signal: rawProbeController?.signal ?? signal });
                if (!isCurrent() || signal?.aborted) {
                    finish(null);
                    return true;
                }
                const rawDirection = await computeRawSectionWritingDirectionFromText(
                    href,
                    rawText,
                    loadText,
                    rawProbeController?.signal ?? signal,
                    sourceURL
                );
                if (!isCurrent() || signal?.aborted) {
                    finish(null);
                    return true;
                }
                if (rawDirection) {
                    finish(rawDirection);
                    return true;
                }
            } catch (_error) {
            }
            return false;
        };
        void finishWithRawText().then(done => {
            if (!done) finish(null);
        });
    }));
};

function makeReplaceURL(sourceURL, loadText = null, { isCurrent = () => true, packageSessionID = null, initialSectionWritingDirections = null } = {}) {
    const rawSectionWritingDirectionCache = createOwnedAsyncCache({
        shouldRemember: value => value != null,
    });
    let destroyed = false;
    const isActive = () => !destroyed && isCurrent();
    const replaceURL = async (href, mediaType) => {
        if (!isActive()) return null;
        if (mediaType !== 'application/xhtml+xml' && mediaType !== 'text/html') {
            return null;
        }
        if (!href) {
            throw new Error('Direct processed section URL requires a spine href');
        }
        const precomputedDirection = initialSectionWritingDirections && typeof initialSectionWritingDirections === 'object'
            ? initialSectionWritingDirections[href]
            : null;
        const writingDirection =
            (precomputedDirection && typeof precomputedDirection.direction === 'string' && typeof precomputedDirection.writingMode === 'string'
                ? precomputedDirection
                : null)
            ?? await computeRawSectionWritingDirection(
                sourceURL,
                href,
                loadText,
                rawSectionWritingDirectionCache,
                isActive
            )
            ?? null;
        if (!isActive()) return null;
        const directURL = processedSectionURLForHref(sourceURL, href, writingDirection, packageSessionID);
        if (!directURL || !isActive()) return null;
        window.manabi_recordLiveProcessedSection?.(href);
        manabiTimelineMark('processText.directURL', {
            href,
            mediaType,
            transport: 'processed-section-url',
            requestBytes: 0,
            writingDirection: writingDirection?.direction ?? null,
            writingMode: writingDirection?.writingMode ?? null,
        });
        return directURL;
    };
    replaceURL.destroy = () => {
        if (destroyed) return false;
        destroyed = true;
        rawSectionWritingDirectionCache.clear();
        return true;
    };
    return replaceURL;
}

const debounce = (fn, delay) => {
    let timeout = null;
    let latestArgs = null;
    let latestContext = null;

    const debounced = function(...args) {
        latestArgs = args;
        latestContext = this;
        if (timeout) {
            clearTimeout(timeout);
        }
        timeout = setTimeout(() => {
            const callArgs = latestArgs;
            const callContext = latestContext;
            timeout = null;
            latestArgs = null;
            latestContext = null;
            fn.apply(callContext, callArgs ?? []);
        }, delay);
    };

    debounced.cancel = () => {
        if (timeout) {
            clearTimeout(timeout);
            timeout = null;
        }
        latestArgs = null;
        latestContext = null;
    };

    return debounced;
};

const visibleJapaneseTextStateForVisibleSegmentsResult = (visibleSegmentsResult = null) => {
    let visibleSegmentCount = 0;
    for (const item of visibleSegmentsResult?.visibleSegments || []) {
        const node = item.node;
        const element = node?.nodeType === 3 ? node.parentElement : node;
        if (element?.closest?.('svg title, svg desc, svg metadata, svg defs, svg symbol, [data-mnb-svg-image-failure-recovery]')) {
            continue;
        }
        if ((node?.textContent || '').trim()) {
            visibleSegmentCount += 1;
        }
    }
    return {
        hasVisibleJapaneseText: visibleSegmentCount > 0,
        visibleSegmentCount,
        observedSegmentCount: visibleSegmentsResult?.totalSegmentCount ?? 0,
    };
};

const decodedVisibleSVGImageSources = new WeakMap();
const visibleSVGImageResourceKey = (image) => {
    const href = image.getAttribute('href')
        || image.getAttributeNS('http://www.w3.org/1999/xlink', 'href')
        || image.href?.baseVal
        || '';
    if (!href.trim()) return '';
    try { return new URL(href, image.baseURI).href; }
    catch { return href; }
};
const visibleSVGImageReadiness = (image) => {
    const resourceKey = visibleSVGImageResourceKey(image);
    if (!resourceKey) return null;
    const state = image.ownerDocument?.defaultView?.__manabiSVGImageReadiness?.stateFor?.(image);
    return state?.href === resourceKey ? state : null;
};
const hasHTMLImageSource = (image) => !!image.currentSrc
    || image.hasAttribute('src') || image.hasAttribute('srcset');
const visibleHTMLImageResourceKey = (image) => JSON.stringify({
    currentSrc: image?.currentSrc || '',
    src: image?.getAttribute?.('src') || '',
    srcset: image?.getAttribute?.('srcset') || '',
});
const visibleImageFailureResourceKey = (image) => image?.localName === 'img'
    ? visibleHTMLImageResourceKey(image)
    : visibleSVGImageResourceKey(image);

const svgImageFailureRecoveryAttribute = 'data-mnb-svg-image-failure-recovery';
const imageFailureRecoveryAttribute = 'data-mnb-image-failure-recovery';
const svgImageFailureRecoveryByDocument = new WeakMap();
const svgImageFailureDisplayKey = (reader, doc) => JSON.stringify({
    documentURL: doc?.location?.href ?? '',
    page: reader?.navHUD?.rendererPageSnapshot?.current ?? null,
});
const removeSVGImageFailureRecovery = (doc, expectedRecord = null) => {
    const record = svgImageFailureRecoveryByDocument.get(doc);
    if (!record || (expectedRecord && record !== expectedRecord)) return false;
    record.observer?.disconnect();
    if (record.onImageLoad) record.image.removeEventListener('load', record.onImageLoad);
    record.status?.remove();
    svgImageFailureRecoveryByDocument.delete(doc);
    return true;
};
const removeOwnedSVGImageFailureRecovery = (doc, reader, image, href, displayKey) => {
    const record = svgImageFailureRecoveryByDocument.get(doc);
    if (!record || record.reader !== reader || record.image !== image
        || record.href !== href || record.displayKey !== displayKey) return false;
    return removeSVGImageFailureRecovery(doc, record);
};
const hasCurrentSVGImageFailureRecovery = (doc, reader) => {
    const record = svgImageFailureRecoveryByDocument.get(doc);
    if (!record) return false;
    const currentDisplayKey = svgImageFailureDisplayKey(reader, doc);
    if (record.reader !== reader || record.displayKey !== currentDisplayKey
        || record.image.ownerDocument !== doc || !record.image.isConnected
        || visibleImageFailureResourceKey(record.image) !== record.href
        || !record.status?.isConnected) {
        removeSVGImageFailureRecovery(doc, record);
        return false;
    }
    return true;
};
const showSVGImageFailureRecovery = (doc, failure, reader) => {
    const image = failure?.image;
    const href = failure?.href || visibleImageFailureResourceKey(image);
    const kind = failure?.kind || (image?.localName === 'img' ? 'html' : 'svg');
    // XML SVG documents have no HTML body. Use the displayed page's frame wrapper.
    const frame = doc?.defaultView?.frameElement;
    const parent = doc?.body ?? (frame?.getRootNode()?.host?.localName === 'foliate-fxl' ? frame.parentElement : null);
    if (!parent || !image || image.ownerDocument !== doc || !image.isConnected || !href
        || visibleImageFailureResourceKey(image) !== href) return false;
    const displayKey = svgImageFailureDisplayKey(reader, doc);
    const existing = svgImageFailureRecoveryByDocument.get(doc);
    if (existing?.reader === reader && existing?.displayKey === displayKey
        && existing?.image === image && existing.href === href && existing.status?.isConnected) return false;
    removeSVGImageFailureRecovery(doc);

    const status = parent.ownerDocument.createElement('div');
    status.setAttribute(imageFailureRecoveryAttribute, '');
    if (kind === 'svg') status.setAttribute(svgImageFailureRecoveryAttribute, '');
    status.setAttribute('role', 'status');
    status.setAttribute('aria-live', 'polite');
    status.textContent = 'Image unavailable';
    Object.assign(status.style, {
        position: doc.body ? 'fixed' : 'absolute', inset: '0', zIndex: '2147483646', display: 'flex',
        alignItems: 'center', justifyContent: 'center', boxSizing: 'border-box',
        padding: '24px', background: 'var(--theme-background-color, Canvas)',
        color: 'var(--theme-text-color, CanvasText)', font: '16px system-ui, sans-serif',
        textAlign: 'center', pointerEvents: 'none',
    });
    const record = { reader, displayKey, image, href, status, observer: null, onImageLoad: null };
    if (kind === 'html') {
        // A picture can select a new source without changing any attribute
        // on its img. The successful load belongs to this exact recovery.
        record.onImageLoad = () => {
            if (image.naturalWidth > 0) removeSVGImageFailureRecovery(doc, record);
        };
        image.addEventListener('load', record.onImageLoad);
    }
    const observer = new MutationObserver(() => {
        if (image.ownerDocument !== doc || !image.isConnected || visibleImageFailureResourceKey(image) !== href) {
            removeSVGImageFailureRecovery(doc, record);
        }
    });
    record.observer = observer;
    // MutationObserver attribute filters exclude namespaced XLink hrefs.
    observer.observe(image, kind === 'html'
        ? { attributes: true, attributeFilter: ['src', 'srcset'] }
        : { attributes: true });
    svgImageFailureRecoveryByDocument.set(doc, record);
    parent.append(status);
    doc.defaultView?.addEventListener?.('pagehide', () => removeSVGImageFailureRecovery(doc, record), { once: true });
    return true;
};

// Page readiness also applies to title pages and illustrations that have no lookup targets.
// Inspect the displayed chapter's layout only when the visible segment probe is empty.
const visibleUnsegmentedContentKind = (
    doc, pendingVisibleSVGImages = [], failedVisibleSVGImages = [], failedVisibleHTMLImages = []
) => {
    const root = doc?.querySelector('[data-mnb-reader-content-root]')
        || doc?.getElementById('reader-content') || doc?.body || doc?.documentElement;
    const win = doc?.defaultView;
    if (!root || !win) return null;

    let { visibleBounds } = viewportBoundsForReaderDocument(doc);
    // A fixed-layout iframe shows a whole scaled page rather than paginator columns.
    const frame = win.frameElement;
    if (!visibleBounds && frame?.getRootNode()?.host?.localName === 'foliate-fxl') {
        visibleBounds = { left: 0, top: 0, right: win.innerWidth, bottom: win.innerHeight };
    }
    if (!visibleBounds) return null;

    const unsegmentedIgnoredTags = new Set([
        'head', 'script', 'style', 'template', 'noscript', 'title', 'desc',
        'metadata', 'defs', 'symbol', 'clippath', 'clipPath', 'mask', 'marker', 'pattern',
    ]);
    const unsegmentedMediaTags = new Set([
        'img', 'image', 'video', 'canvas', 'object', 'embed', 'iframe', 'use',
        'path', 'rect', 'circle', 'ellipse', 'line', 'polygon', 'polyline',
    ]);
    const nodeTypes = NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION;
    const walker = doc.createTreeWalker(root, nodeTypes, {
        acceptNode(node) {
            if (node.nodeType === Node.ELEMENT_NODE) {
                if (
                    unsegmentedIgnoredTags.has(node.localName)
                    || node.hasAttribute?.('data-mnb-image-failure-recovery')
                    || node.hasAttribute?.('data-mnb-svg-image-failure-recovery')
                ) {
                    return NodeFilter.FILTER_REJECT;
                }
            }
            return NodeFilter.FILTER_ACCEPT;
        },
    });
    const range = doc.createRange();
    const ancestorRenderableCache = new WeakMap();
    const elementVisibleCache = new WeakMap();
    const isAncestorChainRenderable = (startElement) => {
        if (!startElement) return true;
        const cached = ancestorRenderableCache.get(startElement);
        if (cached !== undefined) return cached;
        const chain = [];
        let cursor = startElement;
        let result = true;
        while (cursor) {
            const known = ancestorRenderableCache.get(cursor);
            if (known !== undefined) {
                result = known;
                break;
            }
            const style = win.getComputedStyle(cursor);
            if (style.display === 'none' || style.contentVisibility === 'hidden' || Number(style.opacity) === 0) {
                result = false;
                ancestorRenderableCache.set(cursor, false);
                break;
            }
            chain.push(cursor);
            cursor = cursor.parentElement;
        }
        for (let i = 0; i < chain.length; i += 1) {
            ancestorRenderableCache.set(chain[i], result);
        }
        return result;
    };
    const isElementEffectivelyVisible = (element) => {
        if (!element) return false;
        const cached = elementVisibleCache.get(element);
        if (cached !== undefined) return cached;
        const style = win.getComputedStyle(element);
        let visible = style.visibility === 'visible'
            && style.display !== 'none'
            && style.contentVisibility !== 'hidden'
            && Number(style.opacity) !== 0;
        if (visible) {
            visible = isAncestorChainRenderable(element.parentElement);
            ancestorRenderableCache.set(element, visible);
        } else if (style.display === 'none' || style.contentVisibility === 'hidden' || Number(style.opacity) === 0) {
            ancestorRenderableCache.set(element, false);
        }
        elementVisibleCache.set(element, visible);
        return visible;
    };
    const visiblePendingImageAnchor = (rect) => Number.isFinite(rect?.left)
        && Number.isFinite(rect?.top)
        && rect.left >= visibleBounds.left
        && rect.left < visibleBounds.right
        && rect.top >= visibleBounds.top
        && rect.top < visibleBounds.bottom;
    let hasPendingVisibleImage = false;
    let hasFailedVisibleImage = false;
    let hasVisibleHTMLImageFallback = false;
    let hasPendingVisibleSVGImage = false;
    for (let node = root; node; node = walker.nextNode()) {
        const text = node.nodeType === Node.TEXT_NODE || node.nodeType === Node.CDATA_SECTION_NODE;
        if (text ? !node.data.trim() : !unsegmentedMediaTags.has(node.localName)) continue;
        if (text) range.selectNodeContents(node);
        const rects = (text ? range : node).getClientRects();
        const isImage = !text && node.localName === 'img';
        const imageHasSource = isImage && hasHTMLImageSource(node);
        const pendingImage = isImage
            && (node.complete !== true || (node.naturalWidth <= 0 && !imageHasSource));
        const failedImage = isImage && imageHasSource
            && node.complete === true && node.naturalWidth <= 0;
        let intersectsVisibleBounds = false;
        let imageHasVisibleAnchor = false;
        const needsAnchorCheck = pendingImage || failedImage;
        for (let i = 0; i < rects.length; i += 1) {
            const rect = rects[i];
            if (!intersectsVisibleBounds && rectIntersectsBounds(rect, visibleBounds)) {
                intersectsVisibleBounds = true;
                break;
            }
            if (needsAnchorCheck && !imageHasVisibleAnchor && visiblePendingImageAnchor(rect)) {
                imageHasVisibleAnchor = true;
            }
        }
        // An intrinsic-size image can expose only its insertion point until it decodes.
        if (!intersectsVisibleBounds && needsAnchorCheck && !imageHasVisibleAnchor && rects.length === 0) {
            imageHasVisibleAnchor = visiblePendingImageAnchor(node.getBoundingClientRect());
        }
        if (!intersectsVisibleBounds && !imageHasVisibleAnchor) continue;

        const element = text ? node.parentElement : node;
        if (isElementEffectivelyVisible(element)) {
            if (text) return 'text';
            if (failedImage) {
                hasFailedVisibleImage = true;
                const hasFallback = !!node.alt?.trim()
                    || node.hasAttribute('width') || node.hasAttribute('height')
                    || !!node.style?.width || !!node.style?.height;
                if (hasFallback) {
                    hasVisibleHTMLImageFallback = true;
                } else {
                    failedVisibleHTMLImages.push({
                        image: node,
                        href: visibleHTMLImageResourceKey(node),
                        kind: 'html',
                    });
                }
                continue;
            }
            if (pendingImage) {
                hasPendingVisibleImage = true;
                continue;
            }
            if (node.localName === 'image' && node.namespaceURI === 'http://www.w3.org/2000/svg') {
                const resourceKey = visibleSVGImageResourceKey(node);
                const readiness = visibleSVGImageReadiness(node);
                if (resourceKey && (
                    decodedVisibleSVGImageSources.get(node) === resourceKey
                    || (typeof node.decode !== 'function' && readiness?.status === 'loaded')
                )) return 'media';
                if (resourceKey && readiness?.status === 'error') {
                    failedVisibleSVGImages.push({ image: node, href: resourceKey });
                    continue;
                }
                hasPendingVisibleSVGImage = true;
                pendingVisibleSVGImages.push(node);
                continue;
            }
            return 'media';
        }
    }
    if (hasPendingVisibleImage || hasPendingVisibleSVGImage) return 'pending-image';
    if (hasVisibleHTMLImageFallback) return 'media';
    if (failedVisibleSVGImages.length) return 'failed-svg-image';
    if (failedVisibleHTMLImages.length) return 'failed-html-image';
    return hasFailedVisibleImage ? 'media' : null;
};

const visibleRenderableContentStateForDocument = (doc, visibleSegmentsResult = null, reader = null) => {
    const textState = visibleJapaneseTextStateForVisibleSegmentsResult(visibleSegmentsResult);
    const pendingVisibleSVGImages = [];
    const failedVisibleSVGImages = [];
    const failedVisibleHTMLImages = [];
    const unsegmentedKind = textState.hasVisibleJapaneseText
        ? null : visibleUnsegmentedContentKind(
            doc, pendingVisibleSVGImages, failedVisibleSVGImages, failedVisibleHTMLImages
        );
    const hasVisibleMedia = unsegmentedKind === 'media';
    const hasVisibleRecovery = hasCurrentSVGImageFailureRecovery(doc, reader);
    return {
        ...textState,
        hasPendingVisibleImage: unsegmentedKind === 'pending-image',
        pendingVisibleSVGImages,
        visibleSVGImagesToObserve: [
            ...pendingVisibleSVGImages,
            ...failedVisibleSVGImages.map(failure => failure.image),
        ],
        hasPendingVisibleSVGImage: pendingVisibleSVGImages.length + failedVisibleSVGImages.length > 0,
        failedVisibleSVGImages,
        failedVisibleHTMLImages,
        hasTerminalVisibleSVGFailure: unsegmentedKind === 'failed-svg-image',
        hasTerminalVisibleHTMLImageFailure: unsegmentedKind === 'failed-html-image',
        hasVisibleMedia,
        hasVisibleRecovery,
        hasVisibleSingleMedia: hasVisibleMedia
            && doc.body?.classList.contains('reader-is-single-media-element-without-text') === true,
        hasRenderableContent: textState.hasVisibleJapaneseText
            || unsegmentedKind === 'text' || hasVisibleMedia || hasVisibleRecovery,
    };
};

const getVisibleJapaneseTextStateForRenderer = (renderer, visibleRange = null, visibleSegmentsResult = null) => {
    if (visibleSegmentsResult) {
        return visibleJapaneseTextStateForVisibleSegmentsResult(visibleSegmentsResult);
    }
    if (globalThis.__manabiAvoidVisibleSegmentCollectionForProgress !== false) {
        return {
            hasVisibleJapaneseText: false,
            visibleSegmentCount: 0,
            observedSegmentCount: 0,
        };
    }
    const activeContents = activeRendererContentsForLookup(renderer);
    let observedSegmentCount = 0;
    let visibleSegmentCount = 0;

    for (const content of activeContents) {
        const doc = content?.doc || content?.document || null;
        if (!doc?.querySelectorAll) { continue; }
        const contentVisibleRange = visibleRange?.commonAncestorContainer?.ownerDocument === doc
            || visibleRange?.startContainer?.ownerDocument === doc
            || visibleRange?.endContainer?.ownerDocument === doc
            ? visibleRange
            : null;
        const visibleSegmentsResult = collectVisibleSegmentNodesFromRange(doc, contentVisibleRange);
        observedSegmentCount += visibleSegmentsResult.totalSegmentCount ?? 0;
        for (const item of visibleSegmentsResult.visibleSegments || []) {
            if ((item.node?.textContent || '').trim()) {
                visibleSegmentCount += 1;
            }
        }
    }

    return {
        hasVisibleJapaneseText: visibleSegmentCount > 0,
        visibleSegmentCount,
        observedSegmentCount,
    };
};

const manabiElementTextContainsJapanese = (element) => /[\u3040-\u30ff\u3400-\u9fff]/.test(element?.textContent ?? '');

const isManabiWhitespaceOnlyText = (value) => {
    const len = value.length;
    if (len === 0) return true;
    const first = value.charCodeAt(0);
    if (first > 32 && first < 160) return false;
    return /^\s*$/.test(value);
};

const compactManabiSegmentSubtree = (container, isWhitespaceStripContainer, isInlineTrimContainer) => {
    for (let node = container.firstChild; node;) {
        const next = node.nextSibling;
        if (node.nodeType === Node.TEXT_NODE) {
            const value = node.nodeValue ?? '';
            if (isWhitespaceStripContainer) {
                if (isManabiWhitespaceOnlyText(value)) {
                    node.remove();
                }
            } else if (isInlineTrimContainer && value.length > 0) {
                const first = value.charCodeAt(0);
                const last = value.charCodeAt(value.length - 1);
                if (first <= 32 || first >= 160 || last <= 32 || last >= 160) {
                    const trimmed = value.trim();
                    if (trimmed.length > 0 && trimmed !== value) {
                        node.nodeValue = trimmed;
                    }
                }
            }
        } else if (node.nodeType === Node.ELEMENT_NODE && node.firstChild) {
            const tag = node.localName || node.tagName?.toLowerCase?.() || '';
            compactManabiSegmentSubtree(
                node,
                tag === 'ruby',
                tag === 'm-t' || tag === 'rt'
            );
        }
        node = next;
    }
};

const normalizeManabiSegmentWhitespace = (doc) => {
    try {
        if (!doc?.body || isCacheWarmerDocument(doc)) return;
        const shouldRemoveInterSegmentWhitespace =
            doc.body.classList?.contains?.('reader-vertical-writing') === true
            && doc.body.dataset?.isEbook === 'true';
        const shouldCompactIntraSegmentWhitespace =
            doc.body.dataset?.mnbSegmentWhitespaceCompacted !== 'true';
        if (!shouldRemoveInterSegmentWhitespace && !shouldCompactIntraSegmentWhitespace) return;
        const segments = doc.getElementsByTagName?.('m-m') ?? [];
        if (shouldRemoveInterSegmentWhitespace) {
            let cachedJapaneseElement = null;
            let cachedJapaneseResult = false;
            for (let index = 0; index < segments.length; index += 1) {
                const previous = segments[index];
                let sibling = previous.nextSibling;
                if (!sibling || sibling.nodeType === Node.ELEMENT_NODE) continue;
                let removableNodes = null;
                let gapContainsText = false;
                while (sibling && sibling.nodeType !== Node.ELEMENT_NODE) {
                    if (sibling.nodeType === Node.TEXT_NODE) {
                        const value = sibling.nodeValue ?? '';
                        if (value.length > 0 && !isManabiWhitespaceOnlyText(value)) {
                            gapContainsText = true;
                            break;
                        }
                        if (value.length > 0) {
                            if (removableNodes === null) removableNodes = [sibling];
                            else removableNodes.push(sibling);
                        }
                    }
                    sibling = sibling.nextSibling;
                }
                if (gapContainsText || removableNodes === null || sibling?.tagName?.toLowerCase?.() !== 'm-m') continue;
                const previousHasJapanese = (previous === cachedJapaneseElement)
                    ? cachedJapaneseResult
                    : manabiElementTextContainsJapanese(previous);
                if (!previousHasJapanese) continue;
                const siblingHasJapanese = manabiElementTextContainsJapanese(sibling);
                cachedJapaneseElement = sibling;
                cachedJapaneseResult = siblingHasJapanese;
                if (!siblingHasJapanese) continue;
                for (const node of removableNodes) {
                    node.remove();
                }
            }
        }
        if (shouldCompactIntraSegmentWhitespace) {
            for (let index = 0; index < segments.length; index += 1) {
                compactManabiSegmentSubtree(segments[index], true, false);
            }
        }
    } catch (_error) {}
};


const isCacheWarmerDocument = (doc) => doc?.body?.dataset?.isCacheWarmer === 'true';

const beginForegroundCriticalSection = (reason = 'unspecified') => {
    globalThis.__manabiForegroundCriticalSectionSequence =
        (globalThis.__manabiForegroundCriticalSectionSequence ?? 0) + 1;
    const token = `foreground-${globalThis.__manabiForegroundCriticalSectionSequence}`;
    globalThis.__manabiForegroundCriticalSectionTokens ??= new Set();
    globalThis.__manabiForegroundCriticalSectionTokens.add(token);
    globalThis.__manabiForegroundCriticalSectionCount = globalThis.__manabiForegroundCriticalSectionTokens.size;
    manabiTimelineMark('foregroundCriticalSection.start', {
        reason,
        token,
        count: globalThis.__manabiForegroundCriticalSectionCount,
    });
    try {
        window.webkit?.messageHandlers?.ebookForegroundCriticalSection?.postMessage({
            phase: 'begin',
            reason,
            token,
            documentStartedAtMs: readerDocumentStartedAtMs(),
        });
    } catch (_error) {}
    return token;
};

const finishForegroundCriticalSection = (token, reason = 'unspecified') => {
    if (!token || !(globalThis.__manabiForegroundCriticalSectionTokens instanceof Set)) {
        return;
    }
    const didDelete = globalThis.__manabiForegroundCriticalSectionTokens.delete(token);
    globalThis.__manabiForegroundCriticalSectionCount = globalThis.__manabiForegroundCriticalSectionTokens.size;
    if (didDelete) {
        manabiTimelineMark('foregroundCriticalSection.finish', {
            reason,
            token,
            count: globalThis.__manabiForegroundCriticalSectionCount,
        });
        try {
            window.webkit?.messageHandlers?.ebookForegroundCriticalSection?.postMessage({
                phase: 'end',
                reason,
                token,
                documentStartedAtMs: readerDocumentStartedAtMs(),
            });
        } catch (_error) {}
    }
};

const classifySingleMediaDocumentForInitialLayout = (doc) => {
    const body = doc?.body;
    if (!body || body.dataset.mnbSingleMediaInitialLayoutChecked === 'true') return;
    body.dataset.mnbSingleMediaInitialLayoutChecked = 'true';
    if (body.dataset.mnbHasReaderSegments === 'true' || !hasSingleMediaWithoutText(body)) return;
    const htmlWritingMode = doc.defaultView?.getComputedStyle?.(doc.documentElement)?.writingMode || '';
    const bodyWritingMode = doc.defaultView?.getComputedStyle?.(body)?.writingMode || '';
    if (htmlWritingMode.startsWith('vertical') || bodyWritingMode.startsWith('vertical')) {
        body.classList.add('reader-vertical-writing');
    }
    body.classList.add('reader-is-single-media-element-without-text');
};

const ignoreNextIncomingHideNavigation = (_source) => {
    globalThis.__manabiIgnoreNextIncomingHideNavigationCount = 1;
};

const ignoreNextIncomingRevealNavigation = (_source) => {
    globalThis.__manabiIgnoreNextIncomingRevealNavigationCount = 1;
};

const postEbookNavigationVisibilityToNative = (shouldHide, source, details = {}) => {
    const requestedHide = !!shouldHide;
    try {
        window.webkit?.messageHandlers?.ebookNavigationVisibility?.postMessage?.({
            hideNavigationDueToScroll: requestedHide,
            source,
            ...details,
        });
        return true;
    } catch (_error) {
        return false;
    }
};

const recordPageTurnNavigationIntent = (direction, _source, _details = {}) => {
    const now = Date.now();
    if (direction === 'forward') {
        globalThis.__manabiLastForwardPageTurnHideAtMs = now;
    } else if (direction === 'backward') {
        globalThis.__manabiLastBackwardPageTurnRevealAtMs = now;
    }
};

const requestLookupCloseForPageMotion = (reason, _details = {}) => {
    try {
        postViewerTouchStart({
            touchedEntryWithElementId: null,
            wasAlreadySelected: false,
            lookupCloseReason: reason,
            touchstartAtMs: Date.now(),
        });
    } catch (_error) {}
};

const resolveFoliatePaginator = (view = null) => {
    const renderer = view?.renderer || null;
    if (renderer?.localName === 'foliate-paginator') return renderer;
    return renderer?.querySelector?.('foliate-paginator')
        || view?.shadowRoot?.querySelector?.('foliate-paginator')
        || null;
};

const runWithNavigationIntent = async (intent, operation, { timeoutMs = null } = {}) => {
    const navigationIntent = beginNavigationIntent(intent);
    let timeoutHandle = null;
    try {
        const operationPromise = Promise.resolve().then(operation);
        if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
            return await operationPromise;
        }
        const timeoutPromise = new Promise((_, reject) => {
            timeoutHandle = setTimeout(() => {
                reject(new Error(`Timed out after ${timeoutMs}ms`));
            }, timeoutMs);
        });
        return await Promise.race([
            operationPromise,
            timeoutPromise,
        ]);
    } finally {
        if (timeoutHandle !== null) {
            clearTimeout(timeoutHandle);
        }
        navigationIntent.release();
    }
};

const getLoadedEbookDocuments = (explicitDoc = null) => {
    const docs = [];
    const addDoc = (doc) => {
        if (!doc || doc === document || docs.includes(doc)) return;
        docs.push(doc);
    };
    addDoc(explicitDoc);
    try {
        const contents = globalThis.reader?.view?.renderer?.getContents?.() || [];
        for (const content of contents) {
            addDoc(content?.doc ?? content?.document ?? null);
        }
    } catch {}
    return docs;
};

const applyNavigationHiddenVisualStateToEbookBody = (body, hidden, options = {}) => {
    if (!body?.style) return false;
    const reason = typeof options?.reason === 'string' ? options.reason : 'unknown';
    const refreshPaint = options?.refreshPaint !== false;
    const isPageTurnNavigationState = reason.includes('page-turn') || reason.includes('relocate.page');
    const previousHidden = typeof body.__manabiNavigationHiddenDueToScroll === 'boolean'
        ? body.__manabiNavigationHiddenDueToScroll
        : null;
    const nextHidden = !!hidden;
    let changed = previousHidden !== nextHidden;
    const immediate = isPageTurnNavigationState && options.deferUntilHydration !== true;
    const pending = body.__manabiPendingEbookNavigationTransition;
    const navigationPaintID = options.navigationPaintID;
    const replacesStage = pending && isPageTurnNavigationState
        && navigationPaintID != null && pending.navigationPaintID !== navigationPaintID;
    // A scheduled commit is still painting its source until the chapter
    // reports the final frame. An echo cannot advance that paint boundary.
    const paintedHidden = pending?.toHidden === previousHidden ? pending.fromHidden : previousHidden;
    const needsTransition = isPageTurnNavigationState && changed
        && typeof paintedHidden === 'boolean' && paintedHidden !== nextHidden;
    if (immediate || changed || replacesStage) {
        pending?.cancel?.();
        body.__manabiPendingEbookNavigationTransition = null;
        body.__manabiPreviousNavigationHiddenDueToScroll = needsTransition ? paintedHidden : nextHidden;
    }
    body.__manabiNavigationHiddenDueToScroll = nextHidden;
    // Keep bookkeeping on the body object rather than in attributes or classes.
    // Either DOM mutation makes WebKit reconsider broad body selectors across the
    // whole chapter; only visible painted segments need the visual state.
    for (const className of ['nav-hidden', 'nav-hidden-due-to-scroll']) {
        if (body.classList?.contains?.(className)) {
            body.classList?.remove?.(className);
            changed = true;
        }
    }
    // Do not drive ebook highlight dimming by changing inherited custom
    // properties on the chapter body. Those variables are referenced by many
    // segment gradients and make WebKit recalculate styles across the whole
    // section on every page turn. Clear old values from previous builds, but
    // keep steady-state page-turn updates local to visible painted segments.
    for (const property of [
        '--mnb-highlight-fill-opacity',
        '--mnb-tracking-highlight-alpha',
        '--mnb-jlpt-underline-alpha',
        '--mnb-overlay-opacity',
        '--mnb-tracking-highlight-opacity',
    ]) {
        if (body.style.getPropertyValue(property)) {
            body.style.removeProperty(property);
            changed = true;
        }
    }
    const doc = body.ownerDocument;
    const frame = doc?.defaultView;
    const refresh = (cancelTransitionStage, snap = false) => {
        try {
            const result = frame?.manabi_refreshEbookTrackingPaintNavigationState?.(nextHidden, {
                source: reason,
                cancelTransitionStage,
                snap,
            });
            if (result?.mutatedCount > 0) {
                changed = true;
            }
        } catch (_error) {}
    };
    if (needsTransition) {
        let timer;
        const transition = {
            navigationPaintID,
            fromHidden: paintedHidden,
            toHidden: nextHidden,
            cancel: () => { if (timer != null) clearTimeout(timer); },
        };
        const finish = (snap) => {
            if (body.__manabiPendingEbookNavigationTransition !== transition) return;
            transition.cancel();
            body.__manabiPendingEbookNavigationTransition = null;
            if ((doc && doc.body !== body) || body.__manabiNavigationHiddenDueToScroll !== nextHidden) return;
            body.__manabiPreviousNavigationHiddenDueToScroll = nextHidden;
            if (snap) refresh(true, true);
            options.onPaint?.(nextHidden);
        };
        body.__manabiPendingEbookNavigationTransition = transition;
        try {
            // Stage before the HUD awaits progress. Hydration must see the
            // source opacity even if another status update gets there first.
            const stage = frame?.manabi_prepareEbookTrackingPaintNavigationTransition?.({
                fromHidden: paintedHidden,
                toHidden: nextHidden,
                reason,
                onCommit: () => finish(false),
            });
            if (stage?.staged) {
                transition.commit = () => {
                    if (body.__manabiPendingEbookNavigationTransition !== transition) return;
                    transition.commit = null;
                    try {
                        if (frame.manabi_commitEbookTrackingPaintNavigationTransition?.(stage.token)?.committed) return;
                    } catch (_error) {}
                    finish(true);
                };
                options.onPaint?.(paintedHidden);
                // A cancelled relocation can lose the hydration callback.
                if (typeof setTimeout === 'function') timer = setTimeout(() => finish(true), 1000);
                if (immediate) transition.commit();
                return true;
            }
        } catch (_error) {}
        finish(true);
    } else if (immediate || replacesStage || (previousHidden !== null && previousHidden !== nextHidden)) {
        refresh(true, !!pending && isPageTurnNavigationState);
        options.onPaint?.(nextHidden);
    } else if (refreshPaint && !body.__manabiPendingEbookNavigationTransition) {
        refresh(false);
    }
    return changed;
};

const applyNavigationHiddenStateToEbookDocument = (doc, reason = 'unknown') => {
    const body = doc?.body;
    if (!body || doc === document) {
        return {
            applied: false,
            reason: body ? 'outer-document' : 'missing-body',
        };
    }
    const hidden = globalThis.reader?.navHUD?.hideNavigationDueToScroll === true;
    const changed = applyNavigationHiddenVisualStateToEbookBody(body, hidden, { reason });
    return {
        applied: true,
        hidden,
        changed,
        mode: 'visual-vars',
    };
};

window.manabiApplyNavigationHiddenStateToEbookDocument = (reason = 'manual', explicitDoc = null) => {
    const docs = getLoadedEbookDocuments(explicitDoc);
    let appliedCount = 0;
    for (const doc of docs) {
        if (applyNavigationHiddenStateToEbookDocument(doc, reason).applied) {
            appliedCount += 1;
        }
    }
    return {
        documentCount: docs.length,
        appliedCount,
    };
};

window.manabiForwardReaderFontToEbookDocuments = (reason = 'manual', explicitDoc = null) => {
    const docs = getLoadedEbookDocuments(explicitDoc);
    const sourceFontStyle = document.getElementById('mnb-custom-fonts-inline')
        || docs.map((doc) => doc?.getElementById?.('mnb-custom-fonts-inline')).find(Boolean)
        || null;
    const forwardedCount = forwardCustomReaderFontStyleToDocuments(sourceFontStyle, docs, reason);
    return {
        documentCount: docs.length,
        forwardedCount,
        outerHasCustomFontStyle: !!sourceFontStyle,
    };
};

const normalizeReaderPresentationState = (settings = null) => {
    if (!settings || typeof settings !== 'object') return null;
    const colorScheme = settings.colorScheme === 'dark' || settings.colorScheme === 'light'
        ? settings.colorScheme
        : null;
    const readerFontSize = Number(settings.readerFontSize);
    const resolvedFontSize = Number.isFinite(readerFontSize) && readerFontSize > 0
        ? readerFontSize
        : null;
    const readerContentRTSize = Number(settings.readerContentRTSize);
    const resolvedRTSize = Number.isFinite(readerContentRTSize) && readerContentRTSize > 0
        ? readerContentRTSize
        : (resolvedFontSize ? resolvedFontSize * 0.46 : null);
    const lightModeTheme = typeof settings.lightModeTheme === 'string' && settings.lightModeTheme.length > 0
        ? settings.lightModeTheme
        : null;
    const darkModeTheme = typeof settings.darkModeTheme === 'string' && settings.darkModeTheme.length > 0
        ? settings.darkModeTheme
        : null;
    const maxWidthOverride = typeof settings.maxWidthOverride === 'string' && settings.maxWidthOverride.length > 0
        ? settings.maxWidthOverride
        : null;
    const writingDirection = normalizeBookWritingDirection(settings.writingDirection);
    return {
        colorScheme,
        lightModeTheme,
        darkModeTheme,
        readerFontSize: resolvedFontSize,
        readerContentRTSize: resolvedRTSize,
        readerFontSizeCSS: resolvedFontSize ? `${resolvedFontSize}px` : null,
        readerContentRTSizeCSS: resolvedRTSize ? `${resolvedRTSize}px` : null,
        readerBoldText: settings.readerBoldText === true,
        maxWidthOverride,
        writingDirection,
    };
};

const applyReaderPresentationStateToDocument = (doc, settings, reason = 'unknown') => {
    const normalized = normalizeReaderPresentationState(settings);
    const body = doc?.body;
    if (!normalized || !body) return false;
    const root = doc.documentElement;
    const signature = JSON.stringify(normalized);
    if (body.dataset.mnbReaderPresentationStateSignature === signature) {
        return false;
    }
    if (normalized.colorScheme) {
        body.dataset.mnbColorScheme = normalized.colorScheme;
        root?.style?.setProperty?.('color-scheme', normalized.colorScheme);
        body.style?.setProperty?.('color-scheme', normalized.colorScheme);
    }
    if (normalized.lightModeTheme) {
        body.dataset.mnbLightTheme = normalized.lightModeTheme;
    }
    if (normalized.darkModeTheme) {
        body.dataset.mnbDarkTheme = normalized.darkModeTheme;
    }
    if (normalized.readerFontSizeCSS) {
        body.style.setProperty('font-size', normalized.readerFontSizeCSS);
        body.style.setProperty('--mnb-reader-content-font-size', normalized.readerFontSizeCSS);
        root?.style?.setProperty?.('--mnb-reader-content-font-size', normalized.readerFontSizeCSS);
    }
    if (normalized.readerContentRTSizeCSS) {
        body.style.setProperty('--mnb-reader-content-rt-size', normalized.readerContentRTSizeCSS);
        root?.style?.setProperty?.('--mnb-reader-content-rt-size', normalized.readerContentRTSizeCSS);
    }
    if (normalized.readerBoldText) {
        body.style.setProperty('font-weight', '600');
    } else {
        body.style.removeProperty('font-weight');
    }
    if (normalized.maxWidthOverride) {
        body.style.setProperty('--mnb-reader-max-width-override', normalized.maxWidthOverride);
        root?.style?.setProperty?.('--mnb-reader-max-width-override', normalized.maxWidthOverride);
    }
    body.dataset.mnbReaderPresentationStateSignature = signature;
    body.dataset.mnbReaderPresentationStateReason = reason;
    return true;
};

// Processed EPUB HTML is cached independently of user preferences. Copy only
// geometry-affecting text settings before Foliate columnizes the child. Paint
// and UI settings stay with the later native refresh because some have
// imperative side effects beyond updating their dataset value.
const ebookLayoutSettingDatasetKeys = Object.freeze([
    'mnbFuriganaEnabled',
    'mnbFuriganaOriginalOnly',
    'mnbRomajiModeEnabled',
    'mnbFamiliarFuriganaEnabled',
    'mnbLearningFuriganaEnabled',
    'mnbKnownFuriganaEnabled',
]);

const applyLayoutSettingsToEbookDocument = (doc) => {
    const sourceDataset = document.body?.dataset;
    const targetDataset = doc?.body?.dataset;
    if (!sourceDataset || !targetDataset || doc === document) {
        return false;
    }
    let changed = false;
    for (const key of ebookLayoutSettingDatasetKeys) {
        const value = sourceDataset[key];
        if (value === undefined || targetDataset[key] === value) {
            continue;
        }
        targetDataset[key] = value;
        changed = true;
    }
    return changed;
};

const installReaderPresentationState = (settings = null, reason = 'unknown') => {
    const normalized = normalizeReaderPresentationState(settings);
    if (!normalized) return null;
    globalThis.__manabiReaderPresentationState = normalized;
    if (normalized.colorScheme) globalThis.manabiReaderColorScheme = normalized.colorScheme;
    if (normalized.lightModeTheme) globalThis.manabiReaderLightModeTheme = normalized.lightModeTheme;
    if (normalized.darkModeTheme) globalThis.manabiReaderDarkModeTheme = normalized.darkModeTheme;
    if (normalized.readerFontSizeCSS) globalThis.manabiReaderFontSizeCSS = normalized.readerFontSizeCSS;
    if (normalized.maxWidthOverride) globalThis.manabiReaderMaxWidthOverride = normalized.maxWidthOverride;
    if (normalized.writingDirection) globalThis.__manabiEbookViewerWritingDirection = normalized.writingDirection;
    if (applyReaderPresentationStateToDocument(document, normalized, reason)) {
        window.manabiInvalidateEBookSlideSnapshots?.(`presentation:${reason}`, true);
    }
    return normalized;
};

const liveProcessedSectionHrefSet = () => {
    if (!(globalThis.__manabiLiveProcessedSectionHrefs instanceof Set)) {
        globalThis.__manabiLiveProcessedSectionHrefs = new Set();
    }
    return globalThis.__manabiLiveProcessedSectionHrefs;
};

const liveSettledSectionHrefSet = () => {
    if (!(globalThis.__manabiLiveSettledSectionHrefs instanceof Set)) {
        globalThis.__manabiLiveSettledSectionHrefs = new Set();
    }
    return globalThis.__manabiLiveSettledSectionHrefs;
};

const firstLiveSectionHref = () => {
    const normalizedHref = normalizeSpineStoragePath(globalThis.__manabiFirstLiveSectionHref ?? null);
    return normalizedHref || null;
};

window.manabi_recordLiveProcessedSection = (href) => {
    const normalizedHref = normalizeSpineStoragePath(href);
    if (!normalizedHref) return;
    const processedSet = liveProcessedSectionHrefSet();
    processedSet.add(normalizedHref);
    if (globalThis.__manabiInitialForegroundNextSectionPending && processedSet.size >= 2) {
        globalThis.__manabiInitialForegroundNextSectionPending = false;
    }
};

window.manabi_recordLiveSettledSection = (href) => {
    const normalizedHref = normalizeSpineStoragePath(href);
    if (!normalizedHref) return;
    const settledSet = liveSettledSectionHrefSet();
    settledSet.add(normalizedHref);
};

window.manabi_syncLiveSettledSections = (payload = {}) => {
    const rawHrefs =
        (Array.isArray(payload.hrefs) && payload.hrefs)
        || (Array.isArray(payload.settledSectionHrefs) && payload.settledSectionHrefs)
        || [];
    const nextSettledSectionHrefs = Array.from(new Set(
        rawHrefs.map((href) => normalizeSpineStoragePath(href)).filter(Boolean)
    )).sort();
    globalThis.__manabiLiveProcessedSectionHrefs = new Set(nextSettledSectionHrefs);
    if (typeof payload.firstLiveHref === 'string' && payload.firstLiveHref.length > 0) {
        globalThis.__manabiFirstLiveSectionHref = normalizeSpineStoragePath(payload.firstLiveHref);
    }
};

const postOpenReaderGoToSheetRequest = (source, targetID = null, options = {}) => {
    const preserveHiddenNavigation = !!options.preserveHiddenNavigation;
    const preserveVisibleNavigation = !!options.preserveVisibleNavigation;
    try {
        window.webkit?.messageHandlers?.openReaderGoToSheet?.postMessage?.({
            source,
            targetID,
            preserveHiddenNavigation,
            preserveVisibleNavigation,
        });
    } catch {
    }
};

const flattenTOCEntries = (items, collector = []) => {
    if (!Array.isArray(items)) {
        return collector;
    }
    for (const item of items) {
        if (!item) {
            continue;
        }
        collector.push(item);
        if (Array.isArray(item.subitems) && item.subitems.length > 0) {
            flattenTOCEntries(item.subitems, collector);
        }
    }
    return collector;
};

const fallbackSectionTitle = (href, index) => {
    if (typeof href === 'string' && href) {
        const lastSegment = href.split('/').pop() || href;
        const withoutExtension = lastSegment.replace(/\.[^/.]+$/, '');
        if (/^title$/i.test(withoutExtension)) {
            return 'Title Page';
        }
        const prettified = withoutExtension
            .replace(/[_-]+/g, ' ')
            .replace(/\s+/g, ' ')
            .trim();
        if (prettified && !/^\d+$/.test(prettified)) {
            return prettified.replace(/\b\w/g, (char) => char.toUpperCase());
        }
    }
    return `Section ${index + 1}`;
};

const isLikelyMetadataSectionHref = (href) => {
    if (typeof href !== 'string' || !href) {
        return false;
    }
    const lastSegment = href.split('/').pop() || href;
    const withoutExtension = lastSegment.replace(/\.[^/.]+$/, '').trim();
    return /^(title|cover|nav|toc|contents?)$/i.test(withoutExtension);
};

const buildLinearSectionEntries = (book) => {
    const tocEntries = flattenTOCEntries(book?.toc ?? []);
    const tocTitleByHref = new Map();
    for (const entry of tocEntries) {
        const href = typeof entry?.href === 'string' ? entry.href : null;
        const title = typeof entry?.label === 'string' ? entry.label.trim() : '';
        const sectionHref = normalizeSpineHref(href);
        if (!sectionHref || !title || tocTitleByHref.has(sectionHref)) {
            continue;
        }
        tocTitleByHref.set(sectionHref, title);
    }
    const sectionEntries = Array.isArray(book?.sections)
        ? book.sections
            .filter((section) => section && section.linear !== 'no')
            .map((section, index) => {
                const storagePath = typeof section?.id === 'string' ? section.id : null;
                const href = typeof section?.href === 'string' ? section.href : storagePath;
                const title = href ? (tocTitleByHref.get(normalizeSpineHref(href))
                    ?? fallbackSectionTitle(storagePath ?? href, index)) : '';
                return href && title
                    ? {
                        href,
                        title,
                        pageNumber: null,
                    }
                    : null;
            })
            .filter(Boolean)
        : [];
    const contentSectionEntries = sectionEntries.filter(function(entry) { return !isLikelyMetadataSectionHref(entry?.href); });
    if (contentSectionEntries.length === 1) {
        const onlyContentSection = contentSectionEntries[0];
        if (onlyContentSection && /^Section \d+$/i.test(onlyContentSection.title)) {
            onlyContentSection.title = 'Main Content';
        }
    }
    return sectionEntries;
};

const buildLinearSectionStartPercentByHref = (book) => {
    const linearSections = Array.isArray(book?.sections)
        ? book.sections.filter((section) => section && section.linear !== 'no')
        : [];
    const totalSize = linearSections.reduce((sum, section) => {
        const size = Number(section?.size);
        return sum + (Number.isFinite(size) && size > 0 ? size : 0);
    }, 0);
    const startPercentByHref = new Map();
    let consumedSize = 0;
    for (const section of linearSections) {
        const href = typeof section?.href === 'string' ? section.href
            : (typeof section?.id === 'string' ? section.id : null);
        const normalizedHref = normalizeSpineHref(href);
        if (normalizedHref != null && !startPercentByHref.has(normalizedHref)) {
            const fraction = totalSize > 0 ? consumedSize / totalSize : 0;
            startPercentByHref.set(normalizedHref, safeRound(Math.max(0, Math.min(1, fraction)) * 100, 1));
        }
        const size = Number(section?.size);
        if (Number.isFinite(size) && size > 0) {
            consumedSize += size;
        }
    }
    return startPercentByHref;
};

const buildGoToSnapshotChapters = (book) => {
    const chapters = [];
    const seenHrefs = new Set();
    const tocEntries = flattenTOCEntries(book?.toc ?? []);
    for (const entry of tocEntries) {
        const href = typeof entry?.href === 'string' ? entry.href : null;
        const title = typeof entry?.label === 'string' ? entry.label.trim() : '';
        if (!href || !title || seenHrefs.has(href)) {
            continue;
        }
        seenHrefs.add(href);
        chapters.push({
            href,
            title,
            pageNumber: null,
        });
    }
    const sectionEntries = buildLinearSectionEntries(book);
    for (const entry of sectionEntries) {
        if (!entry?.href || !entry?.title || seenHrefs.has(entry.href)) {
            continue;
        }
        seenHrefs.add(entry.href);
        chapters.push(entry);
    }
    return chapters;
};

// Native warming and processing report raw archive identities. A literal '#'
// belongs to that identity; only navigation URI references contain fragments.
const normalizeSpineStoragePath = (path) => {
    if (typeof path !== 'string') return null;
    return path || null;
};

const normalizeSpineHref = (href) => {
    const trimmed = normalizeSpineStoragePath(href)?.trim();
    if (!trimmed) return null;
    const hashIndex = trimmed.indexOf('#');
    return hashIndex >= 0 ? trimmed.slice(0, hashIndex) : trimmed;
};

const injectBodyDatasetAttributes = (html, attributes) => {
    if (typeof html !== 'string' || !html.replace) {
        return html;
    }
    const entries = Object.entries(attributes)
        .filter(([, value]) => value !== undefined && value !== null && value !== '')
    if (entries.length === 0) {
        return html;
    }
    const escapeAttributeValue = (value) => String(value)
        .replace(/&/g, '&amp;')
        .replace(/"/g, '&quot;')
        .replace(/</g, '&lt;');
    const bodyTagMatch = html.match(/<body\b[^>]*>/i);
    if (!bodyTagMatch) {
        return html;
    }
    let bodyTag = bodyTagMatch[0];
    for (const [key, value] of entries) {
        const escapedValue = escapeAttributeValue(value);
        const escapedKey = String(key).replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
        const attributePattern = new RegExp(`\\s${escapedKey}(?:\\s*=\\s*(?:"[^"]*"|'[^']*'|[^\\s/>]*))?`, 'ig');
        bodyTag = bodyTag.replace(attributePattern, '');
        bodyTag = bodyTag.replace(/\s*(\/?>)$/, (_, close) => ` ${key}="${escapedValue}"${close}`);
    }
    return html.slice(0, bodyTagMatch.index) + bodyTag + html.slice(bodyTagMatch.index + bodyTagMatch[0].length);
};

const setNativeHideNavigationState = (shouldHide, source = 'native-bridge') => {
    const normalized = !!shouldHide;
    const body = document.body;
    if (body?.classList?.contains?.('nav-hidden')) {
        body.classList.remove('nav-hidden');
    }
    globalThis.reader?.navHUD?.setHideNavigationDueToScroll?.(normalized, source, {
        bridgeSource: source,
        bodyClassApplied: false,
    });
    return normalized;
};

window.manabiSetHideNavigationDueToScroll = (shouldHide, source = 'window.manabiSetHideNavigationDueToScroll') => {
    const requestedHide = !!shouldHide;
    if (requestedHide) {
        const ignoreCount = Number(globalThis.__manabiIgnoreNextIncomingHideNavigationCount || 0);
        if (ignoreCount > 0) {
            globalThis.__manabiIgnoreNextIncomingHideNavigationCount = ignoreCount - 1;
            return false;
        }
    } else {
        const now = Date.now();
        if (
            source === 'touchstartCallbackHandler.noElement.nativeToggle'
            || source?.startsWith?.('explicitReveal.')
        ) {
            globalThis.__manabiLastExplicitNavigationRevealAtMs = now;
        }
        const lastForwardPageTurnHideAtMs = Number(globalThis.__manabiLastForwardPageTurnHideAtMs || 0);
        const lastBackwardPageTurnRevealAtMs = Number(globalThis.__manabiLastBackwardPageTurnRevealAtMs || 0);
        const isStaleSwiftRevealAfterForwardPageTurn =
            source === 'swift.bindingPush'
            && lastForwardPageTurnHideAtMs > lastBackwardPageTurnRevealAtMs
            && now - lastForwardPageTurnHideAtMs < 1500
            && globalThis.reader?.navHUD?.hideNavigationDueToScroll === true;
        if (isStaleSwiftRevealAfterForwardPageTurn) {
            return true;
        }
        if (globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay === true) {
            return true;
        }
        const ignoreCount = Number(globalThis.__manabiIgnoreNextIncomingRevealNavigationCount || 0);
        if (ignoreCount > 0) {
            globalThis.__manabiIgnoreNextIncomingRevealNavigationCount = ignoreCount - 1;
            return true;
        }
    }
    const result = setNativeHideNavigationState(requestedHide, source);
    return result;
};

const isCompactNavigationSheetSidePaginationDisabled = () => {
    const detentKind = document.body?.dataset?.mnbCompactNavigationSheetDetentKind;
    // Compact ebook chrome reserves bottom space but does not cover the side page-turn chevrons.
    // Larger sheet states can cover reader content, so they still suppress side pagination.
    return document.body?.dataset?.mnbCompactNavigationSheetPresentedAsSheet === 'true'
        && detentKind !== 'zero'
        && detentKind !== 'compact'
        && detentKind !== 'compactMedia';
};

window.manabiSetCompactNavigationSheetDetentState = (state = {}) => {
    const presentedAsSheet = state?.presentedAsSheet === true || state?.presentedAsSheet === 'true';
    const semanticDetentKind = typeof state?.semanticDetentKind === 'string'
        ? state.semanticDetentKind
        : 'unknown';
    document.body.dataset.mnbCompactNavigationSheetPresentedAsSheet = presentedAsSheet ? 'true' : 'false';
    document.body.dataset.mnbCompactNavigationSheetDetentKind = semanticDetentKind;
    const sidePaginationDisabled = isCompactNavigationSheetSidePaginationDisabled();
    document.body.dataset.mnbCompactNavigationSheetSidePaginationDisabled = sidePaginationDisabled ? 'true' : 'false';
    void globalThis.reader?.updateNavButtons?.();
    return {
        presentedAsSheet,
        semanticDetentKind,
        sidePaginationDisabled,
    };
};

window.manabiSuppressLookupPagination = (durationMs) =>
    extendLookupPaginationSuppression(durationMs, { target: globalThis });

window.manabiSetLookupPresentationState = (options = {}) =>
    setLookupPresentationState({
        ...options,
        document,
        target: globalThis,
    });

const normalizeChromeInsetCSSValue = (value) => {
    if (typeof value === 'number' && Number.isFinite(value)) {
        return `${value}px`;
    }
    if (typeof value === 'string') {
        const trimmed = value.trim();
        return trimmed.length > 0 ? trimmed : '0px';
    }
    return '0px';
};

const parseChromeInsetPixelValue = (value) => {
    if (typeof value === 'number' && Number.isFinite(value)) {
        return value;
    }
    if (typeof value !== 'string') {
        return Number.NEGATIVE_INFINITY;
    }
    const trimmed = value.trim();
    if (trimmed.length === 0) {
        return Number.NEGATIVE_INFINITY;
    }
    const numeric = Number.parseFloat(trimmed);
    return Number.isFinite(numeric) ? numeric : Number.NEGATIVE_INFINITY;
};

const createDefaultChromeInsetState = () => ({
    obscuredTopInset: '0px',
    toolbarBottomOffset: '0px',
    obscuredBottomInset: '0px',
    source: 'default',
    revision: 0,
});

const normalizeChromeInsetState = (rawState, fallbackSource = 'unknown') => {
    const normalizedState = {
        obscuredTopInset: normalizeChromeInsetCSSValue(rawState?.obscuredTopInset),
        toolbarBottomOffset: normalizeChromeInsetCSSValue(rawState?.toolbarBottomOffset),
        obscuredBottomInset: normalizeChromeInsetCSSValue(rawState?.obscuredBottomInset),
        source: typeof rawState?.source === 'string' && rawState.source.trim().length > 0
            ? rawState.source.trim()
            : fallbackSource,
        revision: Number.isFinite(rawState?.revision)
            ? rawState.revision
            : null,
    };
    return normalizedState;
};

const getStoredChromeInsetState = () =>
    normalizeChromeInsetState(globalThis.__swiftUIWebViewObscuredInsets, 'stored');

const readChromeInsetStateFromWindow = (targetWindow, fallbackSource) => {
    try {
        if (!targetWindow) return null;
        return normalizeChromeInsetState(targetWindow.__swiftUIWebViewObscuredInsets, fallbackSource);
    } catch {
        return null;
    }
};

const readLastPositiveChromeInsetStateFromWindow = (targetWindow, fallbackSource) => {
    try {
        if (!targetWindow) return null;
        return normalizeChromeInsetState(targetWindow.__manabiLastPositiveChromeInsets, fallbackSource);
    } catch {
        return null;
    }
};

const getAncestorChromeInsetState = () => {
    const candidates = [];
    try {
        if (window.parent && window.parent !== window) {
            candidates.push(readChromeInsetStateFromWindow(window.parent, 'parent-stored'));
            candidates.push(readLastPositiveChromeInsetStateFromWindow(window.parent, 'parent-stored-positive'));
        }
    } catch {}
    try {
        if (window.top && window.top !== window.parent && window.top !== window) {
            candidates.push(readChromeInsetStateFromWindow(window.top, 'top-stored'));
            candidates.push(readLastPositiveChromeInsetStateFromWindow(window.top, 'top-stored-positive'));
        }
    } catch {}
    for (const candidate of candidates.filter(Boolean)) {
        if (
            parseChromeInsetPixelValue(candidate.obscuredTopInset) > 0 ||
            parseChromeInsetPixelValue(candidate.toolbarBottomOffset) > 0 ||
            parseChromeInsetPixelValue(candidate.obscuredBottomInset) > 0
        ) {
            return candidate;
        }
    }
    return null;
};

const getNextChromeInsetRevision = () => {
    const currentRevision = Number.isFinite(globalThis.__swiftUIWebViewObscuredInsetsRevision)
        ? globalThis.__swiftUIWebViewObscuredInsetsRevision
        : 0;
    const nextRevision = currentRevision + 1;
    globalThis.__swiftUIWebViewObscuredInsetsRevision = nextRevision;
    return nextRevision;
};

const applyResolvedChromeInsetState = (state) => {
    for (const target of [document.documentElement, document.body].filter(Boolean)) {
        target.style.setProperty('--mnb-reader-stage-top-inset', state.obscuredTopInset);
        target.style.removeProperty('--mnb-ebook-full-bleed-top-inset');
        target.style.setProperty('--mnb-toolbar-bottom-offset', state.toolbarBottomOffset);
    }
    const readerStage = document.getElementById('reader-stage');
    if (readerStage) {
        readerStage.style.top = state.obscuredTopInset;
        readerStage.style.bottom = 'var(--mnb-reader-stage-bottom-inset, 0px)';
    }
};

const applyStoredChromeInsets = (reason = 'unknown', incomingState = null) => {
    if (MANABI_DISABLE_DYNAMIC_CHROME_INSETS) {
        const nextState = {
            ...createDefaultChromeInsetState(),
            source: `${reason}:disabled`,
            revision: Number.isFinite(globalThis.__swiftUIWebViewObscuredInsetsRevision)
                ? globalThis.__swiftUIWebViewObscuredInsetsRevision
                : 0,
        };
        globalThis.__swiftUIWebViewObscuredInsets = nextState;
        applyResolvedChromeInsetState(nextState);
        return nextState;
    }

    const previousState = getStoredChromeInsetState();
    const ancestorPositiveState = getAncestorChromeInsetState();
    let nextState = incomingState
        ? normalizeChromeInsetState(incomingState, reason)
        : previousState;
    if (incomingState && incomingState.obscuredTopInset == null) {
        const preservedTop = parseChromeInsetPixelValue(previousState.obscuredTopInset) > 0
            ? previousState.obscuredTopInset
            : (globalThis.__manabiLastPositiveChromeInsets?.obscuredTopInset ?? null);
        if (preservedTop && parseChromeInsetPixelValue(preservedTop) > 0) {
            nextState = {
                ...nextState,
                obscuredTopInset: preservedTop,
            };
        }
    }

    if (!Number.isFinite(nextState.revision)) {
        nextState.revision = incomingState ? getNextChromeInsetRevision() : previousState.revision;
    } else {
        globalThis.__swiftUIWebViewObscuredInsetsRevision = Math.max(
            Number.isFinite(globalThis.__swiftUIWebViewObscuredInsetsRevision) ? globalThis.__swiftUIWebViewObscuredInsetsRevision : 0,
            nextState.revision,
        );
    }

    if (!incomingState && !Number.isFinite(nextState.revision)) {
        nextState = createDefaultChromeInsetState();
    }

    const shouldInheritPositiveAncestorState =
        !incomingState &&
        parseChromeInsetPixelValue(nextState.obscuredTopInset) === 0 &&
        parseChromeInsetPixelValue(nextState.toolbarBottomOffset) === 0 &&
        parseChromeInsetPixelValue(nextState.obscuredBottomInset) === 0 &&
        !!ancestorPositiveState &&
        (
            parseChromeInsetPixelValue(ancestorPositiveState.obscuredTopInset) > 0 ||
            parseChromeInsetPixelValue(ancestorPositiveState.toolbarBottomOffset) > 0 ||
            parseChromeInsetPixelValue(ancestorPositiveState.obscuredBottomInset) > 0
        );

    if (shouldInheritPositiveAncestorState) {
        nextState = {
            ...ancestorPositiveState,
            source: `${ancestorPositiveState.source}->inherited`,
        };
    }

    globalThis.__swiftUIWebViewObscuredInsets = nextState;
    if (
        parseChromeInsetPixelValue(nextState.obscuredTopInset) > 0 ||
        parseChromeInsetPixelValue(nextState.toolbarBottomOffset) > 0 ||
        parseChromeInsetPixelValue(nextState.obscuredBottomInset) > 0
    ) {
        globalThis.__manabiLastPositiveChromeInsets = nextState;
    }
    applyResolvedChromeInsetState(nextState);
    return nextState;
};

window.manabiApplyChromeInsets = (rawState, reason = 'window.manabiApplyChromeInsets') => {
    const nextState = applyStoredChromeInsets(reason, rawState);
    return nextState;
};

document.addEventListener('DOMContentLoaded', () => {
    applyStoredChromeInsets('dom-content-loaded');
});

window.addEventListener('load', () => {
    applyStoredChromeInsets('window-load');
});

const safeRound = (value, digits = 1) =>
    typeof value === 'number' && Number.isFinite(value)
        ? Number(value.toFixed(digits))
        : null;

const getAuthoritativeReaderFraction = ({ navHUD = null, detail = null, fallbackFraction = null } = {}) => {
    return getAuthoritativeReaderFractionDiagnostics({ navHUD, detail, fallbackFraction }).fraction;
};

const getAuthoritativeReaderFractionDiagnostics = ({ navHUD = null, detail = null, fallbackFraction = null } = {}) => {
    const primaryLabelFraction = navHUD?.lastPrimaryLabelDiagnostics?.fraction ?? null;
    if (typeof primaryLabelFraction === 'number' && Number.isFinite(primaryLabelFraction)) {
        return {
            fraction: Math.max(0, Math.min(1, primaryLabelFraction)),
            source: 'primary-label',
            primaryLabelFraction,
            scrubberFraction: null,
            fallbackFraction,
        };
    }
    const scrubberFraction = navHUD?.getScrubberFraction?.(detail ?? null) ?? null;
    if (typeof scrubberFraction === 'number' && Number.isFinite(scrubberFraction)) {
        return {
            fraction: Math.max(0, Math.min(1, scrubberFraction)),
            source: 'scrubber',
            primaryLabelFraction,
            scrubberFraction,
            fallbackFraction,
        };
    }
    if (typeof fallbackFraction === 'number' && Number.isFinite(fallbackFraction)) {
        return {
            fraction: Math.max(0, Math.min(1, fallbackFraction)),
            source: 'fallback',
            primaryLabelFraction,
            scrubberFraction,
            fallbackFraction,
        };
    }
    return {
        fraction: null,
        source: 'none',
        primaryLabelFraction,
        scrubberFraction,
        fallbackFraction,
    };
};

const performanceNowMs = () =>
    typeof performance !== 'undefined' && typeof performance.now === 'function'
        ? performance.now()
        : Date.now();

globalThis.__manabiPerformanceNowMs = performanceNowMs;
globalThis.__manabiSafeRound = safeRound;

const manabiSectionIndexFromLocation = (location) => (
    typeof location?.section?.current === 'number'
        ? location.section.current
        : (typeof location?.sectionIndex === 'number' ? location.sectionIndex : null)
);

const manabiFractionFromLocation = (location) => (
    typeof location?.fraction === 'number' && Number.isFinite(location.fraction)
        ? location.fraction
        : null
);

// A spine step counts OPF itemrefs, including missing manifest entries.
// Only the opened book can translate that step to a displayed section.
const resolveBookRestoreLocator = (view, saved) => {
    const locator = resolveRestoreLocator(saved);
    if (!Number.isInteger(locator.spineSectionIndex)
        || (locator.usesFraction && !view.isFixedLayout)) return locator;

    const index = view.resolveNavigation(saved.cfi.trim())?.index;
    const valid = Number.isInteger(index) && index >= 0 && index < view.book.sections.length;
    // Each fixed-layout spine item identifies an entire page. Its saved
    // completion is the end of that page, which can resolve to the next one.
    return {
        ...locator,
        spineSectionIndex: valid ? index : -1,
        usesFraction: false,
    };
};

const usesPaginatedRestoreGeometry = view => view.isFixedLayout
    || (view.renderer.localName === 'foliate-paginator' && !view.renderer.scrolled);

const restoreSectionStart = (view, index) => index < 0
    ? false
    : view.renderer.goTo({ index, anchor: 0 }, { requireNavigationReceipt: true });

const openFirstSection = view => {
    if (typeof view.renderer.firstSection === 'function') return view.renderer.firstSection();
    // Fixed-layout renderers only expose indexed navigation.
    return restoreSectionStart(view, view.book.sections.findIndex(section => section.linear !== 'no'));
};

// View publishes a new location object on each relocation. Only skip a duplicate
// restore while its original location is still current, without retaining a range.
const handledRestoreByLocation = new WeakMap();
const recordHandledRestore = (location, handled) => {
    if (location) handledRestoreByLocation.set(location, handled);
    globalThis.__manabiInitialRestoreHandled = handled;
};

const manabiCreateInitialRestoreResult = ({
    requestID = null,
    terminalState = 'noTarget',
    requestedLocator = null,
    resolvedLocator = null,
    requestedFraction = null,
    requestedCFI = null,
    location = null,
    navigationOk = null,
    reason = null,
    error = null,
    startedAt = null,
    handledFractionalCompletion = undefined,
    restorePrecision = null,
    restoreDegraded = null,
    fractionTolerance = null,
} = {}) => {
    const currentFraction = manabiFractionFromLocation(location);
    const currentSectionIndex = manabiSectionIndexFromLocation(location);
    const finiteRequestedFraction = Number.isFinite(requestedFraction) ? requestedFraction : null;
    const restoreSatisfied = terminalState === 'satisfied';
    return {
        requestID,
        terminalState,
        requestedLocator,
        resolvedLocator,
        requestedFraction: finiteRequestedFraction,
        currentFraction,
        fractionDelta: finiteRequestedFraction != null && typeof currentFraction === 'number'
            ? Math.abs(currentFraction - finiteRequestedFraction)
            : null,
        handledCFI: restoreSatisfied && typeof requestedCFI === 'string'
            ? requestedCFI
            : null,
        handledFractionalCompletion: restoreSatisfied
            ? (handledFractionalCompletion !== undefined
                ? handledFractionalCompletion
                : (finiteRequestedFraction != null ? finiteRequestedFraction : currentFraction))
            : null,
        currentSectionIndex,
        navigationOk,
        restoreSatisfied,
        restorePrecision,
        restoreDegraded,
        fractionTolerance,
        error,
        reason,
        elapsedMs: startedAt != null ? safeRound(performanceNowMs() - startedAt, 1) : null,
    };
};

const manabiPublishInitialRestoreResult = (result) => {
    globalThis.__manabiInitialRestoreResult = result;
    globalThis.__manabiRestoreDebugLog?.('ebook.initialRestore.terminalResult', {
        ...result,
        requestedFraction: result.requestedFraction != null ? safeRound(result.requestedFraction, 6) : null,
        currentFraction: result.currentFraction != null ? safeRound(result.currentFraction, 6) : null,
        fractionDelta: result.fractionDelta != null ? safeRound(result.fractionDelta, 6) : null,
        handledFractionalCompletion: result.handledFractionalCompletion != null ? safeRound(result.handledFractionalCompletion, 6) : null,
        restorePrecision: result.restorePrecision,
        restoreDegraded: result.restoreDegraded,
        fractionTolerance: result.fractionTolerance != null ? safeRound(result.fractionTolerance, 6) : null,
    });
    return result;
};

const MANABI_TIMELINE_SLOW_THRESHOLD_MS = 1000;
const manabiTimelineValue = value => {
    if (value == null) return 'nil';
    if (typeof value === 'number') return Number.isFinite(value) ? String(safeRound(value, 1)) : String(value);
    if (typeof value === 'boolean') return value ? 'true' : 'false';
    return String(value).replace(/\s+/g, ' ').slice(0, 96);
};
const manabiTimelinePayload = payload => Object.entries(payload || {})
    .filter(([, value]) => value !== undefined)
    .map(([key, value]) => `${key}=${manabiTimelineValue(value)}`)
    .join(' ');
const manabiTimelineShouldEmitMark = (event, payload = {}) => {
    if (globalThis.__manabiTimelineTraceAll === true) return true;
    if (payload?.force === true || payload?.error) return true;
    if (typeof payload?.elapsedMs === 'number') return payload.elapsedMs >= 50;
    const value = String(event || '');
    return value === 'longTask'
        || value.endsWith('.slow')
        || value.endsWith('.error')
        || value.endsWith('.cancel')
        || value.includes('resource.')
        || value.includes('watchdog')
        || value.startsWith('reader.')
        || value.startsWith('viewer.load')
        || value.startsWith('nativeResource.foreground');
};
const manabiTimelineMark = (event, payload = {}) => {
    const details = manabiTimelinePayload(payload);
    const label = details.length > 0 ? `MANABI ${event} ${details}` : `MANABI ${event}`;
    if (!manabiTimelineShouldEmitMark(event, payload)) {
        return label;
    }
    try {
        const eventRecord = {
            event,
            payload,
            label,
            atMs: safeRound(performanceNowMs(), 1),
        };
        const events = globalThis.__manabiTimelineEvents ||= [];
        events.push(eventRecord);
        if (events.length > 200) {
            events.splice(0, events.length - 200);
        }
    } catch (_error) {}
    try {
        performance?.mark?.(label);
    } catch (_error) {}
    return label;
};
const manabiTimelineMeasure = (event, startedAt, payload = {}, thresholdMs = MANABI_TIMELINE_SLOW_THRESHOLD_MS) => {
    const endedAt = performanceNowMs();
    const elapsedMs = endedAt - startedAt;
    if (elapsedMs < thresholdMs && globalThis.__manabiTimelineTraceAll !== true) {
        return elapsedMs;
    }
    const label = manabiTimelineMark(event, { ...payload, elapsedMs });
    try {
        performance?.measure?.(label, { start: startedAt, end: endedAt });
    } catch (_error) {}
    return elapsedMs;
};
globalThis.__manabiTimelineMark = manabiTimelineMark;
globalThis.__manabiTimelineMeasure = manabiTimelineMeasure;
const scheduleNextFrame = (callback) => {
    if (typeof requestAnimationFrame === 'function') {
        return requestAnimationFrame(callback);
    }
    if (typeof setTimeout === 'function') {
        return setTimeout(callback, 0);
    }
    callback();
    return 0;
};
const scheduleAfterNextFrame = (callback) => {
    const postFrameTask = () => {
        if (typeof MessageChannel === 'function') {
            const channel = new MessageChannel();
            channel.port1.onmessage = () => {
                channel.port1.onmessage = null;
                callback();
            };
            channel.port2.postMessage(undefined);
            return channel;
        }
        if (typeof setTimeout === 'function') {
            return setTimeout(callback, 0);
        }
        callback();
        return 0;
    };
    if (typeof requestAnimationFrame === 'function') {
        return requestAnimationFrame(postFrameTask);
    }
    return postFrameTask();
};

const isDocumentLike = (value) =>
    !!value
    && value.nodeType === 9
    && typeof value.querySelectorAll === 'function'
    && !!value.documentElement;

const visibleRangeForNavigationHUDDocument = (navHUD, doc) => {
    const range = navHUD?.lastRelocateDetail?.range ?? null;
    return range?.commonAncestorContainer?.ownerDocument === doc
        || range?.startContainer?.ownerDocument === doc
        || range?.endContainer?.ownerDocument === doc
        ? range
        : null;
};

const emptySegmentMetadataBootstrap = () => ({
    byID: new Map(),
    idsByEntryID: new Map(),
    hasEntryIDs: false,
    segments: [],
    aggregates: null,
    sentenceArchive: new Map(),
});

const mapLikeOrEmpty = (value) => (
    value && typeof value.get === 'function' && typeof value.keys === 'function'
        ? value
        : new Map()
);

const normalizeSegmentMetadataBootstrap = (bootstrap) => ({
    byID: mapLikeOrEmpty(bootstrap?.byID),
    idsByEntryID: mapLikeOrEmpty(bootstrap?.idsByEntryID),
    hasEntryIDs: bootstrap?.hasEntryIDs === true
        || (bootstrap?.idsByEntryID?.size ?? 0) > 0,
    segmentIDsBySentenceID: mapLikeOrEmpty(bootstrap?.segmentIDsBySentenceID),
    segmentIDsByParagraphID: mapLikeOrEmpty(bootstrap?.segmentIDsByParagraphID),
    segments: Array.isArray(bootstrap?.segments) ? bootstrap.segments : [],
    aggregates: bootstrap?.aggregates || null,
    sentenceArchive: mapLikeOrEmpty(bootstrap?.sentenceArchive),
});

const segmentMetadataBootstrap = (doc) => {
    if (!doc) {
        return emptySegmentMetadataBootstrap();
    }
    if (doc.body?.dataset?.isEbook === 'true' && typeof directSegmentMetadataBootstrap === 'function') {
        try {
            const directMetadata = normalizeSegmentMetadataBootstrap(directSegmentMetadataBootstrap(doc));
            if (directMetadata.byID.size > 0) {
                return directMetadata;
            }
        } catch (_error) {}
    }
    const readerBootstrap = doc.defaultView?.manabi_bootstrapSegmentMetadata;
    if (typeof readerBootstrap === 'function') {
        try {
            const readerMetadata = normalizeSegmentMetadataBootstrap(readerBootstrap(doc));
            if (readerMetadata.byID.size > 0) {
                return readerMetadata;
            }
        } catch (_error) {}
    }
    if (typeof directSegmentMetadataBootstrap !== 'function') {
        return emptySegmentMetadataBootstrap();
    }
    try {
        return normalizeSegmentMetadataBootstrap(directSegmentMetadataBootstrap(doc));
    } catch (_error) {
        return emptySegmentMetadataBootstrap();
    }
};

const segmentMetadataForNode = (segmentNode, bootstrap = null) => {
    if (!segmentNode) return null;
    const doc = segmentNode.ownerDocument || document;
    const resolvedBootstrap = bootstrap || segmentMetadataBootstrap(doc);
    const byID = resolvedBootstrap.byID;
    if (!byID || typeof byID.get !== 'function' || byID.size === 0) {
        return null;
    }
    const aliases = [];
    const addAlias = (identifier) => {
        if (typeof identifier !== 'string' || identifier.length === 0) return;
        if (!aliases.includes(identifier)) aliases.push(identifier);
    };
    addAlias(segmentNode.id);
    addAlias(segmentNode.getAttribute?.('id'));
    for (const alias of aliases) {
        const metadata = byID.get(alias);
        if (metadata) {
            return metadata;
        }
    }
    return null;
};

const segmentEntryIDsForNode = (segmentNode, kind = 'primary', bootstrap = null, metadata = null) => {
    const resolvedMetadata = metadata || segmentMetadataForNode(segmentNode, bootstrap);
    const jmdictEntryIds = Array.isArray(resolvedMetadata?.j) ? resolvedMetadata.j : [];
    const jmnedictEntryIds = Array.isArray(resolvedMetadata?.n) ? resolvedMetadata.n : [];
    if (kind === 'jmdict') return jmdictEntryIds;
    if (kind === 'jmnedict') return jmnedictEntryIds;
    return jmdictEntryIds.length ? jmdictEntryIds : jmnedictEntryIds;
};

const segmentEntryIDsForMetadata = (metadata, kind = 'primary') => {
    const jmdictEntryIds = Array.isArray(metadata?.j) ? metadata.j : [];
    const jmnedictEntryIds = Array.isArray(metadata?.n) ? metadata.n : [];
    if (kind === 'jmdict') return jmdictEntryIds;
    if (kind === 'jmnedict') return jmnedictEntryIds;
    return jmdictEntryIds.length ? jmdictEntryIds : jmnedictEntryIds;
};

const prepareVisibleSegmentItem = (item, bootstrap = null) => {
    const node = item?.node ?? null;
    if (!node) return item;
    const metadata = item.segmentMetadata || segmentMetadataForNode(node, bootstrap) || {};
    const jmdictEntryIDs = segmentEntryIDsForMetadata(metadata, 'jmdict');
    const jmnedictEntryIDs = segmentEntryIDsForMetadata(metadata, 'jmnedict');
    const primaryEntryIDs = jmdictEntryIDs.length ? jmdictEntryIDs : jmnedictEntryIDs;
    item.segmentMetadata = metadata;
    item.jmdictEntryIDs = jmdictEntryIDs;
    item.jmnedictEntryIDs = jmnedictEntryIDs;
    item.primaryEntryIDs = primaryEntryIDs;
    item.lookupIdentity = {
        jmdictEntryIDs,
        jmnedictEntryIDs,
        primaryEntryIDs,
        jmdictSearchString: typeof metadata.s === 'string' ? metadata.s : null,
        jmnedictSearchString: typeof metadata.ns === 'string' ? metadata.ns : null,
    };
    return item;
};

const prepareVisibleSegmentsResult = (visibleSegmentsResult, doc = null) => {
    const existingBootstrap = visibleSegmentsResult?.segmentMetadataBootstrap;
    const hasRealBootstrap = Boolean(existingBootstrap && existingBootstrap.renderabilityOnly !== true);
    if (visibleSegmentsResult?.preparedVisiblePayload === true && hasRealBootstrap) {
        return visibleSegmentsResult;
    }
    const visibleSegments = visibleSegmentsResult?.visibleSegments;
    if (!Array.isArray(visibleSegments) || visibleSegments.length === 0) {
        return visibleSegmentsResult;
    }
    const bootstrap = hasRealBootstrap
        ? existingBootstrap
        : segmentMetadataBootstrap(doc || visibleSegments[0]?.node?.ownerDocument);
    for (const item of visibleSegments) {
        prepareVisibleSegmentItem(item, bootstrap);
    }
    visibleSegmentsResult.segmentMetadataBootstrap = bootstrap;
    visibleSegmentsResult.preparedVisiblePayload = true;
    return visibleSegmentsResult;
};

const visibleSegmentPreparedEntrySignature = (visibleSegments = []) => (
    visibleSegments
        .map((item) => `${item?.node?.id || item?.segmentIdentifier || ''}:${(item?.primaryEntryIDs || []).join(',')}`)
        .join(';')
);

const normalizeArticleReadingProgress = (articleReadingProgress = {}) => ({
    sentenceIdentifiersRead: Array.isArray(articleReadingProgress?.sentenceIdentifiersRead)
        ? articleReadingProgress.sentenceIdentifiersRead
        : [],
    readSegmentIdentifiers: Array.isArray(articleReadingProgress?.readSegmentIdentifiers)
        ? articleReadingProgress.readSegmentIdentifiers
        : [],
    ownedManualSegmentIDs: Array.isArray(articleReadingProgress?.ownedManualSegmentIDs)
        ? articleReadingProgress.ownedManualSegmentIDs
        : [],
    ownedManualSentenceIDs: Array.isArray(articleReadingProgress?.ownedManualSentenceIDs)
        ? articleReadingProgress.ownedManualSentenceIDs
        : [],
    manualSupportRevision: typeof articleReadingProgress?.manualSupportRevision === 'string'
        && articleReadingProgress.manualSupportRevision.length > 0
        ? articleReadingProgress.manualSupportRevision
        : null,
    manualOverlayUnmarkEnabled: articleReadingProgress?.manualOverlayUnmarkEnabled === true,
    chapterReadStatusesByLocation: articleReadingProgress?.chapterReadStatusesByLocation
        && typeof articleReadingProgress.chapterReadStatusesByLocation === 'object'
        ? articleReadingProgress.chapterReadStatusesByLocation
        : null,
    articleSentenceCount: Number.isFinite(articleReadingProgress?.articleSentenceCount)
        ? articleReadingProgress.articleSentenceCount
        : null,
    articleMarkedAsFinished: !!articleReadingProgress?.articleMarkedAsFinished,
});

const sentenceIdentifierForNode = (sentenceNode) => {
    const sentenceIdentifier = sentenceNode?.getAttribute?.('sid');
    return typeof sentenceIdentifier === 'string' && sentenceIdentifier.length > 0
        ? sentenceIdentifier
        : null;
};

// Reader segment identity contract mirrors manabi_reader.js: the DOM id is compact
// and runtime-scoped, while sidecar sid is the durable content identity.
const segmentIdentityForNode = (segmentNode, bootstrap = null, metadata = null) => {
    metadata = metadata || segmentMetadataForNode(segmentNode, bootstrap);
    return ebookSegmentIdentity(segmentNode, metadata);
};

const segmentIdentifierForNode = (segmentNode, bootstrap = null, metadata = null) => {
    return segmentIdentityForNode(segmentNode, bootstrap, metadata).segmentIdentifier;
};

const segmentIdentifierAliasesForNode = (segmentNode, bootstrap = null, metadata = null) => {
    metadata = metadata || segmentMetadataForNode(segmentNode, bootstrap);
    return ebookSegmentIdentifierAliases(segmentNode, metadata);
};

const buildExampleSentenceForSegment = (segmentNode, bootstrap = null, metadata = null) => {
    const doc = segmentNode?.ownerDocument || document;
    const resolvedBootstrap = bootstrap || segmentMetadataBootstrap(doc);
    metadata = metadata || segmentMetadataForNode(segmentNode, resolvedBootstrap);
    const sentenceID = metadata?.sentenceID || null;
    const sidecarSentence = sentenceID
        ? resolvedBootstrap.sentenceArchive?.get?.(sentenceID)
        : null;
    return {
        sentenceHTML: sidecarSentence?.sentenceHTML ?? null,
        sentenceJMDictIDs: sidecarSentence?.sentenceJMDictIDs ?? null,
        vocabularyCandidateGroups:
            sidecarSentence?.vocabularyCandidateGroups ?? null,
    };
};

const rectHasPositiveFiniteSize = (rect) => {
    return Number.isFinite(rect?.left)
        && Number.isFinite(rect?.top)
        && Number.isFinite(rect?.right)
        && Number.isFinite(rect?.bottom)
        && Number.isFinite(rect?.width)
        && Number.isFinite(rect?.height)
        && rect.width > 0
        && rect.height > 0;
};

const rectIntersectsBounds = (rect, bounds) => {
    if (!rectHasPositiveFiniteSize(rect)
        || !Number.isFinite(bounds?.left)
        || !Number.isFinite(bounds?.top)
        || !Number.isFinite(bounds?.right)
        || !Number.isFinite(bounds?.bottom)) {
        return false;
    }
    return rect.right > bounds.left
        && rect.bottom > bounds.top
        && rect.left < bounds.right
        && rect.top < bounds.bottom;
};

const positiveBoundingClientRectForNode = (node) => {
    if (typeof node?.getBoundingClientRect !== 'function') {
        return null;
    }
    const rect = node.getBoundingClientRect();
    return rect && rect.width > 0 && rect.height > 0 ? rect : null;
};

const positiveClientRectsForNode = (node, {
    includeBoundingFallback = true,
} = {}) => {
    if (typeof node?.getClientRects === 'function') {
        const rects = Array.from(node.getClientRects()).filter((rect) => rect && rect.width > 0 && rect.height > 0);
        if (rects.length > 0) {
            return rects;
        }
    }
    if (!includeBoundingFallback) {
        return [];
    }
    const boundingRect = positiveBoundingClientRectForNode(node);
    return boundingRect ? [boundingRect] : [];
};

const visibleClientRectsForNode = (node, bounds, measuredBoundingRect = null) => {
    const clientRects = positiveClientRectsForNode(node, { includeBoundingFallback: false });
    const visibleRects = clientRects.filter((rect) => rectIntersectsBounds(rect, bounds));
    if (visibleRects.length > 0) {
        return visibleRects;
    }
    const boundingRect = measuredBoundingRect || positiveBoundingClientRectForNode(node);
    return rectIntersectsBounds(boundingRect, bounds) ? [boundingRect] : [];
};

const measuredVisibleRectsForSegmentNode = (segmentNode, visibleBounds, {
    assumeInVisibleRange = false,
    includeClientRects = true,
    measuredBoundingRect = null,
} = {}) => {
    if (includeClientRects) {
        const rects = assumeInVisibleRange
            ? positiveClientRectsForNode(segmentNode)
            : visibleClientRectsForNode(segmentNode, visibleBounds, measuredBoundingRect);
        return {
            rect: rects[0] ?? null,
            rects,
        };
    }
    const boundingRect = measuredBoundingRect || positiveBoundingClientRectForNode(segmentNode);
    const rect = (assumeInVisibleRange && !!boundingRect)
        || rectIntersectsBounds(boundingRect, visibleBounds)
        ? boundingRect
        : null;
    return {
        rect,
        rects: [],
    };
};

const viewportBoundsForReaderDocument = (doc) => {
    const frameElement = doc?.defaultView?.frameElement ?? null;
    if (frameElement instanceof HTMLIFrameElement) {
        const viewElement = frameElement.parentElement;
        const paginatorContainer = viewElement?.parentElement ?? null;
        const hasExpectedPaginatorContainer = paginatorContainer?.id === 'container';
        const containerRect = hasExpectedPaginatorContainer
            ? paginatorContainer.getBoundingClientRect()
            : null;
        const frameRect = frameElement.getBoundingClientRect();
        const hasGeometry = containerRect
            && frameRect
            && Number.isFinite(containerRect.width)
            && Number.isFinite(containerRect.height)
            && Number.isFinite(frameRect.left)
            && Number.isFinite(frameRect.top)
            && containerRect.width > 0
            && containerRect.height > 0;
        if (!hasGeometry) {
            return {
                viewportWidth: 0,
                viewportHeight: 0,
                viewportLeft: 0,
                viewportTop: 0,
                visibleBounds: null,
                frameRect,
                containerRect,
                hasExpectedPaginatorContainer,
            };
        }
        return {
            viewportWidth: containerRect.width,
            viewportHeight: containerRect.height,
            viewportLeft: containerRect.left,
            viewportTop: containerRect.top,
            visibleBounds: {
                left: containerRect.left - frameRect.left,
                top: containerRect.top - frameRect.top,
                right: containerRect.right - frameRect.left,
                bottom: containerRect.bottom - frameRect.top,
            },
            frameRect,
            containerRect,
            hasExpectedPaginatorContainer,
        };
    }
    const viewportWidth = doc?.documentElement?.clientWidth || doc?.defaultView?.innerWidth || 0;
    const viewportHeight = doc?.documentElement?.clientHeight || doc?.defaultView?.innerHeight || 0;
    return {
        viewportWidth,
        viewportHeight,
        viewportLeft: 0,
        viewportTop: 0,
        visibleBounds: {
            left: 0,
            top: 0,
            right: viewportWidth,
            bottom: viewportHeight,
        },
        frameRect: null,
        containerRect: null,
        hasExpectedPaginatorContainer: null,
    };
};

const segmentOrderCacheByDocument = new WeakMap();

const isEbookContentDocument = (doc) => {
    const href = doc?.location?.href || doc?.URL || '';
    return doc?.defaultView?.manabi_isEbook === true
        || doc?.body?.dataset?.isEbook === 'true'
        || typeof doc?.body?.dataset?.mnbSourceHref === 'string'
        || href.startsWith('blob:ebook://')
        || href.startsWith('ebook://');
};

const orderedSegmentNodesForDocument = (doc) => {
    const cached = segmentOrderCacheByDocument.get(doc);
    if (cached?.root === doc.body) {
        return cached;
    }
    const nodes = Array.from(doc.querySelectorAll?.('m-m') ?? []);
    const indexByNode = new Map();
    nodes.forEach((node, index) => {
        indexByNode.set(node, index);
    });
    const entry = {
        root: doc.body,
        nodes,
        indexByNode,
    };
    segmentOrderCacheByDocument.set(doc, entry);
    return entry;
};

const compareSegmentNodesInDocumentOrder = (first, second, indexByNode = null) => {
    if (!first || !second || first === second) return 0;
    const firstIndex = indexByNode?.get?.(first);
    const secondIndex = indexByNode?.get?.(second);
    if (Number.isFinite(firstIndex) && Number.isFinite(secondIndex)) {
        return firstIndex - secondIndex;
    }
    const position = first.compareDocumentPosition?.(second) ?? 0;
    if (position & Node.DOCUMENT_POSITION_PRECEDING) return 1;
    if (position & Node.DOCUMENT_POSITION_FOLLOWING) return -1;
    return 0;
};

const pageTurnSentinelSegmentSeedNodes = (doc, visibleSentinelIDs = null, margin = 8) => {
    if (!isDocumentLike(doc) || !Array.isArray(visibleSentinelIDs) || visibleSentinelIDs.length === 0) {
        return [];
    }
    const orderedSegments = orderedSegmentNodesForDocument(doc);
    const nodes = orderedSegments.nodes;
    if (!Array.isArray(nodes) || nodes.length === 0) {
        return [];
    }
    const sentinels = visibleSentinelIDs
        .map((id) => typeof id === 'string' && id.length > 0 ? doc.getElementById(id) : null)
        .filter((element) => element?.isConnected !== false);
    if (sentinels.length === 0) {
        return [];
    }
    const boundaryIndexes = [];
    for (const sentinel of sentinels) {
        let lastPrecedingIndex = null;
        let firstFollowingIndex = null;
        for (let index = 0; index < nodes.length; index += 1) {
            const segment = nodes[index];
            if (!segment) continue;
            if (segment.contains?.(sentinel)) {
                boundaryIndexes.push(index);
                lastPrecedingIndex = index;
                firstFollowingIndex = index;
                break;
            }
            const position = sentinel.compareDocumentPosition?.(segment) ?? 0;
            if (position & Node.DOCUMENT_POSITION_PRECEDING) {
                lastPrecedingIndex = index;
                continue;
            }
            if (position & Node.DOCUMENT_POSITION_FOLLOWING) {
                firstFollowingIndex = index;
                break;
            }
        }
        if (Number.isFinite(lastPrecedingIndex)) {
            boundaryIndexes.push(lastPrecedingIndex);
        }
        if (Number.isFinite(firstFollowingIndex)) {
            boundaryIndexes.push(firstFollowingIndex);
        }
    }
    if (boundaryIndexes.length === 0) {
        return [];
    }
    const normalizedMargin = Number.isFinite(margin) && margin > 0 ? Math.floor(margin) : 0;
    const start = Math.max(0, Math.min(...boundaryIndexes) - normalizedMargin);
    const end = Math.min(nodes.length - 1, Math.max(...boundaryIndexes) + normalizedMargin);
    const seedNodes = [];
    for (let index = start; index <= end; index += 1) {
        const node = nodes[index];
        if (node?.isConnected !== false) {
            seedNodes.push(node);
        }
    }
    return seedNodes;
};

const rangeBoundarySegmentIndex = (visibleRange, boundary, orderedSegments) => {
    const startElement = visibleRange.startContainer?.nodeType === Node.ELEMENT_NODE
        ? visibleRange.startContainer
        : visibleRange.startContainer?.parentElement;
    const endElement = visibleRange.endContainer?.nodeType === Node.ELEMENT_NODE
        ? visibleRange.endContainer
        : visibleRange.endContainer?.parentElement;
    const element = boundary === 'end' ? endElement : startElement;
    const directSegment = element?.closest?.(manabiReaderSegmentSelector);
    if (directSegment && orderedSegments.indexByNode.has(directSegment)) {
        return orderedSegments.indexByNode.get(directSegment);
    }
    const sentence = element?.closest?.(manabiReaderSentenceSelector);
    if (sentence?.nodeType === Node.ELEMENT_NODE) {
        const sentenceSegments = Array.from(sentence.querySelectorAll?.('m-m') ?? []);
        const segment = boundary === 'end'
            ? sentenceSegments[sentenceSegments.length - 1]
            : sentenceSegments[0];
        if (segment && orderedSegments.indexByNode.has(segment)) {
            return orderedSegments.indexByNode.get(segment);
        }
    }
    return null;
};

const collectSegmentNodesInVisibleRange = (visibleRange) => {
    const doc = visibleRange?.commonAncestorContainer?.ownerDocument
        || visibleRange?.startContainer?.ownerDocument
        || visibleRange?.endContainer?.ownerDocument
        || null;
    if (!doc || !visibleRange?.commonAncestorContainer) {
        return null;
    }
    const root = visibleRange.commonAncestorContainer?.nodeType === Node.ELEMENT_NODE
        ? visibleRange.commonAncestorContainer
        : visibleRange.commonAncestorContainer?.parentElement;
    if (!root) {
        return null;
    }
    const nodes = [];
    const appendSegment = (node) => {
        if (node?.nodeType !== Node.ELEMENT_NODE) return;
        if (node.matches?.(manabiReaderSegmentSelector)) {
            nodes.push(node);
        }
    };
    appendSegment(root);
    const walker = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT, {
        acceptNode(node) {
            if (node === root) return NodeFilter.FILTER_SKIP;
            try {
                return visibleRange.intersectsNode(node)
                    ? NodeFilter.FILTER_ACCEPT
                    : NodeFilter.FILTER_REJECT;
            } catch (_error) {
                return NodeFilter.FILTER_REJECT;
            }
        },
    });
    let current = walker.nextNode();
    while (current) {
        appendSegment(current);
        current = walker.nextNode();
    }
    return nodes.length > 0 ? nodes : null;
};

const isBroadEbookRangeRoot = (root, doc) => {
    if (!root || !isEbookContentDocument(doc)) {
        return false;
    }
    if (root === doc || root === doc.body || root === doc.documentElement) {
        return true;
    }
    const tagName = root?.tagName?.toLowerCase?.() ?? '';
    return tagName === 'body' || tagName === 'html';
};

let visibleSegmentCollectionNodeID = 1;
const visibleSegmentCollectionNodeIDs = new WeakMap();
const visibleSegmentCollectionNodeKey = (node) => {
    if (!node || (typeof node !== 'object' && typeof node !== 'function')) {
        return 'nil';
    }
    let key = visibleSegmentCollectionNodeIDs.get(node);
    if (!key) {
        key = visibleSegmentCollectionNodeID++;
        visibleSegmentCollectionNodeIDs.set(node, key);
    }
    return key;
};
const visibleRangeCollectionSignature = (visibleRange) => {
    if (!visibleRange || visibleRange.collapsed === true) {
        return visibleRange?.collapsed === true ? 'collapsed' : 'none';
    }
    return [
        visibleSegmentCollectionNodeKey(visibleRange.startContainer),
        visibleRange.startOffset ?? 0,
        visibleSegmentCollectionNodeKey(visibleRange.endContainer),
        visibleRange.endOffset ?? 0,
        visibleSegmentCollectionNodeKey(visibleRange.commonAncestorContainer),
    ].join(':');
};
const visibleBoundsCollectionSignature = (visibleBounds) => {
    if (!visibleBounds) return 'none';
    return [
        visibleBounds.left,
        visibleBounds.top,
        visibleBounds.right,
        visibleBounds.bottom,
        visibleBounds.width,
        visibleBounds.height,
    ].map((value) => Number.isFinite(value) ? Math.round(value) : 'nil').join(':');
};
const visibleSegmentCollectionCacheKey = (doc, visibleRange, visibleBounds, {
    includeClientRects = true,
    includeSegmentMetadata = true,
    viewportSampleDensity = null,
    minimumViewportSampleSegmentCount = 0,
    seedSegmentSignature = null,
    useOrderedDocumentWindow = false,
} = {}) => {
    const view = doc?.defaultView ?? null;
    return [
        view?.__manabiVisibleSegmentCollectionGeneration ?? 0,
        view?.__manabiReaderRenderToken ?? '',
        includeClientRects ? 'rects' : 'bounds',
        includeSegmentMetadata ? 'metadata' : 'runtime-identity',
        viewportSampleDensity || 'auto',
        minimumViewportSampleSegmentCount,
        seedSegmentSignature || 'no-seed',
        useOrderedDocumentWindow ? 'ordered-document-window' : 'no-ordered-document-window',
        visibleRangeCollectionSignature(visibleRange),
        visibleBoundsCollectionSignature(visibleBounds),
    ].join('|');
};
const shouldInvalidateVisibleSegmentGeometryForReason = (sourceReason = 'unspecified') => {
    const reason = String(sourceReason || 'unspecified');
    return reason === 'page-turn-start'
        || reason === 'page-turn-swipe-intent'
        || reason === 'document-load'
        || reason === 'font-family-change'
        || reason === 'font-family-change-child'
        || reason === 'font-size-change'
        || reason === 'font-size-change-child'
        || reason === 'layout-change'
        || reason === 'writing-direction-change'
        || reason.includes('resize')
        || reason.includes('orientation')
        || reason.includes('renderer.goTo')
        || reason.includes('renderer.relocate')
        || reason.includes('navigation');
};
const cachedVisibleSegmentCollection = (doc, key) => {
    if (!key || !doc?.__manabiVisibleSegmentCollectionCache) return null;
    const cache = doc.__manabiVisibleSegmentCollectionCache;
    return cache.key === key ? cache.result : null;
};
const cacheVisibleSegmentCollection = (doc, key, result) => {
    if (!key || !isDocumentLike(doc)) return;
    doc.__manabiVisibleSegmentCollectionCache = { key, result };
};
const collectViewportSampleSegmentNodes = (doc, visibleBounds, {
    sampleDensity = 'normal',
} = {}) => {
    if (!isDocumentLike(doc) || !visibleBounds) {
        return null;
    }
    const startedAt = performanceNowMs();
    const isEbookDoc = isEbookContentDocument(doc);
    if (isEbookDoc) {
        if (typeof doc.elementFromPoint !== 'function') {
            return null;
        }
    } else if (typeof doc.elementsFromPoint !== 'function') {
        return null;
    }
    const useMinimalSampling = sampleDensity === 'minimal';
    const useSparseSampling = sampleDensity === 'sparse' || useMinimalSampling;
    const useStatusSampling = sampleDensity === 'status';
    const xFractions = useMinimalSampling
        ? [0.25, 0.5, 0.75]
        : useSparseSampling
        ? [0.5]
        : (useStatusSampling && isEbookDoc
            ? [0.18, 0.38, 0.62, 0.82]
            : (isEbookDoc ? [0.12, 0.25, 0.38, 0.5, 0.62, 0.75, 0.88] : [0.08, 0.18, 0.28, 0.38, 0.5, 0.62, 0.72, 0.82, 0.92]));
    const yFractions = useSparseSampling
        ? [0.2, 0.5, 0.8]
        : (useStatusSampling && isEbookDoc
            ? [0.18, 0.5, 0.82]
            : (isEbookDoc ? [0.12, 0.28, 0.44, 0.6, 0.76, 0.92] : [0.1, 0.22, 0.34, 0.46, 0.58, 0.7, 0.82, 0.94]));
    const candidateSegments = [];
    const candidateLimit = useMinimalSampling ? 8 : (useSparseSampling ? 96 : (isEbookDoc ? 96 : 512));
    const seenSegments = new Set();
    const seenRoots = new Set();
    const left = Math.max(0, Math.floor(visibleBounds.left || 0));
    const top = Math.max(0, Math.floor(visibleBounds.top || 0));
    const right = Math.max(left, Math.ceil(visibleBounds.right || 0));
    const bottom = Math.max(top, Math.ceil(visibleBounds.bottom || 0));
    const width = right - left;
    const height = bottom - top;
    if (width <= 0 || height <= 0) {
        return null;
    }
    const appendSegment = (segment, { allowOverLimit = false } = {}) => {
        if (!allowOverLimit && candidateSegments.length >= candidateLimit) {
            return;
        }
        if (segment?.tagName?.toLowerCase?.() !== 'm-m' || seenSegments.has(segment)) {
            return;
        }
        seenSegments.add(segment);
        candidateSegments.push(segment);
    };
    const appendRootSegments = (root) => {
        if (!(root instanceof Element) || root === doc.body || root === doc.documentElement || seenRoots.has(root)) {
            return;
        }
        seenRoots.add(root);
        if (root.matches?.(manabiReaderSegmentSelector)) {
            appendSegment(root);
            return;
        }
        if (!root.matches?.('m-s, p, li, h1, h2, h3, h4, h5, h6, blockquote, figure')) {
            return;
        }
        for (const segment of root.querySelectorAll?.('m-m') ?? []) {
            appendSegment(segment);
            if (candidateSegments.length >= candidateLimit) {
                break;
            }
        }
    };
    const appendCaretSegment = (x, y) => {
        let node = null;
        try {
            node = doc.caretPositionFromPoint?.(x, y)?.offsetNode ?? null;
        } catch (_error) {}
        if (!node) {
            try {
                node = doc.caretRangeFromPoint?.(x, y)?.startContainer ?? null;
            } catch (_error) {}
        }
        const element = node?.nodeType === Node.ELEMENT_NODE
            ? node
            : node?.parentElement;
        appendSegment(element);
        appendSegment(element?.closest?.(manabiReaderSegmentSelector));
        appendRootSegments(element?.closest?.('m-s, p, li, h1, h2, h3, h4, h5, h6, blockquote, figure'));
    };
    let sampledPointCount = 0;
    let caretSampleCount = 0;
    for (const yFraction of yFractions) {
        const y = Math.min(bottom - 1, Math.max(top, Math.round(top + height * yFraction)));
        for (const xFraction of xFractions) {
            const x = Math.min(right - 1, Math.max(left, Math.round(left + width * xFraction)));
            sampledPointCount += 1;
            if (!isEbookDoc) {
                appendCaretSegment(x, y);
                caretSampleCount += 1;
            }
            const sampledElements = isEbookDoc
                ? [doc.elementFromPoint?.(x, y)].filter(Boolean)
                : (doc.elementsFromPoint(x, y) || []);
            for (const element of sampledElements) {
                appendSegment(element);
                appendSegment(element?.closest?.(manabiReaderSegmentSelector));
                if (!isEbookDoc) {
                    appendRootSegments(element?.closest?.('m-s, p, li, h1, h2, h3, h4, h5, h6, blockquote, figure'));
                }
                if (candidateSegments.length >= candidateLimit) {
                    break;
                }
            }
        }
    }
    let sampledSegmentIndexByNode = null;
    if (isEbookDoc && candidateSegments.length > 0 && !useMinimalSampling) {
        const orderedSegments = orderedSegmentNodesForDocument(doc);
        const allSegments = orderedSegments.nodes;
        const indexByNode = orderedSegments.indexByNode;
        sampledSegmentIndexByNode = indexByNode;
        const candidateExpansionLimit = candidateLimit + 48;
        const appendNearbySegment = (segment) => {
            if (candidateSegments.length >= candidateExpansionLimit) {
                return;
            }
            appendSegment(segment, { allowOverLimit: true });
        };
        const sampledIndexes = candidateSegments
            .map((segment) => indexByNode.get(segment))
            .filter((index) => Number.isFinite(index));
        if (sampledIndexes.length > 0) {
            const firstSampledIndex = Math.min(...sampledIndexes);
            const lastSampledIndex = Math.max(...sampledIndexes);
            const orderedWindowMargin = useStatusSampling ? 8 : 4;
            const windowStart = Math.max(0, firstSampledIndex - orderedWindowMargin);
            const windowEnd = Math.min(allSegments.length - 1, lastSampledIndex + orderedWindowMargin);
            for (let index = windowStart; index <= windowEnd; index += 1) {
                appendNearbySegment(allSegments[index] ?? null);
            }
            // On illustrated pages the sample grid can miss every line above
            // or below the art. Extend only through visible neighbors, under
            // the same per-page budget, using the existing segment order.
            const extendVisibleEdge = (start, step) => {
                for (let i = start; i >= 0 && i < allSegments.length
                    && candidateSegments.length < candidateExpansionLimit; i += step) {
                    const node = allSegments[i];
                    if (!rectIntersectsBounds(positiveBoundingClientRectForNode(node), visibleBounds)) break;
                    appendNearbySegment(node);
                }
            };
            extendVisibleEdge(windowStart - 1, -1);
            extendVisibleEdge(windowEnd + 1, 1);
        } else {
            for (const segment of [...candidateSegments]) {
                const index = indexByNode.get(segment);
                if (!Number.isFinite(index)) {
                    continue;
                }
                for (let offset = -2; offset <= 2; offset += 1) {
                    if (offset === 0) {
                        continue;
                    }
                    appendNearbySegment(allSegments[index + offset] ?? null);
                }
            }
        }
    }
    if (isEbookDoc && candidateSegments.length === 0 && !useMinimalSampling) {
        const orderedSegments = orderedSegmentNodesForDocument(doc);
        for (const segment of orderedSegments.nodes.slice(0, candidateLimit)) {
            appendSegment(segment);
        }
    }
    candidateSegments.sort((first, second) => compareSegmentNodesInDocumentOrder(first, second, sampledSegmentIndexByNode));
    manabiTimelineMeasure('visibleSegments.viewportSample', startedAt, {
        sampleDensity,
        sampledPointCount,
        caretSampleCount,
        rootCount: seenRoots.size,
        candidateCount: candidateSegments.length,
        nearbyExpansionEnabled: isEbookDoc,
    }, 20);
    return candidateSegments.length > 0 ? candidateSegments : null;
};

const measureVisibleSegmentsInWindow = (segmentNodes, visibleRange, visibleBounds, {
    assumeInVisibleRange = false,
    includeClientRects = true,
    bootstrap = null,
} = {}) => {
    const visibleSegments = [];
    let hiddenTooltipCount = 0;
    let missingIdentifierCount = 0;
    let outOfViewportCount = 0;
    let visibleRangeCheckCount = 0;
    let visibleRangeErrorCount = 0;
    let rectMeasureCount = 0;
    let rectMeasureElapsedMs = 0;
    let rangeCheckElapsedMs = 0;
    for (const segmentNode of segmentNodes) {
        if (segmentNode.closest('.tippy-box')) {
            hiddenTooltipCount += 1;
            continue;
        }
        const segmentMetadata = segmentMetadataForNode(segmentNode, bootstrap);
        const segmentIdentifier = segmentIdentifierForNode(segmentNode, bootstrap, segmentMetadata);
        if (!segmentIdentifier && bootstrap?.renderabilityOnly !== true) {
            missingIdentifierCount += 1;
            continue;
        }
        let isInVisibleRange = true;
        if (!assumeInVisibleRange) {
            const rangeStartedAt = performance.now();
            isInVisibleRange = false;
            try {
                visibleRangeCheckCount += 1;
                isInVisibleRange = visibleRange.intersectsNode(segmentNode);
                rangeCheckElapsedMs += performance.now() - rangeStartedAt;
            } catch (_error) {
                visibleRangeErrorCount += 1;
                rangeCheckElapsedMs += performance.now() - rangeStartedAt;
            }
        }
        if (!isInVisibleRange) {
            outOfViewportCount += 1;
            continue;
        }
        const rectStartedAt = performance.now();
        let measuredBoundingRect = null;
        if (!assumeInVisibleRange && !!visibleBounds) {
            measuredBoundingRect = positiveBoundingClientRectForNode(segmentNode);
            rectMeasureCount += 1;
            if (!rectIntersectsBounds(measuredBoundingRect, visibleBounds)) {
                rectMeasureElapsedMs += performance.now() - rectStartedAt;
                outOfViewportCount += 1;
                continue;
            }
        }
        const { rect, rects } = measuredVisibleRectsForSegmentNode(segmentNode, visibleBounds, {
            assumeInVisibleRange,
            includeClientRects,
            measuredBoundingRect,
        });
        if (!measuredBoundingRect) {
            rectMeasureCount += 1;
        }
        rectMeasureElapsedMs += performance.now() - rectStartedAt;
        if (!rect) {
            outOfViewportCount += 1;
            continue;
        }
        const sentenceNode = segmentNode.closest(manabiReaderSentenceSelector);
        visibleSegments.push({
            node: segmentNode,
            rect,
            rects,
            segmentIdentifier,
            segmentIdentifierAliases: segmentIdentifierAliasesForNode(segmentNode, bootstrap, segmentMetadata),
            sentenceIdentifier: sentenceIdentifierForNode(sentenceNode),
            segmentMetadata,
        });
    }
    return {
        visibleSegments,
        hiddenTooltipCount,
        missingIdentifierCount,
        outOfViewportCount,
        visibleRangeCheckCount,
        visibleRangeErrorCount,
        rectMeasureCount,
        rectMeasureElapsedMs,
        rangeCheckElapsedMs,
    };
};

const mergeMeasuredVisibleSegments = (baseSegments, measuredSegments) => {
    const mergedSegments = Array.isArray(baseSegments) ? [...baseSegments] : [];
    const seenNodes = new Set(mergedSegments.map(item => item?.node).filter(Boolean));
    let mergedCount = 0;
    for (const item of measuredSegments ?? []) {
        if (!item?.node || seenNodes.has(item.node)) {
            continue;
        }
        seenNodes.add(item.node);
        mergedSegments.push(item);
        mergedCount += 1;
    }
    mergedSegments.sort((first, second) => {
        const firstNode = first?.node ?? null;
        const secondNode = second?.node ?? null;
        if (!firstNode || !secondNode || firstNode === secondNode) return 0;
        const position = firstNode.compareDocumentPosition?.(secondNode) ?? 0;
        if (position & Node.DOCUMENT_POSITION_PRECEDING) return 1;
        if (position & Node.DOCUMENT_POSITION_FOLLOWING) return -1;
        return 0;
    });
    return { visibleSegments: mergedSegments, mergedCount };
};

const orderedSeedWindowForVisibleBounds = (segmentNodes, visibleBounds, {
    margin = 6,
    horizontalRTL = false,
    horizontalAxisPrimary = false,
} = {}) => {
    if (!Array.isArray(segmentNodes) || segmentNodes.length === 0 || !visibleBounds) {
        return null;
    }
    const rectCache = new Map();
    const rectByNode = new Map();
    let rectMeasureCount = 0;
    let rectMeasureElapsedMs = 0;
    let binaryProbeCount = 0;
    let forwardScanCount = 0;
    const positionCounts = {
        before: 0,
        intersects: 0,
        after: 0,
        unknown: 0,
    };
    const rectForIndex = (index) => {
        if (!Number.isFinite(index) || index < 0 || index >= segmentNodes.length) {
            return null;
        }
        if (rectCache.has(index)) {
            return rectCache.get(index);
        }
        const startedAt = performance.now();
        const rect = positiveBoundingClientRectForNode(segmentNodes[index]);
        rectMeasureElapsedMs += performance.now() - startedAt;
        rectMeasureCount += 1;
        rectCache.set(index, rect);
        if (segmentNodes[index]) {
            rectByNode.set(segmentNodes[index], rect);
        }
        return rect;
    };
    const positionForRect = (rect) => {
        if (!rect) return 'unknown';
        if (horizontalRTL) {
            if (rect.left >= visibleBounds.right) return 'before';
            if (rect.right <= visibleBounds.left) return 'after';
        } else {
            if (rect.right <= visibleBounds.left) return 'before';
            if (rect.left >= visibleBounds.right) return 'after';
        }
        if (!horizontalAxisPrimary) {
            if (rect.bottom <= visibleBounds.top) return 'before';
            if (rect.top >= visibleBounds.bottom) return 'after';
        }
        return 'intersects';
    };
    let low = 0;
    let high = segmentNodes.length - 1;
    let firstCandidateIndex = segmentNodes.length;
    while (low <= high) {
        const mid = Math.floor((low + high) / 2);
        const position = positionForRect(rectForIndex(mid));
        binaryProbeCount += 1;
        positionCounts[position] = (positionCounts[position] ?? 0) + 1;
        if (position === 'before') {
            low = mid + 1;
        } else {
            firstCandidateIndex = mid;
            high = mid - 1;
        }
    }
    if (firstCandidateIndex >= segmentNodes.length) {
        return {
            segmentNodes: [],
            rectCache,
            rectMeasureCount,
            rectMeasureElapsedMs,
            binaryProbeCount,
            forwardScanCount,
            firstCandidateIndex,
            firstAfterIndex: null,
            beforeProbeCount: positionCounts.before,
            intersectProbeCount: positionCounts.intersects,
            afterProbeCount: positionCounts.after,
            unknownProbeCount: positionCounts.unknown,
            windowStart: segmentNodes.length,
            windowEnd: segmentNodes.length - 1,
        };
    }
    const normalizedMargin = Number.isFinite(margin) && margin > 0 ? Math.floor(margin) : 0;
    let windowStart = Math.max(0, firstCandidateIndex - normalizedMargin);
    let scanEnd = firstCandidateIndex;
    while (scanEnd < segmentNodes.length) {
        const position = positionForRect(rectForIndex(scanEnd));
        forwardScanCount += 1;
        positionCounts[position] = (positionCounts[position] ?? 0) + 1;
        if (position === 'after') {
            break;
        }
        scanEnd += 1;
    }
    const windowEnd = Math.min(segmentNodes.length - 1, scanEnd + normalizedMargin);
    return {
        segmentNodes: segmentNodes.slice(windowStart, windowEnd + 1),
        rectCache,
        rectByNode,
        rectMeasureCount,
        rectMeasureElapsedMs,
        binaryProbeCount,
        forwardScanCount,
        firstCandidateIndex,
        firstAfterIndex: scanEnd < segmentNodes.length ? scanEnd : null,
        beforeProbeCount: positionCounts.before,
        intersectProbeCount: positionCounts.intersects,
        afterProbeCount: positionCounts.after,
        unknownProbeCount: positionCounts.unknown,
        windowStart,
        windowEnd,
    };
};

const collectExpandedRangeSegments = (doc, visibleRange, visibleBounds, {
    includeClientRects = true,
    bootstrap = null,
} = {}) => {
    if (!visibleRange || visibleRange.collapsed === true) {
        return null;
    }
    const isEbookDoc = isEbookContentDocument(doc);
    bootstrap = bootstrap || segmentMetadataBootstrap(doc);
    const rangeCommonAncestor = visibleRange.commonAncestorContainer?.nodeType === Node.ELEMENT_NODE
        ? visibleRange.commonAncestorContainer
        : visibleRange.commonAncestorContainer?.parentElement;
    const rangeSegmentNodes = isBroadEbookRangeRoot(rangeCommonAncestor, doc)
        ? null
        : collectSegmentNodesInVisibleRange(visibleRange);
    if (rangeSegmentNodes?.length > 0 && (!isEbookDoc || rangeSegmentNodes.length > 4)) {
        return {
            ...measureVisibleSegmentsInWindow(rangeSegmentNodes, visibleRange, visibleBounds, {
                assumeInVisibleRange: true,
                includeClientRects,
                bootstrap,
            }),
            segmentNodes: rangeSegmentNodes,
            segmentCandidateSource: 'sentinel-range',
            orderedSegmentCount: rangeSegmentNodes.length,
            boundedByWindow: true,
        };
    }
    const orderedSegments = orderedSegmentNodesForDocument(doc);
    const allSegmentNodes = orderedSegments.nodes;
    if (allSegmentNodes.length === 0) {
        return null;
    }
    const startIndex = rangeBoundarySegmentIndex(visibleRange, 'start', orderedSegments);
    const endIndex = rangeBoundarySegmentIndex(visibleRange, 'end', orderedSegments);
    if (!Number.isFinite(startIndex) && !Number.isFinite(endIndex)) {
        return null;
    }
    const anchorStart = Math.max(0, Math.min(startIndex ?? endIndex, endIndex ?? startIndex));
    const anchorEnd = Math.min(allSegmentNodes.length - 1, Math.max(startIndex ?? endIndex, endIndex ?? startIndex));
    if (isEbookDoc) {
        const rangeMargin = 12;
        const windowStart = Math.max(0, anchorStart - rangeMargin);
        const windowEnd = Math.min(allSegmentNodes.length - 1, anchorEnd + rangeMargin);
        const segmentNodes = allSegmentNodes.slice(windowStart, windowEnd + 1);
        const measured = measureVisibleSegmentsInWindow(segmentNodes, visibleRange, visibleBounds, {
            assumeInVisibleRange: false,
            includeClientRects,
            bootstrap,
        });
        if (measured.visibleSegments.length > 0) {
            return {
                ...measured,
                segmentNodes,
                segmentCandidateSource: 'page-sentinel-range-window',
                orderedSegmentCount: allSegmentNodes.length,
                anchorStart,
                anchorEnd,
                windowStart,
                windowEnd,
                expansionSize: rangeMargin,
                firstVisibleIndex: windowStart,
                lastVisibleIndex: windowEnd,
                boundedByWindow: true,
            };
        }
    }
    const fullDocumentExpansion = Math.max(anchorStart, allSegmentNodes.length - 1 - anchorEnd);
    const expansionSeeds = isEbookDoc
        ? [64, 128, 256, 512, 1024, 2048, fullDocumentExpansion]
        : [32, 64, 128, 256, 512, fullDocumentExpansion];
    const expansionSizes = Array.from(new Set(expansionSeeds))
        .filter((value) => Number.isFinite(value) && value >= 0);
    let best = null;
    for (const expansionSize of expansionSizes) {
        const windowStart = Math.max(0, anchorStart - expansionSize);
        const windowEnd = Math.min(allSegmentNodes.length - 1, anchorEnd + expansionSize);
        const segmentNodes = allSegmentNodes.slice(windowStart, windowEnd + 1);
        const measured = measureVisibleSegmentsInWindow(segmentNodes, visibleRange, visibleBounds, {
            assumeInVisibleRange: isEbookDoc,
            includeClientRects,
            bootstrap,
        });
        const visibleIndexes = measured.visibleSegments
            .map((item) => orderedSegments.indexByNode.get(item.node))
            .filter((index) => Number.isFinite(index));
        const firstVisibleIndex = visibleIndexes.length > 0 ? Math.min(...visibleIndexes) : null;
        const lastVisibleIndex = visibleIndexes.length > 0 ? Math.max(...visibleIndexes) : null;
        const hasLeadingMargin = firstVisibleIndex !== null && (firstVisibleIndex > windowStart || windowStart === 0);
        const hasTrailingMargin = lastVisibleIndex !== null && (lastVisibleIndex < windowEnd || windowEnd === allSegmentNodes.length - 1);
        best = {
            ...measured,
            segmentNodes,
            segmentCandidateSource: 'range-window',
            orderedSegmentCount: allSegmentNodes.length,
            anchorStart,
            anchorEnd,
            windowStart,
            windowEnd,
            expansionSize,
            firstVisibleIndex,
            lastVisibleIndex,
            boundedByWindow: hasLeadingMargin && hasTrailingMargin,
        };
        if (best.visibleSegments.length > 0 && best.boundedByWindow) {
            return best;
        }
        if (isEbookDoc && best.visibleSegments.length >= 48 && expansionSize >= 512) {
            return best;
        }
    }
    return best?.visibleSegments?.length > 0 ? best : null;
};

const collectVisibleSegmentNodesFromRange = (doc, visibleRange = null, {
    includeClientRects = true,
    includeSegmentMetadata = true,
    reason = 'visible-segments',
    viewportSampleDensity = null,
    minimumViewportSampleSegmentCount = 0,
    seedSegmentNodes = null,
    seedSegmentSource = null,
    useOrderedDocumentWindow = false,
} = {}) => {
    if (!isDocumentLike(doc)) {
        return {
            visibleSegments: [],
            viewportWidth: 0,
            viewportHeight: 0,
            viewportLeft: 0,
            viewportTop: 0,
            frameLeft: 0,
            frameTop: 0,
            containerLeft: null,
            containerTop: null,
            hasExpectedPaginatorContainer: false,
            totalSegmentCount: 0,
            hiddenTooltipCount: 0,
            missingIdentifierCount: 0,
            outOfViewportCount: 0,
        };
    }
    const startedAt = performance.now();
    const {
        viewportWidth,
        viewportHeight,
        viewportLeft,
        viewportTop,
        visibleBounds,
        frameRect,
        containerRect,
        hasExpectedPaginatorContainer,
    } = viewportBoundsForReaderDocument(doc);
    const isEbookDoc = isEbookContentDocument(doc);
    const useVisibleRange = !!visibleRange && visibleRange.collapsed !== true;
    const useViewportFallback = !useVisibleRange;
    const rangeCommonAncestor = visibleRange?.commonAncestorContainer ?? null;
    const rangeCommonAncestorElement = rangeCommonAncestor?.nodeType === Node.ELEMENT_NODE
        ? rangeCommonAncestor
        : (rangeCommonAncestor?.parentElement || null);
    const isBroadEbookRangeAncestor = isEbookDoc && useVisibleRange && isBroadEbookRangeRoot(rangeCommonAncestorElement, doc);
    const normalizedViewportSampleDensity =
        viewportSampleDensity === 'minimal'
        || viewportSampleDensity === 'sparse'
        || viewportSampleDensity === 'status'
        || viewportSampleDensity === 'normal'
            ? viewportSampleDensity
            : null;
    const normalizedMinimumViewportSampleSegmentCount =
        Number.isFinite(minimumViewportSampleSegmentCount) && minimumViewportSampleSegmentCount > 0
            ? minimumViewportSampleSegmentCount
            : 0;
    const normalizedSeedSegmentNodes = Array.isArray(seedSegmentNodes)
        ? seedSegmentNodes.filter((node) => node?.matches?.(manabiReaderSegmentSelector) === true)
        : [];
    const seedSegmentSignature = normalizedSeedSegmentNodes.length > 0
        ? [
            seedSegmentSource || 'seed',
            normalizedSeedSegmentNodes.length,
            normalizedSeedSegmentNodes[0]?.id || '',
            normalizedSeedSegmentNodes[normalizedSeedSegmentNodes.length - 1]?.id || '',
        ].join(':')
        : null;
    const minimumEbookViewportSampleSegmentCount = Math.max(8, normalizedMinimumViewportSampleSegmentCount);
    const collectionCacheKey = visibleSegmentCollectionCacheKey(doc, visibleRange, visibleBounds, {
        includeClientRects,
        includeSegmentMetadata,
        viewportSampleDensity: normalizedViewportSampleDensity,
        minimumViewportSampleSegmentCount: normalizedMinimumViewportSampleSegmentCount,
        seedSegmentSignature,
        useOrderedDocumentWindow,
    });
    const cachedCollection = cachedVisibleSegmentCollection(doc, collectionCacheKey);
    if (cachedCollection) {
        manabiTimelineMeasure('visibleSegments.collect.cache', startedAt, {
            source: cachedCollection?.segmentCandidateSource ?? null,
            reason,
            includeClientRects,
            visibleSegmentCount: cachedCollection?.visibleSegments?.length ?? 0,
        }, 50);
        return cachedCollection;
    }
    // A geometric reveal probe does not require or manufacture semantic identity.
    // Avoid expanding the external sidecar until lookup/status enrichment asks
    // for metadata; unidentified visible nodes may count only in this probe.
    const bootstrap = includeSegmentMetadata
        ? segmentMetadataBootstrap(doc)
        : { ...emptySegmentMetadataBootstrap(), renderabilityOnly: true };
    const expandedRangeResult = useVisibleRange
        ? collectExpandedRangeSegments(doc, visibleRange, visibleBounds, { includeClientRects, bootstrap })
        : null;
    const orderedWindowAxis = (() => {
        if (!isEbookDoc) return { horizontalRTL: false, horizontalAxisPrimary: false };
        // When paginator lays pages vertically via scrollTop, pages stack along Y
        // regardless of writing-mode; check frame vs container aspect first.
        if (
            frameRect
            && containerRect
            && containerRect.height > 0
            && containerRect.width > 0
            && frameRect.height > containerRect.height * 1.25
            && frameRect.width <= containerRect.width * 1.25
        ) {
            return { horizontalRTL: false, horizontalAxisPrimary: false };
        }
        let bodyWritingMode = '';
        let rootWritingMode = '';
        let bodyDirection = '';
        let rootDirection = '';
        try {
            const rootStyle = doc.defaultView?.getComputedStyle?.(doc.documentElement);
            const bodyStyle = doc.body ? doc.defaultView?.getComputedStyle?.(doc.body) : null;
            bodyWritingMode = String(bodyStyle?.writingMode || '').toLowerCase();
            rootWritingMode = String(rootStyle?.writingMode || '').toLowerCase();
            bodyDirection = String(bodyStyle?.direction || '').toLowerCase();
            rootDirection = String(rootStyle?.direction || '').toLowerCase();
        } catch (_error) {}
        const explicitVerticalMode = [bodyWritingMode, rootWritingMode].find(
            mode => mode === 'vertical-rl' || mode === 'sideways-rl' || mode === 'vertical-lr' || mode === 'sideways-lr'
        ) || '';
        if (explicitVerticalMode === 'vertical-rl' || explicitVerticalMode === 'sideways-rl') {
            return { horizontalRTL: true, horizontalAxisPrimary: true };
        }
        if (explicitVerticalMode === 'vertical-lr' || explicitVerticalMode === 'sideways-lr') {
            return { horizontalRTL: false, horizontalAxisPrimary: true };
        }
        const isVertical = doc.body?.dataset?.mnbFoliateWritingDirection === 'vertical'
            || doc.body?.classList?.contains?.('reader-vertical-writing') === true;
        if (isVertical) {
            // Vertical EPUBs (Japanese tategaki) default to vertical-rl (right-to-left horizontal progression).
            return { horizontalRTL: true, horizontalAxisPrimary: true };
        }
        const rootDir = (doc.body?.getAttribute?.('dir') || doc.documentElement?.getAttribute?.('dir') || '').toLowerCase();
        const computedDirection = bodyDirection || rootDirection;
        const horizontalRTL = rootDir === 'rtl' || computedDirection === 'rtl';
        return { horizontalRTL, horizontalAxisPrimary: false };
    })();
    const orderedDocumentWindowCandidate = isEbookDoc
        && useOrderedDocumentWindow === true
        && !expandedRangeResult
        && normalizedSeedSegmentNodes.length === 0
        && !!visibleBounds
        ? orderedSeedWindowForVisibleBounds(orderedSegmentNodesForDocument(doc).nodes, visibleBounds, {
            margin: 8,
            horizontalRTL: orderedWindowAxis.horizontalRTL,
            horizontalAxisPrimary: orderedWindowAxis.horizontalAxisPrimary,
        })
        : null;
    const orderedDocumentWindow = (orderedDocumentWindowCandidate?.segmentNodes?.length ?? 0) > 0
        ? orderedDocumentWindowCandidate
        : null;
    let viewportSample = null;
    const shouldSampleEbookViewport =
        isEbookDoc
        && !!visibleBounds
        && !orderedDocumentWindow
        && (!expandedRangeResult || (expandedRangeResult.visibleSegments?.length ?? 0) < minimumEbookViewportSampleSegmentCount);
    const shouldSampleViewport = !!visibleBounds && (!useVisibleRange || shouldSampleEbookViewport);
    if (shouldSampleViewport) {
        const primarySampleDensity = normalizedViewportSampleDensity || (shouldSampleEbookViewport ? 'normal' : 'sparse');
        const seedNodes = isEbookDoc && normalizedSeedSegmentNodes.length > 0
            ? normalizedSeedSegmentNodes
            : null;
        const sparseNodes = seedNodes ?? collectViewportSampleSegmentNodes(doc, visibleBounds, { sampleDensity: primarySampleDensity });
        viewportSample = sparseNodes?.length > 0
            ? {
                nodes: sparseNodes,
                source: seedNodes ? (seedSegmentSource || 'seed-segments') : `viewport-sample-${primarySampleDensity}`,
                trustVisible: !seedNodes,
            }
            : null;
        if (isEbookDoc && primarySampleDensity === 'minimal' && !expandedRangeResult && !viewportSample) {
            // Short text can lie between every point in the minimal sample.
            // Probe one DOM anchor and let the normal bounds check decide visibility.
            const rangeStart = visibleRange?.startContainer ?? null;
            const rangeStartElement = rangeStart?.nodeType === Node.ELEMENT_NODE
                ? rangeStart
                : rangeStart?.parentElement;
            const anchorSegment = rangeStartElement?.closest?.('m-m')
                || rangeStartElement?.querySelector?.('m-m')
                || doc.body?.querySelector?.('m-m');
            if (anchorSegment) {
                viewportSample = {
                    nodes: [anchorSegment],
                    source: 'minimal-anchor-probe',
                    trustVisible: false,
                };
            }
        }
        if (
            isEbookDoc
            && !seedNodes
            && (primarySampleDensity === 'sparse' || primarySampleDensity === 'status')
            && (sparseNodes?.length ?? 0) < normalizedMinimumViewportSampleSegmentCount
        ) {
            const expandedNodes = collectViewportSampleSegmentNodes(doc, visibleBounds, { sampleDensity: 'normal' });
            viewportSample = expandedNodes?.length > 0
                ? { nodes: expandedNodes, source: 'viewport-sample-normal', trustVisible: true }
                : viewportSample;
        }
        if (!viewportSample && !isEbookDoc) {
            const expandedNodes = collectViewportSampleSegmentNodes(doc, visibleBounds, { sampleDensity: 'normal' });
            viewportSample = expandedNodes?.length > 0
                ? { nodes: expandedNodes, source: 'viewport-sample-expanded', trustVisible: true }
                : null;
        }
    }
    const viewportSampleSegmentNodes = viewportSample?.nodes ?? null;
    const orderedSeedWindow = isEbookDoc
        && !expandedRangeResult
        && (
            !!orderedDocumentWindow
            || (
                viewportSampleSegmentNodes?.length > 0
                && viewportSample?.trustVisible === false
            )
        )
        && !!visibleBounds
        ? (orderedDocumentWindow ?? orderedSeedWindowForVisibleBounds(viewportSampleSegmentNodes, visibleBounds, {
            margin: 8,
            horizontalRTL: orderedWindowAxis.horizontalRTL,
            horizontalAxisPrimary: orderedWindowAxis.horizontalAxisPrimary,
        }))
        : null;
    const boundedSegmentNodes = expandedRangeResult?.segmentNodes ?? orderedSeedWindow?.segmentNodes ?? viewportSampleSegmentNodes ?? null;
    const shouldUseRangeAncestorFallback = !isEbookDoc
        && useVisibleRange
        && !expandedRangeResult
        && !viewportSampleSegmentNodes
        && rangeCommonAncestorElement?.querySelectorAll
        && !isBroadEbookRangeAncestor;
    const segmentSearchRoot = shouldUseRangeAncestorFallback
        ? rangeCommonAncestorElement
        : doc;
    const allSegmentNodes = boundedSegmentNodes || (isEbookDoc && segmentSearchRoot === doc ? [] : [
            ...(segmentSearchRoot.matches?.(manabiReaderSegmentSelector) ? [segmentSearchRoot] : []),
            ...Array.from(segmentSearchRoot.querySelectorAll?.('m-m') ?? []),
        ]);
    const shouldTrustEbookViewportSample = isEbookDoc
        && !!viewportSampleSegmentNodes
        && boundedSegmentNodes === viewportSampleSegmentNodes
        && viewportSample?.trustVisible !== false;
    const queryCompletedAt = performance.now();
    const segmentCandidateSource = expandedRangeResult?.segmentCandidateSource
        || (orderedDocumentWindow ? 'ordered-document-window' : null)
        || viewportSample?.source
        || (isBroadEbookRangeAncestor ? 'ebook-broad-range-empty' : null)
        || (isEbookDoc && segmentSearchRoot === doc ? 'ebook-bounded-empty' : null)
        || (segmentSearchRoot === doc ? 'document' : 'range-ancestor');
    const visibleSegments = expandedRangeResult?.visibleSegments ? [...expandedRangeResult.visibleSegments] : [];
    let totalSegmentCount = expandedRangeResult ? allSegmentNodes.length : 0;
    let hiddenTooltipCount = expandedRangeResult?.hiddenTooltipCount ?? 0;
    let missingIdentifierCount = expandedRangeResult?.missingIdentifierCount ?? 0;
    let outOfViewportCount = expandedRangeResult?.outOfViewportCount ?? 0;
    let rectMeasureCount = (expandedRangeResult?.rectMeasureCount ?? 0) + (orderedSeedWindow?.rectMeasureCount ?? 0);
    let rectMeasureElapsedMs = (expandedRangeResult?.rectMeasureElapsedMs ?? 0) + (orderedSeedWindow?.rectMeasureElapsedMs ?? 0);
    let rangeCheckElapsedMs = expandedRangeResult?.rangeCheckElapsedMs ?? 0;
    let viewportSampleMeasuredCount = 0;
    let viewportSampleMergedCount = 0;
    let seedWindowRectCacheHitCount = 0;
    let finalLoopRectMeasureCount = 0;
    let finalLoopRectMeasureElapsedMs = 0;
    if (orderedSeedWindow && typeof manabiTimelineMark === 'function') {
        manabiTimelineMark('visibleSegments.seedWindow', {
            reason,
            source: viewportSample?.source ?? null,
            seedSegmentSource: seedSegmentSignature ? (seedSegmentSource || 'seed') : null,
            seedSegmentCount: normalizedSeedSegmentNodes.length,
            viewportSampleCount: viewportSampleSegmentNodes?.length ?? 0,
            windowStart: orderedSeedWindow.windowStart,
            windowEnd: orderedSeedWindow.windowEnd,
            windowCount: orderedSeedWindow.segmentNodes?.length ?? 0,
            binaryProbeCount: orderedSeedWindow.binaryProbeCount ?? 0,
            forwardScanCount: orderedSeedWindow.forwardScanCount ?? 0,
            firstCandidateIndex: orderedSeedWindow.firstCandidateIndex ?? null,
            firstAfterIndex: orderedSeedWindow.firstAfterIndex ?? null,
            beforeProbeCount: orderedSeedWindow.beforeProbeCount ?? 0,
            intersectProbeCount: orderedSeedWindow.intersectProbeCount ?? 0,
            afterProbeCount: orderedSeedWindow.afterProbeCount ?? 0,
            unknownProbeCount: orderedSeedWindow.unknownProbeCount ?? 0,
            rectMeasureCount: orderedSeedWindow.rectMeasureCount ?? 0,
            rectMeasureElapsedMs: orderedSeedWindow.rectMeasureElapsedMs ?? 0,
        });
    }
    if (expandedRangeResult && viewportSampleSegmentNodes?.length > 0) {
        const viewportMeasured = measureVisibleSegmentsInWindow(viewportSampleSegmentNodes, visibleRange, visibleBounds, {
            assumeInVisibleRange: true,
            includeClientRects,
            bootstrap,
        });
        viewportSampleMeasuredCount = viewportMeasured.visibleSegments.length;
        totalSegmentCount += viewportSampleSegmentNodes.length;
        hiddenTooltipCount += viewportMeasured.hiddenTooltipCount;
        missingIdentifierCount += viewportMeasured.missingIdentifierCount;
        outOfViewportCount += viewportMeasured.outOfViewportCount;
        rectMeasureCount += viewportMeasured.rectMeasureCount;
        rectMeasureElapsedMs += viewportMeasured.rectMeasureElapsedMs;
        rangeCheckElapsedMs += viewportMeasured.rangeCheckElapsedMs;
        const merged = mergeMeasuredVisibleSegments(visibleSegments, viewportMeasured.visibleSegments);
        visibleSegments.length = 0;
        visibleSegments.push(...merged.visibleSegments);
        viewportSampleMergedCount = merged.mergedCount;
    }
    for (const segmentNode of expandedRangeResult ? [] : allSegmentNodes) {
        totalSegmentCount += 1;
        if (segmentNode.closest('.tippy-box')) {
            hiddenTooltipCount += 1;
            continue;
        }
        const segmentMetadata = segmentMetadataForNode(segmentNode, bootstrap);
        const segmentIdentifier = segmentIdentifierForNode(segmentNode, bootstrap, segmentMetadata);
        if (!segmentIdentifier && bootstrap.renderabilityOnly !== true) {
            missingIdentifierCount += 1;
            continue;
        }
        const rectStartedAt = performance.now();
        let measuredBoundingRect = null;
        if (isEbookDoc && viewportSample?.trustVisible === false && !!visibleBounds) {
            const hasCachedSeedWindowRect = orderedSeedWindow?.rectByNode?.has?.(segmentNode) === true;
            measuredBoundingRect = hasCachedSeedWindowRect
                ? orderedSeedWindow.rectByNode.get(segmentNode)
                : positiveBoundingClientRectForNode(segmentNode);
            if (hasCachedSeedWindowRect) {
                seedWindowRectCacheHitCount += 1;
            } else {
                rectMeasureCount += 1;
                finalLoopRectMeasureCount += 1;
            }
            if (!rectIntersectsBounds(measuredBoundingRect, visibleBounds)) {
                const elapsed = performance.now() - rectStartedAt;
                rectMeasureElapsedMs += elapsed;
                finalLoopRectMeasureElapsedMs += elapsed;
                outOfViewportCount += 1;
                continue;
            }
        }
        const { rect, rects } = measuredVisibleRectsForSegmentNode(segmentNode, visibleBounds, {
            assumeInVisibleRange: shouldTrustEbookViewportSample,
            includeClientRects,
            measuredBoundingRect,
        });
        if (!measuredBoundingRect) {
            rectMeasureCount += 1;
            finalLoopRectMeasureCount += 1;
        }
        const rectElapsed = performance.now() - rectStartedAt;
        rectMeasureElapsedMs += rectElapsed;
        finalLoopRectMeasureElapsedMs += rectElapsed;
        const isInVisibleRange = shouldTrustEbookViewportSample
            ? !!rect
            : useVisibleRange
            ? (() => {
                const rangeStartedAt = performance.now();
                try {
                    const didIntersect = visibleRange.intersectsNode(segmentNode);
                    rangeCheckElapsedMs += performance.now() - rangeStartedAt;
                    return didIntersect;
                } catch (_error) {
                    rangeCheckElapsedMs += performance.now() - rangeStartedAt;
                    return false;
                }
            })()
            : (useViewportFallback && !!rect);
        if (!isInVisibleRange) {
            outOfViewportCount += 1;
            continue;
        }
        const sentenceNode = segmentNode.closest(manabiReaderSentenceSelector);
        visibleSegments.push({
            node: segmentNode,
            rect,
            rects,
            segmentIdentifier,
            segmentIdentifierAliases: segmentIdentifierAliasesForNode(segmentNode, bootstrap, segmentMetadata),
            sentenceIdentifier: sentenceIdentifierForNode(sentenceNode),
            segmentMetadata,
        });
    }
    manabiTimelineMeasure('visibleSegments.collect', startedAt, {
        source: segmentCandidateSource,
        reason,
        includeClientRects,
        viewportSampleDensity: normalizedViewportSampleDensity,
        minimumViewportSampleSegmentCount: normalizedMinimumViewportSampleSegmentCount,
        seedSegmentSource: seedSegmentSignature ? (seedSegmentSource || 'seed') : null,
        seedSegmentCount: normalizedSeedSegmentNodes.length,
        useVisibleRange,
        totalSegmentCount,
        visibleSegmentCount: visibleSegments.length,
        viewportSampleCount: viewportSampleSegmentNodes?.length ?? 0,
        viewportSampleMeasuredCount,
        viewportSampleMergedCount,
        seedWindowStart: orderedSeedWindow?.windowStart ?? null,
        seedWindowEnd: orderedSeedWindow?.windowEnd ?? null,
        seedWindowCount: orderedSeedWindow?.segmentNodes?.length ?? null,
        seedWindowBinaryProbeCount: orderedSeedWindow?.binaryProbeCount ?? null,
        seedWindowForwardScanCount: orderedSeedWindow?.forwardScanCount ?? null,
        seedWindowFirstCandidateIndex: orderedSeedWindow?.firstCandidateIndex ?? null,
        seedWindowFirstAfterIndex: orderedSeedWindow?.firstAfterIndex ?? null,
        seedWindowBeforeProbeCount: orderedSeedWindow?.beforeProbeCount ?? null,
        seedWindowIntersectProbeCount: orderedSeedWindow?.intersectProbeCount ?? null,
        seedWindowAfterProbeCount: orderedSeedWindow?.afterProbeCount ?? null,
        seedWindowUnknownProbeCount: orderedSeedWindow?.unknownProbeCount ?? null,
        seedWindowRectMeasureCount: orderedSeedWindow?.rectMeasureCount ?? null,
        seedWindowRectMeasureElapsedMs: orderedSeedWindow?.rectMeasureElapsedMs ?? null,
        seedWindowRectCacheHitCount,
        finalLoopRectMeasureCount,
        finalLoopRectMeasureElapsedMs,
        rectMeasureCount,
        useOrderedDocumentWindow,
        hiddenTooltipCount,
        missingIdentifierCount,
        outOfViewportCount,
        queryElapsedMs: queryCompletedAt - startedAt,
        rectMeasureElapsedMs,
        rangeCheckElapsedMs,
        broadEbookRangeAncestor: isBroadEbookRangeAncestor,
    }, 100);
    const result = {
        visibleSegments,
        viewportWidth,
        viewportHeight,
        viewportLeft,
        viewportTop,
        frameLeft: Number.isFinite(frameRect?.left) ? frameRect.left : 0,
        frameTop: Number.isFinite(frameRect?.top) ? frameRect.top : 0,
        frameWidth: Number.isFinite(frameRect?.width) ? frameRect.width : null,
        frameHeight: Number.isFinite(frameRect?.height) ? frameRect.height : null,
        containerLeft: Number.isFinite(containerRect?.left) ? containerRect.left : null,
        containerTop: Number.isFinite(containerRect?.top) ? containerRect.top : null,
        containerWidth: Number.isFinite(containerRect?.width) ? containerRect.width : null,
        containerHeight: Number.isFinite(containerRect?.height) ? containerRect.height : null,
        hasExpectedPaginatorContainer,
        totalSegmentCount,
        segmentCandidateSource,
        viewportSampleCount: viewportSampleSegmentNodes?.length ?? 0,
        viewportSampleMeasuredCount,
        viewportSampleMergedCount,
        seedWindowStart: orderedSeedWindow?.windowStart ?? null,
        seedWindowEnd: orderedSeedWindow?.windowEnd ?? null,
        seedWindowCount: orderedSeedWindow?.segmentNodes?.length ?? null,
        seedWindowBinaryProbeCount: orderedSeedWindow?.binaryProbeCount ?? null,
        seedWindowForwardScanCount: orderedSeedWindow?.forwardScanCount ?? null,
        seedWindowFirstCandidateIndex: orderedSeedWindow?.firstCandidateIndex ?? null,
        seedWindowFirstAfterIndex: orderedSeedWindow?.firstAfterIndex ?? null,
        seedWindowBeforeProbeCount: orderedSeedWindow?.beforeProbeCount ?? null,
        seedWindowIntersectProbeCount: orderedSeedWindow?.intersectProbeCount ?? null,
        seedWindowAfterProbeCount: orderedSeedWindow?.afterProbeCount ?? null,
        seedWindowUnknownProbeCount: orderedSeedWindow?.unknownProbeCount ?? null,
        seedWindowRectMeasureCount: orderedSeedWindow?.rectMeasureCount ?? null,
        seedWindowRectMeasureElapsedMs: orderedSeedWindow?.rectMeasureElapsedMs ?? null,
        seedWindowRectCacheHitCount,
        finalLoopRectMeasureCount,
        finalLoopRectMeasureElapsedMs,
        rectMeasureCount,
        useOrderedDocumentWindow,
        hiddenTooltipCount,
        missingIdentifierCount,
        outOfViewportCount,
        includeClientRects,
        includesSegmentMetadata: includeSegmentMetadata,
        segmentMetadataBootstrap: bootstrap,
    };
    cacheVisibleSegmentCollection(doc, collectionCacheKey, result);
    return result;
};

const visiblePageSegmentCollectionModes = Object.freeze({
    initialRenderableProbe: Object.freeze({
        includeClientRects: false,
        includeSegmentMetadata: false,
        postLookupTargets: false,
        prepareLookupIndex: false,
        hydrateStatuses: false,
        viewportSampleDensity: 'minimal',
        minimumViewportSampleSegmentCount: 1,
        useOrderedDocumentWindow: false,
        includeLookupSurfaceText: false,
    }),
    pageTurnLookupTargets: Object.freeze({
        includeClientRects: false,
        postLookupTargets: true,
        prepareLookupIndex: true,
        hydrateStatuses: false,
        viewportSampleDensity: 'status',
        minimumViewportSampleSegmentCount: 8,
        includeLookupSurfaceText: false,
    }),
    pageTurnStatusHydration: Object.freeze({
        includeClientRects: false,
        postLookupTargets: true,
        prepareLookupIndex: true,
        hydrateStatuses: true,
        hydrateStatusesSynchronously: true,
        viewportSampleDensity: 'status',
        minimumViewportSampleSegmentCount: 8,
        includeLookupSurfaceText: false,
    }),
    visibleStatusRefresh: Object.freeze({
        includeClientRects: false,
        postLookupTargets: false,
        prepareLookupIndex: true,
        hydrateStatuses: true,
        viewportSampleDensity: 'status',
        minimumViewportSampleSegmentCount: 8,
        includeLookupSurfaceText: false,
    }),
    fullLookupRefresh: Object.freeze({
        includeClientRects: true,
        postLookupTargets: true,
        prepareLookupIndex: true,
        hydrateStatuses: true,
        includeLookupSurfaceText: true,
    }),
});

const visiblePageSegmentCollectionOptions = (modeName = null, overrides = {}) => ({
    ...(modeName && visiblePageSegmentCollectionModes[modeName] ? visiblePageSegmentCollectionModes[modeName] : {}),
    ...(overrides || {}),
});

const renderableContentProbeResultForDocument = (doc, visibleRange = null, reason = 'initial-renderable-probe') =>
    collectVisibleSegmentNodesFromRange(doc, visibleRange, {
        ...visiblePageSegmentCollectionModes.initialRenderableProbe,
        reason,
    });

const buildVisiblePageLookupIndex = (doc, visibleSegmentsResult, reason = 'unspecified', {
    includeSurfaceText = true,
} = {}) => {
    const startedAt = performanceNowMs();
    prepareVisibleSegmentsResult(visibleSegmentsResult, doc);
    const byElementID = new Map();
    const bySegmentIdentifier = new Map();
    const idsByEntryID = new Map();
    const trackingPayloadByElementID = new Map();
    const visibleElementIDs = [];
    const visibleSegments = Array.isArray(visibleSegmentsResult?.visibleSegments)
        ? visibleSegmentsResult.visibleSegments
        : [];
    const indexedNodes = new Set();
    const sentenceIdentifiers = new Set();
    const surfaceTextForLookupSegment = (node) => {
        const surfaceText = Array.from(node?.querySelectorAll?.(manabiReaderSurfaceSelector) ?? [])
            .map(surfaceElement => surfaceElement.textContent || '')
            .join('');
        return surfaceText || null;
    };
    const addMetadataAlias = (metadata, alias) => {
        if (typeof alias !== 'string' || alias.length === 0) return;
        bySegmentIdentifier.set(alias, metadata);
    };
    const addEntryIDs = (segmentID, entryIDs) => {
        if (typeof segmentID !== 'string' || segmentID.length === 0 || !Array.isArray(entryIDs)) return;
        for (const entryID of entryIDs) {
            if (!Number.isFinite(entryID)) continue;
            const key = String(entryID);
            if (!idsByEntryID.has(key)) idsByEntryID.set(key, new Set());
            idsByEntryID.get(key).add(segmentID);
        }
    };
    const indexSegmentNode = (node, item = null, source = 'visible') => {
        if (!node || indexedNodes.has(node)) return;
        indexedNodes.add(node);
        const elementID = node.id || node.getAttribute?.('id') || null;
        const sourceMetadata = item?.segmentMetadata || segmentMetadataForNode(node, visibleSegmentsResult?.segmentMetadataBootstrap) || {};
        const sentenceNode = node.closest?.(manabiReaderSentenceSelector) || null;
        const sentenceIdentifier = item?.sentenceIdentifier
            || sentenceIdentifierForNode(sentenceNode)
            || sourceMetadata.sentenceID
            || null;
        if (typeof sentenceIdentifier === 'string' && sentenceIdentifier.length > 0) {
            sentenceIdentifiers.add(sentenceIdentifier);
        }
        const stableSegmentIdentifier = typeof sourceMetadata.sid === 'string' && sourceMetadata.sid.length > 0
            ? sourceMetadata.sid
            : null;
        const segmentIdentifier = segmentIdentifierForNode(
            node,
            visibleSegmentsResult?.segmentMetadataBootstrap,
            sourceMetadata
        );
        if (!segmentIdentifier) { return; }
        const metadata = {
            ...sourceMetadata,
            i: sourceMetadata.i || elementID,
            h: sourceMetadata.h || null,
            sid: sourceMetadata.sid || stableSegmentIdentifier,
            sentenceID: sourceMetadata.sentenceID || sentenceIdentifier,
            sentenceIdentifier,
            segmentIdentifier,
            visibleIndexSource: source,
            x: sourceMetadata.x || (includeSurfaceText ? surfaceTextForLookupSegment(node) : null),
        };
        if (elementID) {
            byElementID.set(elementID, metadata);
        }
        addMetadataAlias(metadata, segmentIdentifier);
        addMetadataAlias(metadata, metadata.sid);
        for (const alias of item?.segmentIdentifierAliases || []) {
            addMetadataAlias(metadata, alias);
        }
        const entryIndexID = metadata.i || elementID || segmentIdentifier;
        const jmdictEntryIDs = item?.jmdictEntryIDs || segmentEntryIDsForMetadata(metadata, 'jmdict');
        const jmnedictEntryIDs = item?.jmnedictEntryIDs || segmentEntryIDsForMetadata(metadata, 'jmnedict');
        const primaryEntryIDs = item?.primaryEntryIDs || (jmdictEntryIDs.length ? jmdictEntryIDs : jmnedictEntryIDs);
        addEntryIDs(entryIndexID, jmdictEntryIDs);
        addEntryIDs(entryIndexID, jmnedictEntryIDs);
        addEntryIDs(metadata.sid, jmdictEntryIDs);
        addEntryIDs(metadata.sid, jmnedictEntryIDs);
        if (elementID) {
            trackingPayloadByElementID.set(elementID, {
                elementID,
                segmentIdentifier,
                sentenceIdentifier,
                metadata,
                jmdictEntryIDs,
                jmnedictEntryIDs,
                primaryEntryIDs,
            });
        }
    };
    for (const item of visibleSegments) {
        const node = item?.node ?? null;
        const elementID = node?.id || node?.getAttribute?.('id') || null;
        if (elementID) {
            visibleElementIDs.push(elementID);
        }
        indexSegmentNode(node, item, 'visible');
    }
    const index = {
        byElementID,
        bySegmentIdentifier,
        idsByEntryID,
        trackingPayloadByElementID,
        reason,
        visibleSegmentCount: visibleSegments.length,
        indexedSegmentCount: byElementID.size,
        sentenceIdentifierCount: sentenceIdentifiers.size,
        visibleElementIDs,
        builtAt: Date.now(),
    };
    if (doc) {
        doc.manabiVisiblePageLookupIndex = index;
        if (doc.defaultView) {
            doc.defaultView.__manabiVisiblePageLookupIndex = index;
            try {
                doc.defaultView.manabi_prepareVisiblePageLookupIndex?.(index, { payloads: false });
            } catch {
            }
        }
        requestNativeVisibleTrackedWordsPrime(doc, index, `visible-prime:${reason}`);
    }
    manabiTimelineMeasure('visibleLookup.index.built', startedAt, {
        reason,
        visibleSegmentCount: visibleSegments.length,
        indexedSegmentCount: byElementID.size,
        sentenceIdentifierCount: sentenceIdentifiers.size,
        elementIDCount: byElementID.size,
        aliasCount: bySegmentIdentifier.size,
        entryIDKeyCount: idsByEntryID.size,
        includeSurfaceText,
        firstVisibleElementID: visibleElementIDs[0] ?? null,
    }, 25);
    return index;
};

const normalizedComputedWritingMode = (style) => {
    const candidates = [
        style?.writingMode,
        style?.webkitWritingMode,
        style?.getPropertyValue?.('writing-mode'),
        style?.getPropertyValue?.('-webkit-writing-mode'),
    ];
    return candidates
        .map(value => String(value ?? '').trim().toLowerCase())
        .find(value => value.length > 0)
        ?? null;
};

const normalizedComputedDirection = (style) => {
    const candidates = [
        style?.direction,
        style?.getPropertyValue?.('direction'),
    ];
    return candidates
        .map(value => String(value ?? '').trim().toLowerCase())
        .find(value => value.length > 0)
        ?? null;
};

const nativeLookupSharedStylePayloadForDocument = (doc) => {
    const view = doc?.defaultView ?? null;
    const body = doc?.body ?? null;
    const root = doc?.documentElement ?? null;
    const target = body || root;
    if (!view || !target) {
        return null;
    }
    try {
        if (isEbookContentDocument(doc)) {
            const bodyDirection = body?.dataset?.mnbFoliateWritingDirection
                || body?.dataset?.mnbWritingDirection
                || null;
            // EPUB sections can express writing mode through their author CSS
            // without carrying Foliate's post-layout marker classes. Read the
            // mounted document's computed cascade here, at the same boundary
            // used by paginator direction resolution, instead of treating the
            // absence of a marker as horizontal.
            const targetStyle = view.getComputedStyle?.(target) ?? null;
            const bodyStyle = body ? view.getComputedStyle?.(body) : targetStyle;
            const rootStyle = root ? view.getComputedStyle?.(root) : targetStyle;
            const computedStyles = [targetStyle, bodyStyle, rootStyle];
            const computedStyleValues = computedStyles.map(style => ({
                style,
                writingMode: normalizedComputedWritingMode(style),
                direction: normalizedComputedDirection(style),
            }));
            const computedVerticalStyle = computedStyleValues.find(({ writingMode }) =>
                writingMode?.startsWith('vertical') === true
            );
            const computedHorizontalStyle = computedStyleValues.find(({ writingMode }) =>
                writingMode === 'horizontal-tb'
            );
            const isVerticalWriting = body?.classList?.contains?.('reader-vertical-writing') === true
                || bodyDirection === 'vertical'
                || root?.classList?.contains?.('vrtl') === true
                || computedVerticalStyle != null;
            const isHorizontalWriting = bodyDirection === 'horizontal'
                || (!isVerticalWriting && root?.classList?.contains?.('hltr') === true)
                || (!isVerticalWriting && computedHorizontalStyle != null);
            const resolvedWritingMode = isVerticalWriting
                ? (computedVerticalStyle?.writingMode || 'vertical-rl')
                : (isHorizontalWriting ? 'horizontal-tb' : null);
            return {
                targetWritingMode: normalizedComputedWritingMode(targetStyle) ?? resolvedWritingMode,
                targetDirection: normalizedComputedDirection(targetStyle),
                bodyWritingMode: normalizedComputedWritingMode(bodyStyle) ?? resolvedWritingMode,
                bodyDirection: normalizedComputedDirection(bodyStyle),
                rootWritingMode: normalizedComputedWritingMode(rootStyle) ?? resolvedWritingMode,
                rootDirection: normalizedComputedDirection(rootStyle),
                isVerticalWriting,
                source: 'ebook-document-direction',
            };
        }
        const signature = [
            body?.className ?? '',
            body?.dataset?.mnbFoliateWritingDirection ?? '',
            body?.dataset?.mnbFoliateWritingMode ?? '',
            root?.className ?? '',
            body?.getAttribute?.('style') ?? '',
            root?.getAttribute?.('style') ?? '',
        ].join('|');
        if (doc.__manabiNativeLookupSharedStylePayloadCache?.signature === signature) {
            return doc.__manabiNativeLookupSharedStylePayloadCache.payload;
        }
        const targetStyle = view.getComputedStyle?.(target);
        const bodyStyle = body ? view.getComputedStyle?.(body) : targetStyle;
        const rootStyle = root ? view.getComputedStyle?.(root) : targetStyle;
        const payload = {
            targetWritingMode: normalizedComputedWritingMode(targetStyle),
            targetDirection: normalizedComputedDirection(targetStyle),
            bodyWritingMode: normalizedComputedWritingMode(bodyStyle),
            bodyDirection: normalizedComputedDirection(bodyStyle),
            rootWritingMode: normalizedComputedWritingMode(rootStyle),
            rootDirection: normalizedComputedDirection(rootStyle),
            isVerticalWriting: (
                body?.classList?.contains?.('reader-vertical-writing') === true
                || body?.dataset?.mnbFoliateWritingDirection === 'vertical'
                || root?.classList?.contains?.('vrtl') === true
                || normalizedComputedWritingMode(targetStyle)?.startsWith('vertical') === true
                || normalizedComputedWritingMode(bodyStyle)?.startsWith('vertical') === true
            ),
        };
        doc.__manabiNativeLookupSharedStylePayloadCache = { signature, payload };
        return payload;
    } catch (_error) {
        return null;
    }
};

const postNativeLookupHitTargetsForVisibleSegments = (doc, visibleSegmentsResult, reason = 'unspecified') => {
    const startedAt = performanceNowMs();
    const view = doc?.defaultView ?? null;
    const builder = view?.manabi_nativeLookupHitTargetForSegment ?? null;
    const publicationIdentity = ebookDocumentFrameIdentity(doc);
    if (!publicationIdentity) return 0;
    const nativeLookupFrameKey = publicationIdentity.frameKey;
    const viewportWidth = visibleSegmentsResult?.viewportWidth
        ?? window.visualViewport?.width
        ?? window.innerWidth
        ?? document.documentElement?.clientWidth
        ?? null;
    const viewportHeight = visibleSegmentsResult?.viewportHeight
        ?? window.visualViewport?.height
        ?? window.innerHeight
        ?? document.documentElement?.clientHeight
        ?? null;
    const viewportLeft = visibleSegmentsResult?.viewportLeft ?? 0;
    const viewportTop = visibleSegmentsResult?.viewportTop ?? 0;
    const visualViewportScale = Number.isFinite(window.visualViewport?.scale) ? window.visualViewport.scale : 1;
    const frameLeft = visibleSegmentsResult?.frameLeft ?? 0;
    const frameTop = visibleSegmentsResult?.frameTop ?? 0;
    const viewportPayload = {
        visualViewportWidth: viewportWidth,
        visualViewportHeight: viewportHeight,
        visualViewportOffsetLeft: 0,
        visualViewportOffsetTop: 0,
        scale: visualViewportScale,
        pageLeft: Number.isFinite(window.visualViewport?.pageLeft) ? window.visualViewport.pageLeft : null,
        pageTop: Number.isFinite(window.visualViewport?.pageTop) ? window.visualViewport.pageTop : null,
        viewportLeft,
        viewportTop,
        // Captured in the same geometry pass as each local segment rect. This keeps content-range
        // fragments on the exact basis used for supplied rects without remeasuring a moving iframe.
        contentFrameLeft: frameLeft,
        contentFrameTop: frameTop,
        stylePayload: nativeLookupSharedStylePayloadForDocument(doc),
    };
    const messageHandlers = view?.webkit?.messageHandlers ?? window.webkit?.messageHandlers ?? null;
    const nativeLookupTargetsHandler = messageHandlers?.nativeLookupHitTargetsUpdated ?? null;
    if (typeof builder !== 'function') {
        // A committed document can legitimately have no lookup builder (for
        // example while a child frame is being replaced). The native side still
        // needs an authoritative empty set so targets from the previous frame
        // cannot survive under the new frame identity.
        if (typeof nativeLookupTargetsHandler?.postMessage === 'function') {
            nativeLookupTargetsHandler.postMessage({
                targets: [],
                reason,
                nativeLookupFrameKey,
                nativeLookupDocumentURL: publicationIdentity.documentURL,
                isExplicitReset: false,
                isAuthoritativeTargetSet: true,
                visualViewportScale,
                viewportWidth,
                viewportHeight,
                viewportLeft,
                viewportTop,
            });
        }
        manabiTimelineMeasure('nativeLookup.targets.post', startedAt, {
            reason,
            builder: false,
            visibleSegmentCount: visibleSegmentsResult?.visibleSegments?.length ?? 0,
            targetCount: 0,
            segmentSource: visibleSegmentsResult?.segmentCandidateSource ?? null,
            frameLeft: visibleSegmentsResult?.frameLeft ?? null,
            frameTop: visibleSegmentsResult?.frameTop ?? null,
            viewportWidth,
            viewportHeight,
        }, 100);
        return 0;
    }
    if (typeof nativeLookupTargetsHandler?.postMessage !== 'function') {
        manabiTimelineMeasure('nativeLookup.targets.post', startedAt, {
            reason,
            builder: true,
            messageHandler: false,
            visibleSegmentCount: visibleSegmentsResult?.visibleSegments?.length ?? 0,
            targetCount: 0,
            segmentSource: visibleSegmentsResult?.segmentCandidateSource ?? null,
            frameLeft: visibleSegmentsResult?.frameLeft ?? null,
            frameTop: visibleSegmentsResult?.frameTop ?? null,
            viewportWidth,
            viewportHeight,
        }, 100);
        return 0;
    }
    const targets = [];
    view?.manabi_resetNativeLookupHitTargets?.();
    for (const item of visibleSegmentsResult?.visibleSegments ?? []) {
        const rects = item?.rects?.length ? item.rects : (item?.rect ? [item.rect] : []);
        if (!item?.node) {
            continue;
        }
        if (rects.length === 0) {
            continue;
        }
        const absoluteRects = [];
        for (const rect of rects) {
            absoluteRects.push({
                left: rect.left + frameLeft,
                top: rect.top + frameTop,
                width: rect.width,
                height: rect.height,
            });
        }
        const target = builder(item.node, absoluteRects, viewportPayload);
        if (target) {
            targets.push(target);
        }
    }
    let surfaceRectTargetCount = 0;
    let suppliedRectTargetCount = 0;
    let lookupPayloadTargetCount = 0;
    let suppliedSuspiciousRectCount = 0;
    let droppedSuspiciousRectCount = 0;
    const bookReadingScope = globalThis.reader?.bookReadingRuntime?.captureScope(doc) ?? null;
    const messageTargets = [];
    for (const target of targets) {
        if (target?.rectSource === 'surface-text') {
            surfaceRectTargetCount += 1;
        } else if (target?.rectSource === 'supplied') {
            suppliedRectTargetCount += 1;
        }
        if (target?.lookupPayload) {
            lookupPayloadTargetCount += 1;
        }
        if (Number.isFinite(target?.suppliedSuspiciousCount)) {
            suppliedSuspiciousRectCount += target.suppliedSuspiciousCount;
        }
        if (Number.isFinite(target?.droppedSuspiciousRectCount)) {
            droppedSuspiciousRectCount += target.droppedSuspiciousRectCount;
        }
        if (target?.elementId && Array.isArray(target?.rects) && target.rects.length > 0) {
            const messageTarget = {
                elementId: target.elementId,
                rects: target.rects,
            };
            // Cached words omit their semantic payload. Writing direction belongs
            // to this render pass and cannot be reconstructed from the sidecar.
            const isVerticalWriting = target.lookupPayload?.isVerticalWriting
                ?? target.stylePayload?.isVerticalWriting
                ?? viewportPayload.stylePayload?.isVerticalWriting;
            if (target.lookupPayload || bookReadingScope || typeof isVerticalWriting === 'boolean') {
                const payload = { ...target.lookupPayload };
                if (target.lookupPayload || bookReadingScope) payload.bookReadingScope = bookReadingScope;
                if (typeof isVerticalWriting === 'boolean') payload.isVerticalWriting = isVerticalWriting;
                messageTarget.lookupPayload = payload;
            }
            messageTargets.push(messageTarget);
        }
    }
    nativeLookupTargetsHandler.postMessage({
        targets: messageTargets,
        reason,
        nativeLookupFrameKey,
        nativeLookupDocumentURL: publicationIdentity.documentURL,
        bookReadingScope,
        isExplicitReset: false,
        isAuthoritativeTargetSet: true,
        visualViewportScale,
        viewportWidth,
        viewportHeight,
        viewportLeft,
        viewportTop,
    });
    manabiTimelineMeasure('nativeLookup.targets.post', startedAt, {
        reason,
        builder: true,
        visibleSegmentCount: visibleSegmentsResult?.visibleSegments?.length ?? 0,
        targetCount: targets.length,
        lookupPayloadCount: lookupPayloadTargetCount,
        frameLeft,
        frameTop,
        frameWidth: visibleSegmentsResult?.frameWidth ?? null,
        frameHeight: visibleSegmentsResult?.frameHeight ?? null,
        containerLeft: visibleSegmentsResult?.containerLeft ?? null,
        containerTop: visibleSegmentsResult?.containerTop ?? null,
        viewportWidth,
        viewportHeight,
        viewportLeft,
        viewportTop,
        segmentSource: visibleSegmentsResult?.segmentCandidateSource ?? null,
        hasExpectedPaginatorContainer: visibleSegmentsResult?.hasExpectedPaginatorContainer === true,
        firstVisibleSegmentID: visibleSegmentsResult?.visibleSegments?.[0]?.node?.id ?? null,
        firstTargetID: targets[0]?.elementId ?? null,
        firstTargetRectSource: targets[0]?.rectSource ?? null,
        surfaceRectTargetCount,
        suppliedRectTargetCount,
        suppliedSuspiciousRectCount,
        droppedSuspiciousRectCount,
        firstRectLeft: targets[0]?.rects?.[0]?.left ?? null,
        firstRectTop: targets[0]?.rects?.[0]?.top ?? null,
    }, 100);
    return targets.length;
};

const postNativeLookupPageTurnDisplayReady = (reason = 'unspecified') => {
    manabiTimelineMark('nativeLookup.pageTurnDisplayReady', { reason, force: true });
    window.webkit?.messageHandlers?.nativeLookupHitTargetsUpdated?.postMessage?.({
        targets: [],
        reason: 'nativeLookup.pageTurnDisplayReady',
        sourceReason: reason,
        isExplicitReset: false,
        visualViewportScale: Number.isFinite(window.visualViewport?.scale) ? window.visualViewport.scale : 1,
        viewportWidth: window.visualViewport?.width ?? window.innerWidth ?? document.documentElement?.clientWidth ?? null,
        viewportHeight: window.visualViewport?.height ?? window.innerHeight ?? document.documentElement?.clientHeight ?? null,
        viewportLeft: 0,
        viewportTop: 0,
    });
};

const postNativeLookupPageTurnAttemptStarted = (
    reason = 'unspecified',
    navigationToken = null
) => {
    const normalizedNavigationToken = typeof navigationToken === 'string' && navigationToken.length > 0
        ? navigationToken
        : null;
    manabiTimelineMark('nativeLookup.pageTurnAttemptStarted', {
        reason,
        navigationToken: normalizedNavigationToken,
        force: true,
    });
    window.webkit?.messageHandlers?.nativeLookupHitTargetsUpdated?.postMessage?.({
        targets: [],
        reason: 'nativeLookup.pageTurnAttemptStarted',
        sourceReason: reason,
        lookupNavigationToken: normalizedNavigationToken,
        isExplicitReset: false,
        visualViewportScale: Number.isFinite(window.visualViewport?.scale) ? window.visualViewport.scale : 1,
        viewportWidth: window.visualViewport?.width ?? window.innerWidth ?? document.documentElement?.clientWidth ?? null,
        viewportHeight: window.visualViewport?.height ?? window.innerHeight ?? document.documentElement?.clientHeight ?? null,
        viewportLeft: 0,
        viewportTop: 0,
    });
};

const visibleTrackingSignatureForResult = (doc, visibleSegmentsResult, extraParts = []) => {
    const visibleSegments = visibleSegmentsResult?.visibleSegments ?? [];
    const progress = doc?.manabi_articleReadingProgress || {};
    const isEbookDoc = isEbookContentDocument(doc);
    const trackingEnabledForSignature = doc?.body?.dataset?.mnbTrackingEnabled === 'true'
        || (isEbookDoc && doc?.manabi_trackedWordsInitialized === true);
    return [
        visibleSegments
            .map((item) => item?.node?.id || item?.segmentIdentifier || item?.node?.getAttribute?.('id') || '')
            .join(','),
        `trackedInit=${doc?.manabi_trackedWordsInitialized === true}`,
        `ebookTrackedInit=${isEbookDoc ? doc?.manabi_ebookTrackingInitialized === true : 'n/a'}`,
        `trackingEnabled=${trackingEnabledForSignature}`,
        `highlightsEnabled=${doc?.body?.dataset?.mnbTrackingHighlightsEnabled || ''}`,
        `learningVisibility=${doc?.body?.dataset?.mnbLearningStatusVisibility || ''}`,
        `colorScheme=${doc?.body?.dataset?.mnbColorScheme || doc?.documentElement?.dataset?.mnbColorScheme || ''}`,
        `subscriptionActive=${doc?.body?.dataset?.mnbSubscriptionIsActive || ''}`,
        `subscriptionPreview=${doc?.body?.dataset?.mnbEbookSubscriptionPreviewPage || ''}`,
        `statusFilter=${doc?.body?.dataset?.mnbStatusFilter || ''}`,
        `showFamiliar=${doc?.body?.dataset?.mnbShowFamiliar || ''}`,
        `showKnown=${doc?.body?.dataset?.mnbShowKnown || ''}`,
        `tracking=${doc?.manabi_trackingModelVersion || 0}`,
        `readSeg=${Array.isArray(progress.readSegmentIdentifiers) ? progress.readSegmentIdentifiers.length : 0}`,
        `readSen=${Array.isArray(progress.sentenceIdentifiersRead) ? progress.sentenceIdentifiersRead.length : 0}`,
        `finished=${progress.articleMarkedAsFinished === true}`,
        `entry=${visibleSegmentPreparedEntrySignature(visibleSegments)}`,
        ...extraParts,
    ].join('|');
};

const hydrationItemForSegmentNode = (segmentNode, bootstrap = null) => {
    if (segmentNode?.tagName?.toLowerCase?.() !== 'm-m' || segmentNode.closest?.('.tippy-box')) {
        return null;
    }
    const metadata = segmentMetadataForNode(segmentNode, bootstrap);
    const segmentIdentifier = segmentIdentifierForNode(segmentNode, bootstrap, metadata);
    if (!segmentIdentifier) {
        return null;
    }
    const sentenceNode = segmentNode.closest(manabiReaderSentenceSelector);
    return prepareVisibleSegmentItem({
        node: segmentNode,
        rect: null,
        rects: [],
        segmentIdentifier,
        segmentIdentifierAliases: segmentIdentifierAliasesForNode(segmentNode, bootstrap, metadata),
        sentenceIdentifier: sentenceIdentifierForNode(sentenceNode),
        segmentMetadata: metadata,
    }, bootstrap);
};

const hydrateVisibleTrackingStatusesForVisibleSegments = createVisibleStatusHydrator({
    isDocumentLike, segmentMetadataBootstrap, orderedSegmentNodesForDocument,
    prepareVisibleSegmentsResult, hydrationItemForSegmentNode, visibleTrackingSignatureForResult,
    performanceNowMs, manabiTimelineMeasure,
});

const buildVisiblePageTrackingStates = (
    doc,
    articleReadingProgress,
    visibleRange = null,
    visibleSegmentsResult = null,
    recentPageMarkUndoOffer = null
) => {
    const nativeSidecarContentFingerprint =
        doc?.body?.dataset?.mnbNativeSidecarContentFingerprint || '';
    const normalizedProgress = normalizeArticleReadingProgress(articleReadingProgress);
    const readSegmentIdentifiers = new Set(normalizedProgress.readSegmentIdentifiers);
    const readSentenceIdentifiers = new Set(normalizedProgress.sentenceIdentifiersRead);
    const hasAnyMarkedReadContent = readSegmentIdentifiers.size > 0
        || normalizedProgress.sentenceIdentifiersRead.length > 0;
    const resolvedVisibleSegmentsResult = visibleSegmentsResult || collectVisibleSegmentNodesFromRange(doc, visibleRange);
    const {
        visibleSegments,
        viewportWidth,
        viewportHeight,
        totalSegmentCount,
        hiddenTooltipCount,
        missingIdentifierCount,
        outOfViewportCount,
    } = resolvedVisibleSegmentsResult;
    const bootstrap = resolvedVisibleSegmentsResult?.segmentMetadataBootstrap || segmentMetadataBootstrap(doc);
    const clusterAxis = !!doc?.body?.classList?.contains?.('reader-vertical-writing') ? 'block' : 'inline';
    let recoveredTextSearchStringCount = 0;
    let skippedMissingSearchStringCount = 0;
    const dedupedSegments = new Map();
    const visibleSegmentIdentifiers = new Set(
        visibleSegments
            .map((item) => item.segmentIdentifier)
            .filter((identifier) => typeof identifier === 'string' && identifier.length > 0)
    );
    const visibleSegmentItemsByIdentifier = new Map();
    for (const item of visibleSegments) {
        if (typeof item.segmentIdentifier === 'string' && item.segmentIdentifier.length > 0) {
            visibleSegmentItemsByIdentifier.set(item.segmentIdentifier, item);
        }
    }
    const segmentMatchesReadProgress = (segmentIdentifier) =>
        visibleMarkReadSegmentIsRead(segmentIdentifier, {
            ...visibleSegmentItemsByIdentifier.get(segmentIdentifier),
            // Membership comes from the native sidecar, including fragments
            // whose rendered sentence wrapper is only a partial view.
            sentenceIdentifier: bootstrap.byID?.get?.(segmentIdentifier)?.sentenceID,
        }, readSegmentIdentifiers, readSentenceIdentifiers);
    const visibleSegmentIdentifierList = Array.from(visibleSegmentIdentifiers);
    const unreadVisibleSegmentIdentifiers = visibleSegmentIdentifierList
        .filter((segmentIdentifier) => !segmentMatchesReadProgress(segmentIdentifier));
    const readVisibleSegmentIdentifiers = visibleSegmentIdentifierList
        .filter((segmentIdentifier) => segmentMatchesReadProgress(segmentIdentifier));
    const unreadVisibleSegmentCount = unreadVisibleSegmentIdentifiers.length;
    const isRead = visibleSegmentIdentifiers.size > 0 && unreadVisibleSegmentCount === 0;
    const readSegmentIdentifierSample = Array.from(readSegmentIdentifiers).slice(0, 5);
    const visibleSegmentIdentifierSample = visibleSegmentIdentifierList.slice(0, 5);
    const visibleSegmentIdentifierAliasSample = visibleSegmentIdentifierList
        .slice(0, 3)
        .map((segmentIdentifier) => {
            const aliases = visibleSegmentItemsByIdentifier.get(segmentIdentifier)?.segmentIdentifierAliases;
            return Array.isArray(aliases) ? aliases.join('|') : segmentIdentifier;
        });
    const unreadVisibleSegmentIdentifierSample = unreadVisibleSegmentIdentifiers.slice(0, 5);
    const readVisibleSegmentIdentifierSample = readVisibleSegmentIdentifiers.slice(0, 5);
    const visibleReadSentenceIntersectionCount = Array.from(new Set(
        visibleSegments
            .map((item) => item.sentenceIdentifier)
            .filter((identifier) => typeof identifier === 'string' && identifier.length > 0)
    ))
        .filter((identifier) => readSentenceIdentifiers.has(identifier))
        .length;
    if (isRead) {
        const canUnmark = matchesVisiblePageUndoOffer(
            doc, normalizedProgress, recentPageMarkUndoOffer, visibleSegmentIdentifierList, bootstrap
        );
        const states = [{
            id: 'visible-screen',
            payload: {
                stableIdentityVersion: stableEbookSegmentIdentityVersion,
                nativeSidecarContentFingerprint,
                segments: [],
                sentenceIdentifiers: [],
            },
            unmarkPayload: canUnmark ? {
                stableIdentityVersion: recentPageMarkUndoOffer.stableIdentityVersion,
                nativeSidecarContentFingerprint: recentPageMarkUndoOffer.nativeSidecarContentFingerprint,
                segments: recentPageMarkUndoOffer.segments,
                sentenceIdentifiers: recentPageMarkUndoOffer.sentenceIdentifiers,
                desiredState: 'unmarked',
                expectedManualSupportRevision: recentPageMarkUndoOffer.manualSupportRevision,
            } : null,
            isRead,
            canUnmark,
            hasAnyMarkedReadContent,
            unreadVisibleSegmentCount,
            visibleSegmentCount: visibleSegmentIdentifiers.size,
            fullLabel: canUnmark ? 'Unmark as Read' : 'Read',
            shortLabel: canUnmark ? 'Unmark' : 'Read',
        }];
        return {
            states,
            diagnostics: {
                documentURL: doc.location?.href || null,
                viewportWidth,
                viewportHeight,
                clusterAxis,
                totalSegmentCount,
                visibleSegmentCount: visibleSegments.length,
                hiddenTooltipCount,
                missingIdentifierCount,
                outOfViewportCount,
                recoveredTextSearchStringCount,
                skippedMissingSearchStringCount,
                clusterCount: 1,
                stateCount: states.length,
                completedStateCount: 1,
                readSegmentCount: readSegmentIdentifiers.size,
                readSentenceCount: normalizedProgress.sentenceIdentifiersRead.length,
                visibleReadIntersectionCount: readVisibleSegmentIdentifiers.length,
                visibleReadSentenceIntersectionCount,
                visibleSegmentIdentifierSample,
                visibleSegmentIdentifierAliasSample,
                readSegmentIdentifierSample,
                unreadVisibleSegmentIdentifierSample,
                readVisibleSegmentIdentifierSample,
            },
        };
    }
    const selectedMetadata = visibleMarkReadSidecarSelection({
        visibleSegmentIdentifiers: unreadVisibleSegmentIdentifiers,
        metadataByID: bootstrap.byID,
        segmentIDsBySentenceID: bootstrap.segmentIDsBySentenceID,
    });
    for (const metadata of selectedMetadata || []) {
        const sidecarSentence = bootstrap.sentenceArchive?.get?.(metadata.sentenceID);
        const searchString = metadata.s || metadata.ns || metadata.x || '';
        dedupedSegments.set(metadata.sid, {
            jmdictEntryIds: segmentEntryIDsForMetadata(metadata, 'jmdict'),
            jmnedictEntryIds: segmentEntryIDsForMetadata(metadata, 'jmnedict'),
            searchString,
            displayText: metadata.x || searchString,
            runtimeElementID: metadata.i,
            stableSegmentID: metadata.sid,
            segmentIdentifier: metadata.sid,
            sentenceIdentifier: metadata.sentenceID,
            exampleSentence: sidecarSentence?.sentenceHTML ?? null,
            exampleSentenceJMDictIDs: sidecarSentence?.sentenceJMDictIDs ?? null,
        });
    }
    // The native transaction derives sentence completion from its current
    // committed support. Page Mark never extends its selection offscreen.
    const sentenceIdentifiers = [];
    const states = dedupedSegments.size > 0 ? [{
        id: 'visible-screen',
        payload: {
            stableIdentityVersion: stableEbookSegmentIdentityVersion,
            nativeSidecarContentFingerprint,
            segments: Array.from(dedupedSegments.values()),
            sentenceIdentifiers,
        },
        isRead,
        canUnmark: false,
        visiblePageStableSegmentIDs: missingIdentifierCount === 0 ? visibleSegmentIdentifierList : [],
        hasAnyMarkedReadContent,
        unreadVisibleSegmentCount,
        visibleSegmentCount: visibleSegmentIdentifiers.size,
        fullLabel: isRead ? 'Read' : 'Mark Read',
        shortLabel: isRead ? 'Read' : 'Mark Read',
    }] : [];
    return {
        states,
        diagnostics: {
            documentURL: doc.location?.href || null,
            viewportWidth,
            viewportHeight,
            clusterAxis,
            totalSegmentCount,
            visibleSegmentCount: visibleSegments.length,
            hiddenTooltipCount,
            missingIdentifierCount,
            outOfViewportCount,
            recoveredTextSearchStringCount,
            skippedMissingSearchStringCount,
            clusterCount: visibleSegments.length > 0 ? 1 : 0,
            stateCount: states.length,
            completedStateCount: states.filter((state) => state.isRead).length,
            readSegmentCount: readSegmentIdentifiers.size,
            readSentenceCount: normalizedProgress.sentenceIdentifiersRead.length,
            visibleReadIntersectionCount: readVisibleSegmentIdentifiers.length,
            visibleReadSentenceIntersectionCount,
            visibleSegmentIdentifierSample,
            visibleSegmentIdentifierAliasSample,
            readSegmentIdentifierSample,
            unreadVisibleSegmentIdentifierSample,
            readVisibleSegmentIdentifierSample,
        },
    };
};

// Both the live control and the incoming card use the same native receipt,
// validated against the visible sidecar. Only the live control sends commands.
const matchesVisiblePageUndoOffer = (doc, progress, offer, identifiers, bootstrap) => {
    if (!offer || offer.document !== doc || progress?.manualOverlayUnmarkEnabled !== true
        || progress.articleMarkedAsFinished === true
        || typeof offer.manualSupportRevision !== 'string' || !offer.manualSupportRevision
        || offer.manualSupportRevision !== progress.manualSupportRevision
        || (Number.isFinite(offer.expiresAtMs) && Date.now() >= offer.expiresAtMs)
        || !Array.isArray(offer.segments) || !offer.segments.length
        || !offer.stableSegmentIDSet?.size) return false;
    const selection = visibleMarkReadSidecarSelection({
        visibleSegmentIdentifiers: identifiers,
        metadataByID: bootstrap?.byID,
        segmentIDsBySentenceID: bootstrap?.segmentIDsBySentenceID,
    });
    if (!selection) return false;
    const targets = offer.stableSegmentIDSet;
    const overlap = selection.filter(item => targets.has(item.sid)).length;
    if (overlap === targets.size || (targets.size >= 4 && overlap / targets.size >= 0.85)) return true;
    // On a mostly read page, the submitted Mark can be just one word at a
    // clipped edge. Recognize the original viewport using its full sidecar
    // selection. Undo still sends the native receipt's exact command.
    const originalPage = offer.visiblePageStableSegmentIDSet;
    if (!originalPage?.size) return false;
    const pageOverlap = selection.filter(item => originalPage.has(item.sid)).length;
    return pageOverlap >= Math.max(originalPage.size, selection.length) * 0.85;
};

const isZip = async (file) => {
    const arr = new Uint8Array(await file.slice(0, 4).arrayBuffer())
    return arr[0] === 0x50 && arr[1] === 0x4b && arr[2] === 0x03 && arr[3] === 0x04
}

const makeNativeSource = makeNativeEbookSource
const makeFileSource = file => ({ kind: 'file', file })

const fetchNativeEntries = async (source) => {
    const request = nativeEbookRequest('entries', source.url, source)
    const response = await fetch(request.url, { headers: request.headers })
    if (!response.ok) throw new Error(`Failed to load native EPUB entries: ${response.status}`)
    return response.json()
}

const fetchNativeEntryResponse = async (source, subpath, signal = null) => {
    const request = nativeEbookRequest('entry', source.url, { ...source, subpath })
    const response = await fetch(request.url, { headers: request.headers, signal: signal ?? undefined })
    return response.ok ? response : null
}

const readNativeEntryText = async (response) => {
    if (!response) return null
    const arrayBuffer = await response.arrayBuffer()
    const charset = response.headers?.get?.('content-type')?.match(/charset=([^;]+)/i)?.[1]?.trim() || 'utf-8'
    let decoder
    try {
        decoder = new TextDecoder(charset)
    } catch (_error) {
        decoder = new TextDecoder('utf-8')
    }
    return decoder.decode(arrayBuffer)
}

const readNativeEntryBlob = async (response) => {
    if (!response) return null
    const arrayBuffer = await response.arrayBuffer()
    const mimeType = response.headers?.get?.('content-type') || ''
    return new Blob([arrayBuffer], mimeType ? { type: mimeType } : undefined)
}

const makeNativeEpubLoader = async (source, { isCurrent = () => true, nativeBootstrap = null } = {}) => {
    const url = source.url
    if (!isCurrent()) throw readerOpenSupersededError()
    const hasValidBootstrap =
        source.packageSessionID != null
        && nativeBootstrap != null
        && Array.isArray(nativeBootstrap.entries)
        && typeof nativeBootstrap.packageDocumentPath === 'string'
        && nativeBootstrap.packageDocumentPath.length > 0
    const {
        entries: rawEntries = [],
        packageDocumentPath = null,
        preloadedTextEntries: rawPreloadedTextEntries = null,
        preloadedTexts: rawBootstrapPreloadedTexts = null,
        initialSectionWritingDirections = null,
    } = hasValidBootstrap
        ? nativeBootstrap
        : await fetchNativeEntries(source)
    if (source.packageSessionID != null && (typeof packageDocumentPath !== 'string' || !packageDocumentPath)) {
        throw new Error('Missing native EPUB rendition')
    }
    if (!isCurrent()) throw readerOpenSupersededError()
    const preloadedTextEntries = new Map()
    const bootstrapTexts = rawBootstrapPreloadedTexts ?? rawPreloadedTextEntries
    if (bootstrapTexts && typeof bootstrapTexts === 'object') {
        for (const [key, value] of Object.entries(bootstrapTexts)) {
            if (typeof key === 'string' && typeof value === 'string') {
                preloadedTextEntries.set(key, value)
            }
        }
    }
    const entries = rawEntries.map(function(entry) {
        return {
            filename: entry.path,
            uncompressedSize: entry.size ?? 0,
        };
    })
    const sizeMap = new Map(entries.map(function(entry) { return [entry.filename, entry.uncompressedSize]; }))
    const entryNames = new Set(entries.map(function(entry) { return entry.filename; }))
    let destroyed = false
    const isActive = () => !destroyed && isCurrent()
    const replaceText = makeReplaceText({
        allowForegroundHTML: false,
        nativeSource: source,
        isCurrent: isActive,
    })
    const loadText = async (name, { signal = null } = {}) => {
        if (signal?.aborted || !isActive() || !entryNames.has(name)) {
            return null
        }
        if (preloadedTextEntries.has(name)) {
            const text = preloadedTextEntries.get(name)
            preloadedTextEntries.delete(name)
            return isActive() ? text : null
        }
        const response = await fetchNativeEntryResponse(source, name, signal)
        if (!isActive()) return null
        const text = await readNativeEntryText(response)
        return isActive() ? text : null
    }
    const replaceURL = makeReplaceURL(url, loadText, {
        isCurrent: isActive,
        packageSessionID: source.packageSessionID,
        initialSectionWritingDirections,
    })
    return {
        entries,
        loadText,
        loadBlob: async (name) => {
            if (!isActive() || !entryNames.has(name)) {
                return null
            }
            const response = await fetchNativeEntryResponse(source, name)
            if (!isActive()) return null
            const blob = await readNativeEntryBlob(response)
            return isActive() ? blob : null
        },
        getSize: name => isActive() ? (sizeMap.get(name) ?? 0) : 0,
        replaceText,
        replaceURL,
        sourceURL: url,
        packageDocumentPath: source.packageSessionID == null ? null : packageDocumentPath,
        destroy: () => {
            if (destroyed) return false
            destroyed = true
            replaceText.destroy?.()
            replaceURL.destroy?.()
            preloadedTextEntries.clear()
            entryNames.clear()
            sizeMap.clear()
            entries.length = 0
            return true
        },
    }
}

const closeZipReader = reader => {
    try {
        const result = reader?.close?.()
        Promise.resolve(result).catch(() => {})
    } catch (_error) {}
}

const makeZipLoader = async (file, { isCurrent = () => true } = {}) => {
    if (!isCurrent()) throw readerOpenSupersededError()
    const {
        configure,
        ZipReader,
        BlobReader,
        TextWriter,
        BlobWriter
    } =
    await import('./vendor/zip.js')
    if (!isCurrent()) throw readerOpenSupersededError()
    configure({
        useWebWorkers: false
    })
    const reader = new ZipReader(new BlobReader(file))
    let entries
    try {
        entries = await reader.getEntries()
        if (!isCurrent()) throw readerOpenSupersededError()
    } catch (error) {
        closeZipReader(reader)
        throw error
    }
    const map = new Map(entries.map(function(entry) { return [entry.filename, entry]; }))
    let destroyed = false
    const isActive = () => !destroyed && isCurrent()
    const load = f => async (name, ...args) => {
        if (!isActive() || !map.has(name)) return null
        const value = await f(map.get(name), ...args)
        return isActive() ? value : null
    }
    const loadText = load(function(entry) { return entry.getData(new TextWriter()); })
    const loadBlob = load(function(entry, type) { return entry.getData(new BlobWriter(type)); })
    const getSize = name => isActive() ? (map.get(name)?.uncompressedSize ?? 0) : 0
    const replaceText = makeReplaceText({ isCurrent: isActive })
    return {
        entries,
        loadText,
        loadBlob,
        getSize,
        replaceText,
        destroy: () => {
            if (destroyed) return false
            destroyed = true
            replaceText.destroy?.()
            map.clear()
            entries.length = 0
            closeZipReader(reader)
            return true
        },
    }
}

const isCBZ = ({
    name,
    type
}) =>
type === 'application/vnd.comicbook+zip' || name.endsWith('.cbz')

const isFBZ = ({
    name,
    type
}) =>
type === 'application/x-zip-compressed-fb2' ||
name.endsWith('.fb2.zip') || name.endsWith('.fbz')

const readerOpenSupersededError = () => {
    const error = new Error('Reader open was superseded')
    error.code = 'reader-open-superseded'
    return error
}

const destroyReaderBook = book => {
    try {
        book?.destroy?.()
    } catch (_error) {}
}

const destroyReaderSource = source => {
    try {
        const result = source?.destroy?.()
        Promise.resolve(result).catch(() => {})
    } catch (_error) {}
}

const initializeEPUBBook = async (EPUB, loader, { deferNavigationParsing = false } = {}) => {
    const book = new EPUB(deferNavigationParsing ? { ...loader, deferNavigationParsing: true } : loader)
    try {
        return await book.init()
    } catch (error) {
        destroyReaderBook(book)
        throw error
    }
}

const getView = async (source, {
    isCurrent = () => true,
    onViewCreated = null,
    deferNavigationParsing = false,
    nativeBootstrap = null,
} = {}) => {
    let book
    const perf = globalThis.__manabiLoadEBookPerf
    if (source?.kind === 'native' && source.url) {
        const t0 = perf ? performance.now() : 0
        const [{ EPUB }, loader] = await Promise.all([
            import('./epub.js'),
            makeNativeEpubLoader(source, { isCurrent, nativeBootstrap }),
        ])
        if (perf) perf.loaderMs = Math.round(performance.now() - t0)
        const t1 = perf ? performance.now() : 0
        book = await initializeEPUBBook(EPUB, loader, { deferNavigationParsing })
        if (perf) perf.bookInitMs = Math.round(performance.now() - t1)
    } else if (source?.kind === 'file' && source.file?.size) {
        const file = source.file
        if (await isZip(file)) {
            const loader = await makeZipLoader(file, { isCurrent })
            try {
                if (isCBZ(file)) {
                    throw new Error('File format not yet supported')
                    //            const { makeComicBook } = await import('./comic-book.js')
                    //            book = makeComicBook(loader, file)
                } else if (isFBZ(file)) {
                    throw new Error('File format not yet supported')
                    //            const { makeFB2 } = await import('./fb2.js')
                    //            const { entries } = loader
                    //            const entry = entries.find(function(entry) { return entry.filename.endsWith('.fb2'); })
                    //            const blob = await loader.loadBlob((entry ?? entries[0]).filename)
                    //            book = await makeFB2(blob)
                } else {
                    const {
                        EPUB
                    } = await import('./epub.js')
                    book = await initializeEPUBBook(EPUB, loader)
                }
            } catch (error) {
                destroyReaderSource(loader)
                throw error
            }
        } else {
            throw new Error('File format not yet supported')
            //        const { isMOBI, MOBI } = await import('./mobi.js')
            //        if (await isMOBI(file)) {
            //            const fflate = await import('./vendor/fflate.js')
            //            book = await new MOBI({ unzlib: fflate.unzlibSync }).open(file)
            //        } else if (isFB2(file)) {
            //            const { makeFB2 } = await import('./fb2.js')
            //            book = await makeFB2(file)
            //        }
        }
    } else {
        throw new Error('File not found')
    }
    if (!book) throw new Error('File type not supported')
    if (!isCurrent()) {
        destroyReaderBook(book)
        throw readerOpenSupersededError()
    }
    const view = document.createElement('foliate-view')
    onViewCreated?.(view)
    if (!isCurrent()) {
        destroyReaderBook(book)
        view.close?.()
        throw readerOpenSupersededError()
    }
    view.dataset.isCache = false;
    view.style.display = 'block';
    view.style.width = '100%';
    view.style.height = '100%';
    view.style.overflow = 'hidden';
    view.style.contain = 'none';
    view.style.pointerEvents = 'auto';
    const readerStage = document.getElementById('reader-stage');
    (readerStage || document.body).append(view);
    forwardShadowErrors(view.shadowRoot);
    try {
        const tViewOpen = perf ? performance.now() : 0
        const opened = await view.open(book)
        if (perf) perf.viewOpenMs = Math.round(performance.now() - tViewOpen)
        if (opened !== true || !isCurrent()) {
            throw readerOpenSupersededError()
        }
    } catch (error) {
        view.close?.()
        view.remove?.()
        throw error
    }

    // Hide scrollbars on the scrolling container inside foliate-paginator's shadow DOM
    const paginator = resolveFoliatePaginator(view);
    if (paginator?.shadowRoot) {
        const style = document.createElement('style');
        style.textContent = `
        #container {
            scrollbar-width: none !important;         /* Firefox */
            -ms-overflow-style: none !important;      /* IE/Edge */
        }
        #container::-webkit-scrollbar {
            display: none !important;                 /* WebKit (macOS/iOS) */
            width: 0 !important;
            height: 0 !important;
        }
    `;
        paginator.shadowRoot.appendChild(style);
        const sideNavWidth = 32;
        document.documentElement.style.setProperty('--side-nav-width', `${sideNavWidth}px`);
        // Also set --side-nav-width on the inner view, so it propagates into the iframe's shadow DOM.
        const syncSideNavWidth = () => {
            const width = getComputedStyle(document.body)
            .getPropertyValue('--side-nav-width').trim();
            if (view) {
                view.style.setProperty('--side-nav-width', width);
                // Also update the renderer's CSS variable, if setSideNavWidth exists
                if (view.renderer && typeof view.renderer.setSideNavWidth === "function") {
                    view.renderer.setSideNavWidth(width);
                }
            }
        };
        window.addEventListener('resize', syncSideNavWidth);
        view.registerCleanup?.(() => {
            window.removeEventListener('resize', syncSideNavWidth);
        });
        syncSideNavWidth();
    }

    return view
}

// Start this fetch while the book is opening. Each section receives the resolved CSS
// as one style mutation after parsing; a child-document link would add a serial custom-
// scheme request between iframe load and columnization.
const bookContentStylesheetURL = new URL('./book-content.css', import.meta.url).href;
const bookContentStylesPromise = fetch(bookContentStylesheetURL).then(response => {
    if (!response.ok) {
        throw new Error(`Unable to load book content stylesheet (${response.status})`);
    }
    return response.text();
});

const $ = document.querySelector.bind(document)

const locales = 'en'
const percentFormat = new Intl.NumberFormat(locales, {
    style: 'percent'
})

const loadingVisualDelayMs = 200;
const navSpinnerMaximumMs = 1200;
const MANABI_DISPLAY_SETTLE_COVER_TIMEOUT_MS = 1500;

const getNativeSlideControllerBridge = nativeEBookSlideBridge;

document.addEventListener('swiftUIWebViewNavigationScrollDocumentChanged', () => {
    const reader = globalThis.reader;
    const renderer = reader?.view?.renderer;
    if (renderer?.pageTurnPreviewActive) renderer.cancelPageTurn?.();
    reader?.resetNativeSlideStateDedupe?.();
    reader?.notifyNativeSlideStateReady?.('documentOwnershipChanged');
});

window.manabiCompleteNativeSlideTurn = async (seq, committed, options = null) => {
    const reader = globalThis.reader;
    const renderer = reader?.view?.renderer;
    if (!renderer || typeof renderer.completeNativeSlideTurn !== 'function') {
        return { ok: false, moved: false };
    }
    if (options?.clearDeferredSwipe === true) {
        renderer.clearDeferredSlideSwipe?.({
            suppressActivePointer: false, maxTouchStartEpochMs: options.maxTouchStartEpochMs,
        });
    }
    return runNativeSlideCommitWithPaint(reader, renderer, {
        seq,
        sourceNavHidden: committed ? options?.sourceNavHidden : null,
        kind: options?.kind ?? 'sameSection',
        direction: typeof options?.direction === 'number' ? options.direction : null,
        committed: Boolean(committed),
        runCommit: () => renderer.completeNativeSlideTurn(seq, committed, options),
    });
};

window.manabiCommitNativeChainedTurn = async (payload = {}) => {
    const reader = globalThis.reader;
    const renderer = reader?.view?.renderer;
    if (!renderer || typeof renderer.commitNativeChainedTurn !== 'function') {
        return { ok: false, committed: false, moved: false };
    }
    // Ending a peek can synchronously resume a queued gesture. Consume only
    // the native-owned contact before allowing that handoff.
    if (Number.isFinite(payload?.maxTouchStartEpochMs)) {
        renderer.clearDeferredSlideSwipe?.({
            suppressActivePointer: false, maxTouchStartEpochMs: payload.maxTouchStartEpochMs,
        });
    }
    return runNativeSlideCommitWithPaint(reader, renderer, {
        seq: payload?.seq ?? null,
        kind: payload?.kind ?? 'sameSection',
        direction: typeof payload?.direction === 'number' ? payload.direction : null,
        sourceNavHidden: payload?.sourceNavHidden,
        committed: true,
        runCommit: () => renderer.commitNativeChainedTurn(payload),
    });
};

async function runNativeSlideCommitWithPaint(reader, renderer, options) {
    const hasSourcePaint = reader && options.kind === 'sameSection' && typeof options.sourceNavHidden === 'boolean';
    const previousSourceNavHidden = reader?.pendingNativeChainedSourceNavHidden ?? null;
    const finishInput = options.committed ? renderer.beginNativeSlideCommit?.() : null;
    try {
        if (hasSourcePaint) reader.pendingNativeChainedSourceNavHidden = options.sourceNavHidden;
        return await runNativeSlideCommitWithTelemetry(reader, renderer, options);
    } finally {
        if (hasSourcePaint) reader.pendingNativeChainedSourceNavHidden = previousSourceNavHidden;
        finishInput?.();
    }
}

async function runNativeSlideCommitWithTelemetry(
    reader,
    renderer,
    { seq = null, kind = 'sameSection', direction = null, sourceNavHidden = null, committed = true, runCommit }
) {
    const nowMs = () => (typeof performance !== 'undefined' && typeof performance?.now === 'function' ? performance.now() : Date.now());
    const startedAt = nowMs();
    const supersededByLiveJump = committed
        && renderer.isNativeSlideTurnSupersededByLiveJump?.(seq, kind) === true;
    let finalizedPeekWithoutScrollRestore = false;
    if (
        committed
        && !supersededByLiveJump
        && renderer.snapshotPeekActive === true
        && typeof reader?.finalizePeekForCommittedTurn === 'function'
    ) {
        reader.finalizePeekForCommittedTurn();
        finalizedPeekWithoutScrollRestore = true;
    }
    const result = await runCommit();
    const scrollDoneAt = nowMs();
    // The renderer releases its lock before the paint waits. A newer
    // jump may now own both the peek suppression and the reveal token.
    if (result?.supersededByChainedJump === true) return result;
    const lostJumpOwnership = () => committed && kind === 'sameSection'
        && renderer.isNativeSlideTurnSupersededByLiveJump?.(seq, kind) === true;
    const supersededReceipt = { ok: true, committed: true, moved: false, supersededByChainedJump: true };
    if (supersededByLiveJump || lostJumpOwnership()) return supersededReceipt;
    if (
        committed
        && result?.moved
        && typeof reader?.waitForPendingNativeSlideRelocatePaint === 'function'
    ) {
        await reader.waitForPendingNativeSlideRelocatePaint();
        if (lostJumpOwnership()) return supersededReceipt;
    }
    if (finalizedPeekWithoutScrollRestore && result?.moved !== true) {
        reader?.cleanupPendingPeekTransitionSuppression?.({ discardDeferredPageProgress: true });
    } else {
        reader?.cleanupPendingPeekTransitionSuppression?.();
    }
    let didSyncSamePageNav = false;
    if (
        committed
        && kind === 'sameSection'
        && result?.ok === true
        && result.committed === true
        && result.moved === false
        && typeof direction === 'number'
        && direction !== 0
        && typeof reader?.applySamePageNativeSlideNavigationVisibility === 'function'
    ) {
        const outcome = await reader.applySamePageNativeSlideNavigationVisibility(
            direction,
            { sourceNavHidden, renderer }
        );
        if (lostJumpOwnership()) return supersededReceipt;
        if (outcome === 'superseded') {
            return { ok: true, committed: false, moved: false, reason: 'paintSuperseded' };
        }
        didSyncSamePageNav = outcome === 'staged';
    }
    const relocateDoneAt = nowMs();
    if (result && typeof result === 'object') {
        if (reader?.navHUD && typeof reader.navHUD.hideNavigationDueToScroll === 'boolean') {
            result.liveNavHidden = reader.navHUD.hideNavigationDueToScroll === true;
        }
        if (typeof reader?.getNativeSlideTrackingSignature === 'function') {
            result.trackingSignature = reader.getNativeSlideTrackingSignature();
        }
        const primaryDoc = getPrimaryRendererContent(renderer)?.doc ?? null;
        if ((result.moved || didSyncSamePageNav) && reader?.pendingSlideHighlightID != null) {
            result.highlightTransition = reader.pendingSlideHighlightID;
            const transition = reader.pendingSlideHighlightTransition;
            if (transition) {
                result.highlightTransitionFromHidden = transition.fromHidden;
                result.highlightTransitionToHidden = transition.toHidden;
            }
        }
        result.traceScrollMs = Math.round((scrollDoneAt - startedAt) * 10) / 10;
        result.traceRelocateWaitMs = Math.round((relocateDoneAt - scrollDoneAt) * 10) / 10;
        result.tracePaintVer = Number(primaryDoc?.manabi_visibleTrackingPaintVersion ?? 0) || 0;
        result.traceMutVer = Number(primaryDoc?.manabi_trackingMutationVersion ?? 0) || 0;
    }
    return result;
}

window.manabiInvalidateEBookSlideSnapshots = (reason = 'manual', reschedule = true, options = null) => {
    const normalizedReason = String(reason || 'manual');
    const liveNavHidden = typeof options?.liveNavHidden === 'boolean' ? options.liveNavHidden : null;
    const isTerminalInvalidation = normalizedReason === 'pageTurnStyleInstant'
        || normalizedReason === 'close'
        || normalizedReason === 'destroy';
    if (!isTerminalInvalidation && globalThis.reader?.view?.renderer?.snapshotPeekActive === true) {
        const prev = globalThis.__manabiDeferredEBookSlideInvalidation;
        const reasonToKeep = prev
            && prev.reason !== 'navHiddenChanged'
            && normalizedReason === 'navHiddenChanged'
            ? prev.reason
            : normalizedReason;
        const deferred = {
            reason: reasonToKeep,
            reschedule: Boolean(reschedule) || Boolean(prev?.reschedule),
        };
        if (liveNavHidden !== null) {
            deferred.liveNavHidden = liveNavHidden;
        } else if (typeof prev?.liveNavHidden === 'boolean') {
            deferred.liveNavHidden = prev.liveNavHidden;
        }
        globalThis.__manabiDeferredEBookSlideInvalidation = deferred;
        return false;
    }
    if (isTerminalInvalidation) {
        globalThis.__manabiDeferredEBookSlideInvalidation = null;
    }
    const bridge = getNativeSlideControllerBridge();
    if (!bridge) return false;
    try {
        const payload = {
            action: 'invalidate',
            reason: normalizedReason,
            reschedule: isTerminalInvalidation ? false : Boolean(reschedule),
        };
        if (liveNavHidden !== null) {
            payload.liveNavHidden = liveNavHidden;
        }
        bridge.postMessage(payload);
        globalThis.reader?.resetNativeSlideStateDedupe?.();
        return true;
    } catch (_error) {
        return false;
    }
};

class Reader {
    #closed = false;
    #snapshotPeekGeneration = 0;
    #navHiddenHarvestRescheduleTimer = null;
    #snapshotPeekSavedState = null;
    #snapshotPeekSavedTransitionSuppressed = null;
    #snapshotPeekSavedReadMarkerTransition = undefined;
    #snapshotPeekPendingPagePaintTransitionRestore = null;
    #snapshotPeekEndTailPending = false;
    #lastPostedNativeSlideStateKey = null;
    #lastPostedNativeSlideTrackingState = null;
    #nativeSlideProgressState = null;
    #nativeSlideSnapshotReadProofs = new WeakMap();
    #nextNativeSlideSnapshotReadProof = 0;
    #deferredTrackingStatusRefreshReason = null;
    #deferredPageTrackingSync = false;
    #deferredNativeSlideStateReadyReason = null;
    #deferredNativeLookupHitTargetRefreshReason = null;
    #slidePaint = new NativeSlidePaintGate();
    #highlightSerial = 0;
    #pendingSlideHighlights = null;
    #pendingNativeChainedSourceNavHidden = null;
    #pageLifetime = {};
    #successfulBookReadPublication = null;
    #markAdvance = new PageMarkAdvance();
    #markReadProducerReadiness = null;
    #pendingNativeMarkReadStateRefresh = null;
    #markReadDiagnosticGeneration = 0;
    #pageActionFeedback = null;
    #markReadBusyOwners = new Map();
    #lifecycleGeneration = 0;
    #initialDisplayGeneration = 0;
    #didDisplaySequence = 0;
    #lastSlidePreviewEndedAtMs = 0;
    #slideCoverSuppressedLoadingIndicator = false;
    #listenerCleanups = new Set();
    #globalBindingCleanups = new Set();
    #documentScopes = new Map();
    #documentScopeSequence = 0;
    #nativePackageSource = null
    #lastPublishedCurrentContentPageKey = null;
    #postInitialOpenWorkHandle = null;
    #pendingPostInitialOpenWork = null;
    #sidebarCloseHandle = null;
    #navButtonOperations = new Set();
    #navButtonOperationSequence = 0;
    #completionActionSequence = 0;
    bookEndcap = null;
    bookActionBridge = null;
    bookReadingRuntime = null;
    #bookPositionRefreshNeeded = false;
    #confirmedTurnAwaitingChapter = null;
    #koSyncOrigin = null;
    async navigateKOSync(location) {
        const runtime = this.bookReadingRuntime;
        const scope = runtime?.state.snapshotScope;
        const origin = scope && location?.commitID ? {
            scope, runtime, renderer: this.view.renderer,
            lifecycleGeneration: this.#lifecycleGeneration,
            accountPresentation: runtime.state.accountPresentation,
            relocationID: 'kosync-' + location.commitID,
            producerOwner: this.#captureProducerEvidence(),
        } : null;
        this.#koSyncOrigin = origin;
        try {
            return await navigateKOSyncLocation(() => globalThis.reader?.view, location);
        } finally {
            if (this.#koSyncOrigin === origin) this.#koSyncOrigin = null;
        }
    }
    #recentPageMarkUndoOffer = null;
    #retiredPageUndoSequence = 0;
    get isClosed() {
        return this.#closed;
    }
    #isLifecycleCurrent(generation) {
        return !this.#closed && this.#lifecycleGeneration === generation;
    }
    #isRendererLifecycleCurrent(generation, renderer) {
        return this.#isLifecycleCurrent(generation)
            && this.view?.renderer === renderer;
    }
    #captureProducerEvidence() {
        // The Core user script owns the opaque token and exact frame. A
        // missing capture rejects this event; it is never relabeled later.
        return captureReaderArticleProducerOwner();
    }
    #invalidateCompletionAction() {
        this.#completionActionSequence += 1;
        this.completionActionBusy = false;
    }
    #listen(target, type, listener, options) {
        if (!target?.addEventListener || typeof listener !== 'function') {
            return () => {};
        }
        target.addEventListener(type, listener, options);
        let active = true;
        const cleanup = () => {
            if (!active) return;
            active = false;
            this.#listenerCleanups.delete(cleanup);
            target.removeEventListener?.(type, listener, options);
        };
        this.#listenerCleanups.add(cleanup);
        return cleanup;
    }
    #beginDocumentScope({ doc, location = null, index = null } = {}) {
        if (!isDocumentLike(doc)) return null;
        this.#releaseDocumentScope(doc, 'document-reloaded');
        const scope = {
            id: ++this.#documentScopeSequence,
            doc,
            location: location ?? doc.location?.href ?? null,
            index: Number.isInteger(index) ? index : null,
            lifecycleGeneration: this.#lifecycleGeneration,
            committed: false,
            cleanups: new Set(),
            animationFrames: new Set(),
        };
        this.#documentScopes.set(doc, scope);
        return scope;
    }
    #isDocumentScopeCurrent(scope, {
        requireCommitted = false,
        requirePrimary = false,
    } = {}) {
        if (!scope || !this.#isLifecycleCurrent(scope.lifecycleGeneration)) return false;
        if (this.#documentScopes.get(scope.doc) !== scope) return false;
        if (requireCommitted && scope.committed !== true) return false;
        if (requirePrimary) {
            const primaryDoc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
            if (primaryDoc !== scope.doc) return false;
        }
        return true;
    }
    #listenInDocumentScope(scope, target, type, listener, options) {
        if (!scope || !target?.addEventListener || typeof listener !== 'function') {
            return () => {};
        }
        target.addEventListener(type, listener, options);
        let active = true;
        const cleanup = () => {
            if (!active) return;
            active = false;
            scope.cleanups.delete(cleanup);
            target.removeEventListener?.(type, listener, options);
        };
        scope.cleanups.add(cleanup);
        return cleanup;
    }
    #scheduleDocumentScopeFrame(scope, callback, options = {}) {
        if (!scope || typeof callback !== 'function') return null;
        const handle = requestAnimationFrame(() => {
            scope.animationFrames.delete(handle);
            if (!this.#isDocumentScopeCurrent(scope, options)) return;
            callback();
        });
        scope.animationFrames.add(handle);
        return handle;
    }
    #releaseDocumentScope(doc, _reason = 'document-unload') {
        const scope = doc ? this.#documentScopes.get(doc) : null;
        if (!scope) return false;
        if (this.#pendingReadAloudMarker?.doc === doc) this.#pendingReadAloudMarker = null;
        if (this.#readAloudMarker?.node.ownerDocument === doc) {
            this.clearReadAloudSentence(this.#readAloudMarker.owner);
        }
        this.#documentScopes.delete(doc);
        for (const handle of scope.animationFrames) cancelAnimationFrame(handle);
        scope.animationFrames.clear();
        for (const cleanup of [...scope.cleanups]) {
            try {
                cleanup();
            } catch (_error) {}
        }
        scope.cleanups.clear();
        if (doc.__manabiMay20BlankTapLoggingOwner === scope) {
            try {
                delete doc.__manabiMay20BlankTapLoggingOwner;
            } catch (_error) {
                doc.__manabiMay20BlankTapLoggingOwner = null;
            }
        }
        return true;
    }
    #releaseAllDocumentScopes(reason = 'reader-close') {
        for (const doc of [...this.#documentScopes.keys()]) {
            this.#releaseDocumentScope(doc, reason);
        }
    }
    #publishCurrentContentPage(reason = 'unspecified', explicitDoc = null) {
        if (this.#closed) return false;
        const primaryContent = getPrimaryRendererContent(this.view?.renderer)
        const doc = explicitDoc ?? primaryContent?.doc ?? null
        if (!isDocumentLike(doc)) return false;
        let currentPageURL = doc.location?.href ?? null;
        const nativeEbookSection = committedNativeEbookSection(
            this.#nativePackageSource, this.view?.book?.sections, primaryContent, doc
        )
        if (!this.#nativePackageSource?.packageSessionID && currentPageURL?.startsWith('blob:')) {
            const sourceHref = doc.body?.dataset?.mnbSourceHref?.trim?.() || '';
            if (sourceHref) {
                currentPageURL = processedSectionURLForHref(window.top.location.href, sourceHref) ?? currentPageURL;
            }
        }
        if (!currentPageURL) return false;
        const key = `${window.top.location.href}\n${currentPageURL}`;
        if (this.#lastPublishedCurrentContentPageKey === key) return false;
        this.#lastPublishedCurrentContentPageKey = key;
        window.webkit?.messageHandlers?.updateCurrentContentPage?.postMessage?.({
            topWindowURL: window.top.location.href,
            currentPageURL,
            reason,
            ...(nativeEbookSection ? { nativeEbookSection } : {}),
        });
        return true;
    }
    #refreshCommittedDocumentAfterFonts(scope, reason) {
        if (!this.#isDocumentScopeCurrent(scope, {
            requireCommitted: true,
            requirePrimary: true,
        })) return false;
        if (isCacheWarmerDocument(scope.doc) || scope.doc.fonts?.status !== 'loaded') {
            return false;
        }
        this.#invalidateVisiblePageSegmentSnapshot(reason);
        this.#scheduleNativeLookupHitTargetRefreshSettle(reason, scope.doc);
        return true;
    }
    #commitDocumentScope(scope, reason = 'document-committed') {
        if (!this.#isDocumentScopeCurrent(scope)) return false;
        scope.committed = true;
        if (!this.#isDocumentScopeCurrent(scope, { requirePrimary: true })) return true;
        this.#publishCurrentContentPage(reason, scope.doc);
        const sourceHref = scope.doc?.body?.dataset?.mnbSourceHref || null;
        if (!isCacheWarmerDocument(scope.doc)) {
            this.#scheduleDocumentScopeFrame(scope, () => {
                window.manabi_recordLiveSettledSection?.(sourceHref);
            }, { requireCommitted: true, requirePrimary: true });
        }
        this.#refreshCommittedDocumentAfterFonts(scope, `${reason}.fonts-ready`);
        if (MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) {
            this.#schedulePageTrackingSync(reason, scope.doc, 2);
        }
        return true;
    }
    #currentPageTrackingDocument(explicitDoc = null) {
        const doc = getCurrentRendererDocument(this.view?.renderer, explicitDoc);
        if (!isDocumentLike(doc)) return null;
        const scope = this.#documentScopes.get(doc);
        if (scope && !this.#isDocumentScopeCurrent(scope, {
            requireCommitted: true,
            requirePrimary: true,
        })) {
            return null;
        }
        return doc;
    }
    #bindGlobal(target, key, value) {
        if (!target || typeof key !== 'string') return () => {};
        target[key] = value;
        let active = true;
        const cleanup = () => {
            if (!active) return;
            active = false;
            this.#globalBindingCleanups.delete(cleanup);
            if (target[key] === value) {
                try {
                    delete target[key];
                } catch (_error) {
                    target[key] = undefined;
                }
            }
        };
        this.#globalBindingCleanups.add(cleanup);
        return cleanup;
    }
    #removeOwnedListenersAndBindings() {
        for (const cleanup of [...this.#listenerCleanups]) {
            try {
                cleanup();
            } catch (_error) {}
        }
        for (const cleanup of [...this.#globalBindingCleanups]) {
            try {
                cleanup();
            } catch (_error) {}
        }
    }
    #finishNavButtonOperations() {
        for (const operation of [...this.#navButtonOperations]) {
            operation.finish?.();
        }
    }
    #readerClosedPageTurnResult(phase = 'reader-closed') {
        return {
            ignored: true,
            reason: 'readerClosed',
            failureReason: 'readerClosed',
            readerLifecyclePhase: phase,
            moved: false,
            movementNotOwned: true,
            movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
        };
    }
    close(reason = 'unspecified') {
        if (this.#closed) return false;
        this.#closed = true;
        this.#pendingReadAloudMarker = null;
        this.clearReadAloudSentence(this.#readAloudMarker?.owner);
        this.#snapshotPeekGeneration += 1;
        clearTimeout(this.#pendingSlideHighlights?.fallback);
        this.#pendingSlideHighlights = null;
        clearTimeout(this.#navHiddenHarvestRescheduleTimer);
        this.#navHiddenHarvestRescheduleTimer = null;
        const savedPeekState = this.#snapshotPeekSavedState;
        savedPeekState?.restorePagePaint?.();
        const pendingPagePaintRestore = this.#snapshotPeekPendingPagePaintTransitionRestore;
        this.#snapshotPeekPendingPagePaintTransitionRestore = null;
        try { pendingPagePaintRestore?.(); } catch (_error) {}
        this.#snapshotPeekSavedState = null;
        this.#snapshotPeekSavedTransitionSuppressed = null;
        if (this.#snapshotPeekSavedReadMarkerTransition !== undefined && document.body) {
            try {
                if (this.#snapshotPeekSavedReadMarkerTransition === null) {
                    document.body.removeAttribute?.('data-page-read-marker-transition');
                } else {
                    document.body.setAttribute?.('data-page-read-marker-transition', this.#snapshotPeekSavedReadMarkerTransition);
                }
            } catch (_error) {}
        }
        this.#snapshotPeekSavedReadMarkerTransition = undefined;
        this.#snapshotPeekEndTailPending = false;
        this.#deferredTrackingStatusRefreshReason = null;
        this.#deferredPageTrackingSync = false;
        this.#deferredNativeSlideStateReadyReason = null;
        if (savedPeekState?.navBar?.classList) {
            try {
                const targetNavBarHidden = typeof this.navHUD?.hideNavigationDueToScroll === 'boolean'
                    ? this.navHUD.hideNavigationDueToScroll
                    : Boolean(savedPeekState.savedNavBarHidden);
                savedPeekState.navBar.classList.toggle?.('nav-hidden-due-to-scroll', targetNavBarHidden);
                this.navHUD?._applyLabelVariant?.();
            } catch (_error) {}
        }
        try {
            document.documentElement?.classList?.remove?.('mnb-snapshot-peek-no-transition');
        } catch (_error) {}
        globalThis.__manabiDeferredEBookSlideInvalidation = null;
        try {
            getNativeSlideControllerBridge()?.postMessage?.({
                action: 'invalidate',
                reason: 'close',
                reschedule: false,
            });
        } catch (_error) {}
        this.#markAdvance.cancel();
        // Dispose transport while the original generation still identifies
        // the current chapter. The coordinator compares exact ownership and
        // closes its own admissions; reentrant Reader close sees #closed.
        this.nativeMarkReadRequestCoordinator?.close?.();
        this.#markReadProducerReadiness?.close();
        this.#markReadProducerReadiness = null;
        this.#pendingNativeMarkReadStateRefresh = null;
        ++this.#markReadDiagnosticGeneration;
        this.#markReadBusyOwners.clear();
        this.#pageActionFeedback = null;
        this.#pendingCommittedUnmarkProjection = null;
        this.#renderPageTrackingButtons('reader-closed');
        this.#lifecycleGeneration += 1;
        this.#relocateSequence += 1;
        this.visiblePageCollectionGeneration += 1;
        this.nativeLookupHitTargetRefreshGeneration += 1;

        const restoreOwner = lastPositionRestoreCoordinator.current;
        if (restoreOwner?.context?.reader === this) {
            lastPositionRestoreCoordinator.cancel(
                restoreOwner,
                `reader-closed:${reason}`
            );
            resetRestoreTransactionGlobals();
        }

        this.#cancelScheduledJumps();
        this.#publishConfirmedPageTurnProgress?.cancel?.();
        this.#deferredPageProgress = null;
        this.#debouncedReadingProgress?.cancel?.();
        this.#bookPositionRefreshNeeded = false;
        this.#confirmedTurnAwaitingChapter = null;
        clearTimeout(this.loadingVisualTimer);
        this.loadingVisualTimer = null;
        clearTimeout(this.#postInitialOpenWorkHandle);
        this.#postInitialOpenWorkHandle = null;
        this.#pendingPostInitialOpenWork = null;
        clearTimeout(this.#sidebarCloseHandle);
        this.#sidebarCloseHandle = null;

        const cancelFrameField = (field) => {
            if (this[field] == null) return;
            cancelAnimationFrame(this[field]);
            this[field] = null;
        };
        for (const field of [
            'pageTrackingRetryHandle',
            'pageTrackingDeferredHandle',
            'pageTrackingDeferredFrameHandle',
            'nativeMarkReadStateRefreshHandle',
            'initialPaginatorSettleHandle',
            'nativeLookupHitTargetRefreshHandle',
        ]) {
            cancelFrameField(field);
        }
        clearTimeout(this.nativeLookupHitTargetRefreshFallbackHandle);
        this.nativeLookupHitTargetRefreshFallbackHandle = null;
        this.pageTrackingDeferredReadyCleanup?.();
        this.pageTrackingDeferredReadyCleanup = null;
        for (const key of ['l', 'r']) {
            if (this.#chevronFadeAnimationFrames[key] != null) {
                cancelAnimationFrame(this.#chevronFadeAnimationFrames[key]);
                this.#chevronFadeAnimationFrames[key] = null;
            }
            this.#chevronFadeAnimationCleanup[key]?.();
            this.#chevronFadeAnimationCleanup[key] = null;
            this.#releaseSideNavChevronHoverSuppression(key);
        }

        const queuedPageTurnRun = this.#queuedPageTurnRun;
        this.#queuedPageTurnRun = null;
        queuedPageTurnRun?.resolve?.(
            this.#readerClosedPageTurnResult('queued-page-turn')
        );
        this.#pageTurnInFlight = false;

        this.#resolveInitialDisplaySettled(`reader-closed:${reason}`);
        this.#resolveDisplaySettledWaiters(`reader-closed:${reason}`);
        this.#finishNavButtonOperations();
        this.navHUD?.destroy?.();
        this.#releaseAllDocumentScopes(`reader-closed:${reason}`);
        this.#nativePackageSource = null
        this.#lastPublishedCurrentContentPageKey = null;
        this.#removeOwnedListenersAndBindings();
        resetReaderTransientState(globalThis, {
            owner: this,
            currentOwner: globalThis.reader,
        });

        this.#tocView?.element?.remove?.();
        this.#tocView = null;
        this.#bookForSidebarCover = null;
        this.#sidebarCoverLoadPromise = null;
        if (this.#sidebarCoverObjectURL) {
            URL.revokeObjectURL(this.#sidebarCoverObjectURL);
            this.#sidebarCoverObjectURL = null;
        }
        $('#side-bar-cover')?.removeAttribute?.('src');

        this.#retireRecentPageMarkUndoOffer('reader-closed');
        this.bookReadingRuntime?.close();
        this.bookReadingRuntime = null;
        this.bookEndcap?.destroy();
        this.bookActionBridge?.close();
        this.bookEndcap = null;
        this.bookActionBridge = null;
        const view = this.view;
        this.view = null;
        view?.close?.();
        view?.remove?.();
        return true;
    }
    #show(btn, show = true) {
        if (show) {
            if (btn.hidden) {
                btn.hidden = false;
            }
            if (btn.style.visibility !== 'visible') {
                btn.style.visibility = 'visible';
            }
        } else {
            if (!btn.hidden) {
                btn.hidden = true;
            }
            if (btn.style.visibility !== 'hidden') {
                btn.style.visibility = 'hidden';
            }
        }
    }
    setLoadingIndicator(visible, reason = 'unspecified', {
        paintCommitted = false,
        terminal = false,
        didDisplayPerf = null,
    } = {}) {
        if (this.#closed) return;
        const body = document.body;
        if (!body) return;
        const loadingIndicator = document.getElementById('loading-indicator');
        const previousVisible = body.classList.contains('loading');
        const nextVisible = !!visible;
        if (nextVisible) {
            if (!previousVisible) {
                this.hasReachedLoadingDidDisplayBoundary = false;
            }
            this.loadingPaintPending = true;
        } else if (this.loadingPaintPending) {
            // Successful navigation waits for didDisplay; a terminal restore has
            // no later paint event guaranteed to release this input-blocking cover.
            if (!paintCommitted && !terminal) {
                manabiTimelineMark('loadingIndicator.clearRetainedForPaint', {
                    reason,
                    previousVisible,
                    bodyLoading: body.classList.contains('loading'),
                    bodyLoadingVisual: body.classList.contains('loading-visual'),
                    indicatorHidden: loadingIndicator?.hasAttribute?.('hidden') ?? null,
                });
                return;
            }
            this.loadingPaintPending = false;
        }
        if (nextVisible) {
            loadingIndicator?.removeAttribute?.('hidden');
            const requiresImmediateVisual = reason === 'loadEBook.start' || reason === 'reader.open';
            if (requiresImmediateVisual) {
                clearTimeout(this.loadingVisualTimer);
                this.loadingVisualTimer = null;
                body.classList.add('loading-visual');
            } else if (!previousVisible && !this.loadingVisualTimer) {
                this.loadingVisualTimer = setTimeout(() => {
                    this.loadingVisualTimer = null;
                    if (document.body?.classList?.contains?.('loading')) {
                        document.body.classList.add('loading-visual');
                    }
                }, loadingVisualDelayMs);
            }
        }
        body.classList.toggle('loading', nextVisible);
        if (!nextVisible) {
            clearTimeout(this.loadingVisualTimer);
            this.loadingVisualTimer = null;
            body.classList.remove('loading-visual');
            loadingIndicator?.setAttribute?.('hidden', '');
        }
        if (!nextVisible) {
            this.#flushPendingNativeLookupHitTargetRefresh('loading-cleared');
            this.#flushPendingBookContentHideNavigationDueToScroll('loading-cleared');
            this.#flushPendingNativeMarkReadStateRefresh('loading-cleared', { synchronous: true });
        }
        if (previousVisible !== nextVisible || (terminal && !nextVisible) || (nextVisible && reason === 'loadEBook.start')) {
            const loadingSource = nextVisible ? 'loading-started' : 'loading-cleared';
            const extra = didDisplayPerf ? { didDisplayPerf } : null;
            if (typeof this.navHUD?._postNativeOverlayState === 'function') {
                this.navHUD._postNativeOverlayState(loadingSource, extra);
            } else {
                try {
                    window.webkit?.messageHandlers?.ebookNativeOverlayState?.postMessage?.({
                        isLoading: nextVisible,
                        loadingOnly: true,
                        source: loadingSource,
                        ...(extra || null),
                    });
                } catch (_error) {}
            }
        }
        manabiTimelineMark('loadingIndicator.state', {
            reason,
            requestedVisible: nextVisible,
            previousVisible,
            bodyLoading: body.classList.contains('loading'),
            bodyLoadingVisual: body.classList.contains('loading-visual'),
            indicatorHidden: loadingIndicator?.hasAttribute?.('hidden') ?? null,
            timerPending: this.loadingVisualTimer != null,
        });
    }
    finishRestoreLoading(settleResult, reason) {
        const hasVisibleContent = settleResult?.settled === true;
        if (!hasVisibleContent) {
            this.setLoadingIndicator(false, `${reason}.terminal`, { terminal: true });
            return;
        }
        const clearReason = `${reason}.visibleContent`;
        if (!this.loadingPaintPending || this.hasReachedLoadingDidDisplayBoundary === true) {
            this.setLoadingIndicator(false, clearReason, { paintCommitted: true });
            return;
        }
        const maxPendingNavigationFrames = 8;
        const scheduleClear = (remainingFrames) => {
            requestAnimationFrame(() => {
                if (this.#closed || !this.loadingPaintPending) {
                    return;
                }
                if (this.view?.renderer?.navigationInFlight === true) {
                    if (remainingFrames > 0) {
                        scheduleClear(remainingFrames - 1);
                    } else {
                        this.setLoadingIndicator(false, `${reason}.navigationInFlightTimeout`, { terminal: true });
                    }
                    return;
                }
                this.setLoadingIndicator(false, clearReason, { paintCommitted: true });
            });
        };
        scheduleClear(maxPendingNavigationFrames);
    }
    #tocView
    #sidebarCurrentHref = null
    #bookForSidebarCover = null
    #sidebarCoverLoadPromise = null
    #sidebarCoverObjectURL = null
    #chevronFadeAnimationFrames = {
        l: null,
        r: null
    }
    #chevronFadeAnimationCleanup = {
        l: null,
        r: null
    }
    #chevronHoverSuppressionCleanup = {
        l: null,
        r: null
    }
    #chevronOpacityState = {
        l: null,
        r: null
    }
    #mainDocumentSwipeState = null;
    #pageTurnInFlight = false;
    #queuedPageTurnRun = null;
    #relocateSequence = 0;
    #explicitRelocationSequence = 0;
    initialDisplaySettled = false;
    hasReachedLoadingDidDisplayBoundary = false;
    initialDisplaySettledPromise = null;
    initialDisplaySettledResolve = null;
    displaySettledSequence = 0;
    displaySettledWaiters = [];
    hasCompletedLastPositionLoadAttempt = false
    hasLoadedLastPosition = false
    markedAsFinished = false;
    completionAction = null;
    completionActionBusy = false;
    lastPercentValue = null;
    #percentJumpPending = false;
    #percentJumpDraft = null;
    #syncPercentJump() {
        const input = $('#percent-jump-input');
        const button = $('#percent-jump-button');
        if (!input || !button) return;
        if (!this.#percentJumpDraft) input.value = this.lastPercentValue ?? '';
        const value = input.valueAsNumber;
        button.disabled = this.#percentJumpPending || !Number.isFinite(value)
            || value < 0 || value > 100 || value === this.lastPercentValue;
    }
    articleReadingProgress = normalizeArticleReadingProgress();
    pageTrackingStates = [];
    // Progress can publish before the reply. A layout invalidation retires
    // tap authority, but the same displayed page may still await its receipt.
    #isPageTrackingBusy(stateID) {
        const owner = this.#markReadBusyOwners.get(stateID);
        if (!owner) return false;
        if (this.#isMarkReadOwnerCurrent(owner)) return true;
        const metrics = this.#displayedPageReadMetrics();
        return !!owner.pendingPage && owner.pendingPage.index === metrics?.index
            && owner.pendingPage.page === metrics?.page && this.#ownsSubmittedMarkReceipt(owner);
    }
    pageTrackingAnimateReadStateIDs = new Set();
    optimisticReadSegmentIdentifiers = new Set();
    optimisticSentenceIdentifiersRead = new Set();
    nativeMarkReadRequestCoordinator = null;
    lastPageTrackingStateSignature = null;
    lastPageTrackingStateSnapshot = null;
    lastRenderedPageTrackingSignature = null;
    #lastPageReadAppearance = null;
    #bookReadPublicationReconciling = false;
    #pendingCommittedUnmarkProjection = null;
    #suspendedMarkGeneration = null;
    pageTrackingStatesGeneration = -1;
    pageTrackingRetryHandle = null;
    pageTrackingDeferredHandle = null;
    pageTrackingDeferredFrameHandle = null;
    pageTrackingDeferredReadyCleanup = null;
    nativeMarkReadStateRefreshHandle = null;
    initialPaginatorSettleHandle = null;
    hasSettledInitialPaginatorLayout = false;
    sameIndexGoToDidDisplaySkips = 0;
    lastCFIPersistenceObservation = null;
    unstableCFIs = new Set();
    visiblePageCollectionGeneration = 0;
    visiblePageSegmentSnapshot = null;
    lastInvalidatedVisiblePageSegmentSnapshot = null;
    nativeLookupHitTargetRefreshHandle = null;
    nativeLookupHitTargetRefreshFallbackHandle = null;
    nativeLookupHitTargetRefreshGeneration = 0;
    pendingNativeLookupHitTargetRefresh = null;
    nativeLookupPublishedFrameKey = null;
    nativeLookupPublishedBookReadingScopeKey = null;
    pendingBookContentHideNavigationDueToScroll = null;
    annotations = new Map()
    annotationsByValue = new Map()
    openSideBar() {
        if (this.#closed) return false
        clearTimeout(this.#sidebarCloseHandle)
        this.#sidebarCloseHandle = null
        $('#dimming-overlay').removeAttribute('hidden')
        $('#side-bar').removeAttribute('hidden')
        $('#dimming-overlay').classList.add('show')
        $('#side-bar').classList.add('show')
        window.manabiInvalidateEBookSlideSnapshots?.('openSideBar', false)
        this.#postNativeSlideStateReady('openSideBar')
        this.#flushPendingPostInitialOpenWork()
        void this.#ensureSidebarCoverLoaded()
        this.#syncSidebarChapter(true)
        return true
    }
    #syncSidebarChapter(force = false) {
        if (!this.#tocView || !$('#side-bar').classList.contains('show')) return
        // View owns the resolved TOC item, including its fragment. Avoid
        // scrolling or reopening collapsed groups on same-chapter page turns.
        const href = this.view?.lastLocation?.tocItem?.href ?? null
        if (!force && href === this.#sidebarCurrentHref) return
        this.#sidebarCurrentHref = href
        this.#tocView.setCurrentHref(href)
    }
    #ensureSidebarCoverLoaded() {
        if (this.#closed) return Promise.resolve()
        if (this.#sidebarCoverLoadPromise) return this.#sidebarCoverLoadPromise
        const coverElement = $('#side-bar-cover')
        if (!coverElement) return Promise.resolve()
        if (coverElement?.getAttribute?.('src')) return Promise.resolve()
        const book = this.#bookForSidebarCover
        if (typeof book?.getCover !== 'function') return Promise.resolve()
        const lifecycleGeneration = this.#lifecycleGeneration
        const loadPromise = Promise.resolve()
            .then(() => book.getCover())
            .then(blob => {
                if (!blob || !this.#isLifecycleCurrent(lifecycleGeneration)) return
                if (this.#sidebarCoverObjectURL) {
                    URL.revokeObjectURL(this.#sidebarCoverObjectURL)
                }
                this.#sidebarCoverObjectURL = URL.createObjectURL(blob)
                coverElement.src = this.#sidebarCoverObjectURL
            })
            .catch(() => {
                if (this.#sidebarCoverLoadPromise === loadPromise) {
                    this.#sidebarCoverLoadPromise = null
                }
            })
        this.#sidebarCoverLoadPromise = loadPromise
        return loadPromise
    }
    closeSideBar() {
        if (this.#closed) return false
        this.#percentJumpDraft = null;
        this.#syncPercentJump();
        clearTimeout(this.#sidebarCloseHandle)
        const lifecycleGeneration = this.#lifecycleGeneration
        $('#dimming-overlay').classList.remove('show')
        $('#side-bar').classList.remove('show')
        this.#sidebarCloseHandle = setTimeout(() => {
            this.#sidebarCloseHandle = null
            if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
            if (!$('#side-bar').classList.contains('show')) {
                $('#dimming-overlay').setAttribute('hidden', '')
                $('#side-bar').setAttribute('hidden', '')
                this.#postNativeSlideStateReady('closeSideBar')
            }
        }, 360)
        return true
    }
    toggleTableOfContents() {
        if ($('#side-bar').classList.contains('show')) {
            this.closeSideBar()
        } else {
            this.openSideBar()
        }
    }
    #nextExplicitRelocationID(source) {
        this.#explicitRelocationSequence += 1;
        return `reader-relocate-${this.#explicitRelocationSequence}-${source}`;
    }
    #cancelScheduledJumps() {
        this.scheduleGoToPageNumber?.cancel?.();
        this.scheduleGoToFraction?.cancel?.();
    }
    async #performExplicitRelocateNavigation(source, operation, isAccepted) {
        this.#cancelScheduledJumps();
        const relocationID = this.#nextExplicitRelocationID(source);
        const ownership = this.navHUD?.requestExplicitRelocateHistoryMutation?.(
            source,
            relocationID
        );
        try {
            const result = await operation(relocationID);
            const accepted = isAccepted(result);
            if (!accepted) {
                this.navHUD?.cancelExplicitRelocateHistoryMutation?.(ownership);
            }
            return accepted;
        } catch (error) {
            this.navHUD?.cancelExplicitRelocateHistoryMutation?.(ownership);
            throw error;
        }
    }
    async _goToDescriptor(descriptor, navigationOptions = {}) {
        if (!descriptor || !this.view) return false;
        this.#cancelScheduledJumps();
        const renderer = this.view.renderer;
        const isScrolled = renderer?.scrolled === true
            || (renderer?.scrolled == null && this.navHUD?.rendererPageSnapshot?.scrolled === true);
        const fractionInSection = historyPageAnchor(descriptor, isScrolled);
        if (fractionInSection != null && renderer?.goTo) {
            try {
                const result = await runWithNavigationIntent({
                    source: 'goToDescriptor',
                    target: 'renderer.goTo',
                    sectionIndex: descriptor.sectionIndex,
                    localSectionIndex: descriptor.localSectionIndex,
                    rendererTotal: descriptor.rendererTotal,
                    fractionInSection,
                    pageItemKey: descriptor.pageItemKey ?? null,
                }, () => this.view.renderer.goTo({
                    index: Math.max(0, Math.round(descriptor.sectionIndex)),
                    anchor: fractionInSection,
                }, navigationOptions));
                return rendererNavigationAccepted(result);
            } catch (error) {
                console.error(error);
                return false;
            }
        }
        if (typeof descriptor.cfi === 'string' && descriptor.cfi) {
            try {
                const result = await runWithNavigationIntent({
                    source: 'goToDescriptor',
                    target: 'view.goTo',
                    cfiLength: descriptor.cfi.length,
                    pageItemKey: descriptor.pageItemKey ?? null,
                }, () => this.view.goTo(descriptor.cfi, navigationOptions));
                return result != null;
            } catch (error) {
                console.error(error);
                return false;
            }
        }
        if (typeof descriptor.fraction === 'number' && Number.isFinite(descriptor.fraction)) {
            return await runWithNavigationIntent({
                source: 'goToDescriptor',
                target: 'view.goToFraction',
                fraction: descriptor.fraction,
                pageItemKey: descriptor.pageItemKey ?? null,
            }, () => this.view.goToFraction(descriptor.fraction, navigationOptions));
        }
        return false;
    }
    async goToHref(href, source = 'unknown', documentIsCurrent = null) {
        const view = this.view;
        if (!view || typeof href !== 'string' || !href) {
            return false;
        }
        return await this.#performExplicitRelocateNavigation(
            'goToHref',
            (relocationID) => runWithNavigationIntent({
                source: 'goToHref',
                target: 'view.goTo',
                href,
                requestSource: source,
            }, () => view === this.view && (!documentIsCurrent || documentIsCurrent())
                ? view.goTo(href, { relocationID }) : null),
            result => result != null
        );
    }
    async goToPercent(percent, source = 'unknown') {
        if (!this.view) {
            return false;
        }
        const numericPercent = readerJumpNumber(percent);
        if (numericPercent == null) return false;
        const clampedPercent = Math.max(0, Math.min(100, numericPercent));
        const fraction = clampedPercent / 100;
        return await this.#performExplicitRelocateNavigation(
            'goToPercent',
            (relocationID) => runWithNavigationIntent({
                source: 'goToPercent',
                target: 'view.goToFraction',
                percent: clampedPercent,
                fraction,
                requestSource: source,
            }, () => this.view.goToFraction(fraction, { relocationID })),
            result => result === true
        );
    }
    async goToLocationNumber(locationNumber, source = 'unknown') {
        if (!this.view) {
            return false;
        }
        const numericLocationNumber = readerJumpNumber(locationNumber);
        if (numericLocationNumber == null) return false;
        const locationTotalHint = this.navHUD?.getLocationTotalHint?.()
            ?? this.navHUD?.currentLocationDescriptor?.locationTotalHint
            ?? this.navHUD?.lastPrimaryLabelDiagnostics?.locationTotal
            ?? null;
        const hasTotal = Number.isFinite(locationTotalHint) && locationTotalHint > 0;
        // Using the requested location as the total would always jump to 100%.
        if (!hasTotal && Math.round(numericLocationNumber) > 1) return false;
        const maxLocationNumber = hasTotal ? Math.max(1, Math.round(locationTotalHint)) : 1;
        const clampedLocationNumber = Math.max(1, Math.min(maxLocationNumber, Math.round(numericLocationNumber)));
        const fraction = maxLocationNumber > 1
            ? (clampedLocationNumber - 1) / (maxLocationNumber - 1)
            : 0;
        return await this.#performExplicitRelocateNavigation(
            'goToLocation',
            (relocationID) => runWithNavigationIntent({
                source: 'goToLocationNumber',
                target: 'view.goToFraction',
                locationNumber: clampedLocationNumber,
                locationTotal: maxLocationNumber,
                fraction,
                requestSource: source,
            }, () => this.view.goToFraction(fraction, { relocationID })),
            result => result === true
        );
    }
    async goToPageNumber(pageNumber, source = 'unknown') {
        return await this.goToLocationNumber(pageNumber, source);
    }
    async buildGoToSheetSnapshot() {
        const lifecycleGeneration = this.#lifecycleGeneration;
        const book = this.view?.book;
        if (book?.ensureNavigationLoaded) {
            const isCurrent = () => this.#isLifecycleCurrent(lifecycleGeneration) && this.view?.book === book;
            try {
                await book.ensureNavigationLoaded();
            } catch (error) {
                if (!isCurrent()) return null;
                throw error;
            }
            if (!isCurrent()) return null;
            this.view?.refreshNavigationProgress?.();
        }
        const chapters = buildGoToSnapshotChapters(book);
        const linearSectionEntries = buildLinearSectionEntries(book);
        const linearSectionStartPercentByHref = buildLinearSectionStartPercentByHref(this.view?.book);
        const currentLocationDescriptor = this.navHUD?.getCurrentLocationDescriptor?.() ?? null;
        const currentFraction = getAuthoritativeReaderFraction({
            navHUD: this.navHUD,
            detail: this.navHUD?.lastRelocateDetail ?? currentLocationDescriptor ?? null,
            fallbackFraction: typeof currentLocationDescriptor?.fraction === 'number'
                ? currentLocationDescriptor.fraction
                : (typeof this.navHUD?._fractionForPercent?.(this.navHUD?.lastRelocateDetail ?? null) === 'number'
                    ? this.navHUD._fractionForPercent(this.navHUD.lastRelocateDetail)
                    : null),
        });
        const currentPercent = currentFraction != null
            ? safeRound(currentFraction * 100, 1)
            : null;
        for (const entry of chapters) {
            const href = entry.href;
            let percent = null;
            let percentSource = null;
            const normalizedHref = normalizeSpineHref(href);
            const sectionStartPercent = normalizedHref != null
                ? (linearSectionStartPercentByHref.get(normalizedHref) ?? null)
                : null;
            if (typeof sectionStartPercent === 'number') {
                percent = sectionStartPercent;
                percentSource = 'linear-section-start';
            }
            entry.percent = percent;
            entry.percentSource = percentSource;
        }
        const resolvedSectionIndex = this.navHUD?._resolveSectionIndex?.(this.navHUD?.lastRelocateDetail ?? {}) ?? {
            index: null,
            source: 'nav-hud-unavailable',
        };
        const currentSectionIndex = typeof resolvedSectionIndex?.index === 'number'
            ? resolvedSectionIndex.index
            : null;
        const currentSection = currentSectionIndex != null
            ? this.view?.book?.sections?.[currentSectionIndex] ?? null
            : null;
        const currentSectionHref = typeof currentSection?.href === 'string'
            ? currentSection.href
            : (typeof currentSection?.id === 'string' ? currentSection.id : null);
        const normalizedCurrentSectionHref = normalizeSpineHref(currentSectionHref);
        const currentSectionEntry = normalizedCurrentSectionHref
            ? linearSectionEntries.find(function(entry) { return normalizeSpineHref(entry.href) === normalizedCurrentSectionHref; }) ?? null
            : null;
        const currentChapter = currentSectionEntry
            ? null
            : (this.view?.renderer?.tocItem ?? this.view?.lastLocation?.tocItem ?? null);
        const currentChapterHref = typeof currentSectionEntry?.href === 'string'
            ? currentSectionEntry.href
            : (currentSectionHref ?? (typeof currentChapter?.href === 'string' ? currentChapter.href : null));
        const canJumpBack = !!this.navHUD?._isRelocateButtonVisible?.('back');
        const canJumpForward = !!this.navHUD?._isRelocateButtonVisible?.('forward');
        const backLabel = this.navHUD?.labelForDescriptor?.(this.navHUD?._descriptorForRelocateLabel?.('back'))
            || '';
        const forwardLabel = this.navHUD?.labelForDescriptor?.(this.navHUD?._descriptorForRelocateLabel?.('forward'))
            || '';
        const snapshot = {
            isRTL: !!this.isRTL,
            currentChapterHref,
            currentChapterTitle: typeof currentSectionEntry?.title === 'string'
                ? currentSectionEntry.title
                : (typeof currentChapter?.label === 'string' ? currentChapter.label : null),
            currentPercent,
            canJumpBack,
            canJumpForward,
            backLabel,
            forwardLabel,
            currentSectionIndex,
            currentSectionIndexSource: resolvedSectionIndex?.source ?? null,
            navLastSectionIndexSeen: this.navHUD?.lastSectionIndexSeen ?? null,
            currentSectionHref,
            normalizedCurrentSectionHref,
            chapters,
        };
        return snapshot;
    }
    #bookContentReadyForNavigationChrome() {
        return !document.body?.classList?.contains?.('loading')
            && document.documentElement?.dataset?.mnbReaderRenderReady === '1';
    }
    #flushPendingBookContentHideNavigationDueToScroll(reason = 'unspecified') {
        const pending = this.pendingBookContentHideNavigationDueToScroll;
        if (!pending || !this.#bookContentReadyForNavigationChrome()) {
            return;
        }
        this.pendingBookContentHideNavigationDueToScroll = null;
        this.#applyHideNavigationDueToScrollToBookContent(pending.hidden, `${pending.reason}.flush:${reason}`);
    }
    #applyHideNavigationDueToScrollToBookContent(shouldHide, reason = 'unspecified', deferUntilHydration = false) {
        if (MANABI_DISABLE_NAV_HIDDEN_LAYOUT_CLASSES) {
            return;
        }
        const hidden = !!shouldHide;
        const mainBody = document.body;
        const previousMainHidden = mainBody?.classList?.contains?.('nav-hidden-due-to-scroll') === true;
        if (previousMainHidden !== hidden) {
            mainBody?.classList?.toggle?.('nav-hidden-due-to-scroll', hidden);
        }
        if (mainBody?.dataset) {
            mainBody.dataset.mnbHideNavigationDueToScroll = hidden ? 'true' : 'false';
        }
        if (!this.#bookContentReadyForNavigationChrome()) {
            this.pendingBookContentHideNavigationDueToScroll = { hidden, reason };
            return;
        }
        this.pendingBookContentHideNavigationDueToScroll = null;
        const isPageTurnNavigationState = reason.includes('relocate.page-turn')
            || reason.includes('navHUD.visibilityChange.relocate.page-turn');
        const generation = this.#lifecycleGeneration;
        const navigationPaintID = this.navHUD?.navigationPaintID;
        const primary = getPrimaryRendererContent(this.view?.renderer)?.doc;
        const contents = this.view?.renderer?.getContents?.() || [];
        for (const content of contents) {
            const doc = content?.doc;
            const body = doc?.body;
            if (!body) continue;
            applyNavigationHiddenVisualStateToEbookBody(body, hidden, {
                reason,
                navigationPaintID,
                deferUntilHydration: deferUntilHydration && doc === primary,
                refreshPaint: !reason.includes('relocate.page-turn'),
                onPaint: doc !== primary ? null : (paintedHidden) => {
                    if (!this.#isLifecycleCurrent(generation) || globalThis.reader !== this || doc.body !== body
                        || getPrimaryRendererContent(this.view?.renderer)?.doc !== doc
                        || body.__manabiNavigationHiddenDueToScroll !== hidden) return;
                    try {
                        window.webkit?.messageHandlers?.ebookNativeOverlayState?.postMessage?.({
                            navigationPaintOnly: true,
                            navigationPaintID,
                            targetHidden: hidden,
                            paintedHidden,
                        });
                    } catch (_error) {}
                },
            });
        }
        if (
            previousMainHidden !== hidden
            && !isPageTurnNavigationState
            && !reason.includes('didDisplay')
            && !reason.includes('updateNavButtons.reapply')
            && !reason.includes('snapshot-peek')
        ) {
            const transitionSettleMs = 380;
            const untilMs = performanceNowMs() + transitionSettleMs;
            for (const content of contents) {
                if (content?.doc?.body) {
                    content.doc.body.__manabiNavigationTransitionUntilMs = untilMs;
                }
            }
            // Purge stale snapshots immediately without scheduling the 90ms curtain harvest
            // mid-transition; reschedule harvest only after the 300ms highlight transition finishes.
            window.manabiInvalidateEBookSlideSnapshots?.('navHiddenChanged', false, {
                liveNavHidden: Boolean(hidden),
            });
            clearTimeout(this.#navHiddenHarvestRescheduleTimer);
            this.#navHiddenHarvestRescheduleTimer = setTimeout(() => {
                this.#navHiddenHarvestRescheduleTimer = null;
                if (!this.#closed) {
                    this.#postNativeSlideStateReady('navHiddenTransitionSettled');
                }
            }, transitionSettleMs);
        }
    }
    constructor() {
        applyStoredChromeInsets('reader.constructor');
        this.#listen(window, 'pagehide', () => {
            this.#pageLifetime = {};
            this.#pageActionFeedback = null;
            this.#pendingCommittedUnmarkProjection = null;
            this.#markAdvance.cancel();
        });
        const historyRecoveryLocations = new WeakMap()
        const ownsHistoryRecoveryLocation = (context, runtime) => {
            const receipt = historyRecoveryLocations.get(context)
            return !receipt || (receipt.runtime === runtime
                && receipt.locationRevision === runtime?.state.locationRevision)
        }
        this.nativeMarkReadRequestCoordinator = createNativeMarkReadRequestCoordinator({
            postControlMessage: packet => {
                const handler = globalThis.webkit?.messageHandlers?.manualReadPendingControl
                if (!handler) throw new Error("Pending command control bridge unavailable")
                handler.postMessage(packet)
            },
            onPending: state => {
                // Ordinary slow saves and in-flight recovery keep feedback on the
                // native Mark Read control rather than injecting an unstyled DOM
                // banner at the top of the book. Only surface fatal recovery-failed
                // guidance (and always allow finished cleanup).
                if (state?.phase === 'recovery-failed' || state?.phase === 'finished') {
                    presentNativeMarkReadPending(state)
                }
            },
            onRecovery: ({ owner, context, message, isCurrent, observation }) => {
                // The viewer owns a separate native chapter-state query. A
                // frame-local Core history projection cannot renew its context.
                // Retire only the original displayed intent before busy cleanup.
                // Native alone authorizes its read-only replacement query.
                const runtime = this.bookReadingRuntime;
                const ownsOriginal = () => !!owner && globalThis.reader === this
                    && isCurrent()
                    && runtime === this.bookReadingRuntime
                    && context?.bookReadingRuntime === runtime
                    && ownsHistoryRecoveryLocation(context, runtime)
                    && (!message?.pageURL || message.pageURL === runtime?.state.location?.sectionURL)
                    && context?.accountPresentation === runtime?.state.accountPresentation
                    && this.#isRendererLifecycleCurrent(owner.lifecycleGeneration, owner.renderer)
                    && (!owner.document || this.#currentPageTrackingDocument(owner.document) === owner.document)
                    && context?.accountPresentation === runtime?.state.accountPresentation
                    && isCurrent();
                if (!runtime || !ownsOriginal()) return false;
                if (!historyRecoveryLocations.has(context)) {
                    // Movement before the terminal still needs recovery. Once
                    // recovery starts, a later relocation retires this receipt
                    // with BookState's original proof, even in the same chapter.
                    historyRecoveryLocations.set(context, {
                        runtime, locationRevision: runtime.state.locationRevision,
                    })
                }
                return refreshNativeMarkReadBookStateForRecovery(runtime, owner.bookReadingScope, ownsOriginal, observation);
            },
            onRecoveryQuery: observation => this.bookReadingRuntime?.state
                .recoverHistoryReadingStatus(observation) ?? Promise.resolve(false),
            onRecoveryIsCurrent: ({ owner, context, message }) => {
                const runtime = this.bookReadingRuntime
                const currentContext = runtime?.state.context
                // A new pass can keep the same chapter Document and account.
                // A null context is expected while the original recovery waits.
                return !!owner && globalThis.reader === this
                    && context?.bookReadingRuntime === runtime
                    && ownsHistoryRecoveryLocation(context, runtime)
                    && (!currentContext || bookScopeKey(currentContext.scope) === bookScopeKey(owner.bookReadingScope))
                    && (!message?.pageURL || message.pageURL === runtime?.state.location?.sectionURL)
                    && context?.accountPresentation === runtime?.state.accountPresentation
                    && this.#isRendererLifecycleCurrent(owner.lifecycleGeneration, owner.renderer)
                    && (!owner.document || this.#currentPageTrackingDocument(owner.document) === owner.document)
            },
            postMessage: message => {
                window.webkit.messageHandlers.markSectionAsRead.postMessage(message);
                // The scoped runtime publishes the committed progress separately. The
                // command can fail or be cancelled before any snapshot pixels change.
                if (!this.bookReadingRuntime) {
                    window.manabiInvalidateEBookSlideSnapshots?.('markSectionAsRead', true);
                }
            },
            isOwnerCurrent: owner => this.#ownsMarkReadOwner(owner),
            canRetainSubmittedReceipt: owner => this.#ownsSubmittedMarkReceipt(owner),
        });
        this.navHUD = new NavigationHUD({
            formatPercent: value => percentFormat.format(value),
            getRenderer: () => this.view?.renderer,
            onJumpRequest: (descriptor, options) => this._goToDescriptor(descriptor, options),
            onHideNavigationDueToScrollChange: (hidden, details = {}) => {
                // An echo may carry the original page-turn source string.
                const paintReason = details?.context?.bridgeSource ? 'native-bridge'
                    : details?.context?.reason === 'same-page-swipe'
                        ? 'relocate.page-turn.same-page' : details?.source || 'navHUD.visibilityChange';
                // Only a normal page relocation has a deferred hydration pass.
                // Chapter navigation, same-page reversals and loading flushes do not.
                this.#applyHideNavigationDueToScrollToBookContent(
                    hidden,
                    paintReason,
                    paintReason === 'relocate.page-turn' && details?.context?.reason === 'page'
                );
                if (details?.context?.bridgeSource) {
                    return;
                }
                postEbookNavigationVisibilityToNative(
                    hidden,
                    `navHUD.visibilityChange.${details?.source || 'unknown'}`,
                    {
                        previous: details?.previous ?? null,
                        navigationPaintID: this.navHUD?.navigationPaintID,
                        context: details?.context ?? null,
                    }
                );
            },
        });
        this.scheduleGoToPageNumber = debounce((pageNumber) => {
            this.goToLocationNumber(pageNumber, 'schedule-location-number')
                .catch((error) => console.error(error));
        }, 120);
        this.scheduleGoToFraction = debounce((fraction, scrubSession = null) => {
            const scrubDocument = scrubSession
                ? readerProgressScrubDocuments.get(scrubSession)
                : null;
            const scrubSessionIsCurrent = () => !scrubSession || (
                globalThis.reader === this
                && scrubDocument?.reader === this
                && scrubDocument.view === this.view
                && this.isClosed !== true
                && this.navHUD?.scrubSession === scrubSession
                && scrubSession.active
            );
            if (!scrubSessionIsCurrent()) return;
            const clampedFraction = Math.max(0, Math.min(1, Number(fraction)));
            const currentDescriptor = this.navHUD?.getCurrentLocationDescriptor?.() ?? null;
            const targetDescriptor = this.navHUD?._descriptorFromFraction?.(clampedFraction) ?? null;
            const currentFraction = typeof currentDescriptor?.fraction === 'number'
                ? currentDescriptor.fraction
                : this.navHUD?._fractionForPercent?.(this.view?.lastLocation ?? this.navHUD?.lastRelocateDetail ?? null);
            const currentLocationCurrent = typeof currentDescriptor?.location?.current === 'number'
                ? currentDescriptor.location.current
                : null;
            const currentLocationTotal = typeof currentDescriptor?.locationTotalHint === 'number'
                ? currentDescriptor.locationTotalHint
                : null;
            const targetLocationCurrent = typeof targetDescriptor?.location?.current === 'number'
                ? targetDescriptor.location.current
                : null;
            const targetLocationTotal = typeof targetDescriptor?.locationTotalHint === 'number'
                ? targetDescriptor.locationTotalHint
                : null;
            const roundedCurrentPercent = typeof currentFraction === 'number' && Number.isFinite(currentFraction)
                ? Math.round(currentFraction * 100)
                : null;
            const roundedTargetPercent = Number.isFinite(clampedFraction)
                ? Math.round(clampedFraction * 100)
                : null;
            if (!Number.isFinite(clampedFraction) || !this.view) {
                return;
            }
            // A fixed page's completion can resolve to the next page, even
            // when both pages share a percentage or estimated text location.
            const targetPage = this.view.isFixedLayout
                ? this.view.resolveNavigation({ fraction: clampedFraction })?.index : null;
            const sameFraction = Number.isFinite(currentFraction)
                && Math.abs(currentFraction - clampedFraction) < 0.0005;
            const sameLocation = currentLocationCurrent != null
                && targetLocationCurrent != null
                && currentLocationCurrent === targetLocationCurrent
                && currentLocationTotal != null
                && targetLocationTotal != null
                && currentLocationTotal === targetLocationTotal;
            const samePercent = roundedCurrentPercent != null && roundedCurrentPercent === roundedTargetPercent;
            const renderer = this.view.renderer;
            if (!renderer?.navigationInFlight && !this.bookEndcap?.visible) {
                if (Number.isInteger(targetPage) && Number.isInteger(renderer?.currentIndex)) {
                    // Returning to the displayed page must supersede an older load.
                    if (targetPage === renderer.currentIndex) return;
                } else if (sameFraction || sameLocation || samePercent) {
                    return;
                }
            }
            runWithNavigationIntent({
                source: 'live-schedule',
                target: 'view.goToFraction',
                fraction: clampedFraction,
            }, () => scrubSessionIsCurrent()
                ? this.view.goToFraction(clampedFraction)
                : false)
                .catch((error) => {
                    console.error(error);
                });
        }, 250);
        this.#listen(document.getElementById('nav-primary-text'), 'click', (event) => {
            const wasHidden = !!this.navHUD?.hideNavigationDueToScroll;
            event.preventDefault?.();
            event.stopPropagation?.();
            event.stopImmediatePropagation?.();
            if (wasHidden) {
                ignoreNextIncomingRevealNavigation('nav-primary-text.click');
                postEbookNavigationVisibilityToNative(true, 'nav-primary-text.click.preserve-hidden', {
                    control: 'nav-primary-text',
                    target: event.target?.id || event.target?.tagName || null,
                });
            } else {
                ignoreNextIncomingHideNavigation('nav-primary-text.click');
                postEbookNavigationVisibilityToNative(false, 'nav-primary-text.click.preserve-visible', {
                    control: 'nav-primary-text',
                    target: event.target?.id || event.target?.tagName || null,
                });
            }
            postOpenReaderGoToSheetRequest('nav-primary-text', 'nav-primary-text', {
                preserveHiddenNavigation: wasHidden,
                preserveVisibleNavigation: !wasHidden,
            });
        });
        this.#listen(document.getElementById('nav-hidden-primary-text'), 'click', (event) => {
            const wasHidden = !!this.navHUD?.hideNavigationDueToScroll;
            event.preventDefault?.();
            event.stopPropagation?.();
            event.stopImmediatePropagation?.();
            if (wasHidden) {
                ignoreNextIncomingRevealNavigation('nav-hidden-primary-text.click');
                postEbookNavigationVisibilityToNative(true, 'nav-hidden-primary-text.click.preserve-hidden', {
                    control: 'nav-hidden-primary-text',
                    target: event.target?.id || event.target?.tagName || null,
                });
            } else {
                ignoreNextIncomingHideNavigation('nav-hidden-primary-text.click');
                postEbookNavigationVisibilityToNative(false, 'nav-hidden-primary-text.click.preserve-visible', {
                    control: 'nav-hidden-primary-text',
                    target: event.target?.id || event.target?.tagName || null,
                });
            }
            postOpenReaderGoToSheetRequest('nav-hidden-primary-text', 'nav-hidden-primary-text', {
                preserveHiddenNavigation: wasHidden,
                preserveVisibleNavigation: !wasHidden,
            });
        });
        this.#listen(document.getElementById('nav-title-location-label'), 'click', (event) => {
            const wasHidden = !!this.navHUD?.hideNavigationDueToScroll;
            event.preventDefault?.();
            event.stopPropagation?.();
            event.stopImmediatePropagation?.();
            if (wasHidden) {
                ignoreNextIncomingRevealNavigation('nav-title-location-label.click');
                postEbookNavigationVisibilityToNative(true, 'nav-title-location-label.click.preserve-hidden', {
                    control: 'nav-title-location-label',
                    target: event.target?.id || event.target?.tagName || null,
                });
            } else {
                ignoreNextIncomingHideNavigation('nav-title-location-label.click');
                postEbookNavigationVisibilityToNative(false, 'nav-title-location-label.click.preserve-visible', {
                    control: 'nav-title-location-label',
                    target: event.target?.id || event.target?.tagName || null,
                });
            }
            postOpenReaderGoToSheetRequest('nav-title-location-label', 'nav-title-location-label', {
                preserveHiddenNavigation: wasHidden,
                preserveVisibleNavigation: !wasHidden,
            });
        });
        this.#listen(document.getElementById('nav-bar'), 'click', (event) => {
            const target = event.target;
            const excludedTarget = target?.closest?.('button, a, input, textarea, select, [role="button"], [contenteditable="true"], #progress-wrapper, .nav-section-progress') || null;
            const wasHidden = !!this.navHUD?.hideNavigationDueToScroll;
            const shouldHide = !wasHidden;
            const pendingContentBlankEcho = globalThis.__manabiPendingContentDocumentBlankNavigationEcho || null;
            if (pendingContentBlankEcho) {
                globalThis.__manabiPendingContentDocumentBlankNavigationEcho = null;
                const point = manabiEventScreenPoint(event);
                const dx = (point?.x ?? pendingContentBlankEcho.x) - pendingContentBlankEcho.x;
                const dy = (point?.y ?? pendingContentBlankEcho.y) - pendingContentBlankEcho.y;
                const isSyntheticTouchClick = event.sourceCapabilities?.firesTouchEvents === true
                    || (point && (dx * dx + dy * dy) <= (manabiSyntheticTouchMouseDistanceThreshold * manabiSyntheticTouchMouseDistanceThreshold));
                if (isSyntheticTouchClick) {
                    return;
                }
            }
            if (excludedTarget) {
                return;
            }
            event.preventDefault?.();
            event.stopPropagation?.();
            event.stopImmediatePropagation?.();
            postEbookNavigationVisibilityToNative(
                shouldHide,
                'toolbar.blankTap',
                {
                    control: 'nav-bar-background',
                    jsWasHidden: wasHidden,
                    jsProposedShouldHide: shouldHide,
                }
            );
        });
        this.#listen($('#side-bar-close-button'), 'click', () => {
            this.closeSideBar()
        })
        this.#listen($('#dimming-overlay'), 'click', () => this.closeSideBar())
        const pageTrackingButtonSelector = 'button[data-page-tracking-id], button[data-completion-action]';
        const pageTrackingButtonAcceptsEvent = (event, button) => {
            if (!(button instanceof HTMLElement)) {
                return false;
            }
            if (button.dataset?.completionAction) {
                return true;
            }
            const label = button.querySelector?.('.mnb-tracking-button-label') || null;
            const labelStyle = label instanceof Element ? getComputedStyle(label) : null;
            const labelVisible = label instanceof HTMLElement
                && label.offsetWidth > 1
                && Number(labelStyle?.opacity ?? 0) > 0.01;
            if (labelVisible) {
                return true;
            }
            const circle = button.querySelector?.('.mnb-tracking-button-status') || button;
            return isEventInsideElementCircle(event, circle);
        };
        const absorbPageTrackingButtonEvent = (event) => {
            const button = event.target?.closest?.(pageTrackingButtonSelector);
            if (!button) {
                return false;
            }
            if (!pageTrackingButtonAcceptsEvent(event, button)) {
                event.preventDefault?.();
                event.stopPropagation?.();
                event.stopImmediatePropagation?.();
                return true;
            }
            const wasHidden = !!this.navHUD?.hideNavigationDueToScroll;
            if (wasHidden) {
                globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay = true;
                ignoreNextIncomingRevealNavigation(`page-tracking-button.${event.type}`);
                postEbookNavigationVisibilityToNative(true, `page-tracking-button.${event.type}.preserve-hidden`, {
                    stateID: button.dataset?.pageTrackingId ?? null,
                    completionAction: button.dataset?.completionAction ?? null,
                });
            }
            event.stopPropagation?.();
            event.stopImmediatePropagation?.();
            return true;
        };
        const revealNavigationFromPageTracking = (event, source) => {
            if (event.target?.closest?.(pageTrackingButtonSelector)) {
                return false;
            }
            if (!this.navHUD?.hideNavigationDueToScroll) {
                return false;
            }
            event.preventDefault?.();
            event.stopPropagation?.();
            setNativeHideNavigationState(false, source);
            return true;
        };
        const pageTrackingButtons = document.getElementById('page-tracking-buttons');
        this.#listen(pageTrackingButtons, 'touchstart', (event) => {
            if (absorbPageTrackingButtonEvent(event)) {
                return;
            }
            revealNavigationFromPageTracking(event, 'page-tracking-buttons.touchstart.reveal');
        }, { capture: true, passive: false });
        this.#listen(pageTrackingButtons, 'pointerdown', (event) => {
            if (absorbPageTrackingButtonEvent(event)) {
                return;
            }
            revealNavigationFromPageTracking(event, 'page-tracking-buttons.pointerdown.reveal');
        }, { capture: true });
        this.#listen(pageTrackingButtons, 'click', (event) => {
            const button = event.target?.closest?.(pageTrackingButtonSelector);
            if (!button) {
                return;
            }
            event.preventDefault?.();
            event.stopPropagation?.();
            event.stopImmediatePropagation?.();
            if (!pageTrackingButtonAcceptsEvent(event, button)) {
                return;
            }
            const wasHidden = !!this.navHUD?.hideNavigationDueToScroll;
            const completionAction = button.dataset?.completionAction;
            const stateID = button?.dataset?.pageTrackingId;
            if (wasHidden) {
                globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay = true;
                postEbookNavigationVisibilityToNative(true, 'page-tracking-button.click.preserve-hidden', {
                    stateID: stateID ?? null,
                    completionAction: completionAction ?? null,
                });
                ignoreNextIncomingRevealNavigation('page-tracking-button.click');
            } else {
                ignoreNextIncomingHideNavigation('page-tracking-button.click');
            }
            if (revealNavigationFromPageTracking(event, 'page-tracking-buttons.click.reveal')) {
                return;
            }
            if (completionAction) {
                return; // Completion is only available on the endcap.
                return;
            }
            if (!stateID) {
                return;
            }
            this.#markPageClusterAsRead(stateID).catch((error) => console.error(error));
        });
        this.#bindGlobal(window, 'manabi_markVisiblePageAsRead', async (
            source = 'native', originAccountPresentation = null, feedbackID = null
        ) => {
            return await this.markVisiblePageAsRead(
                source, originAccountPresentation, feedbackID
            );
        });
        this.#bindGlobal(window, 'manabi_unmarkVisiblePageAsRead', async (
            source = 'native', originAccountPresentation = null, feedbackID = null
        ) => {
            return await this.unmarkVisiblePageAsRead(
                source, originAccountPresentation, feedbackID
            );
        });
        this.#bindGlobal(window, 'manabi_markCurrentChapterAsRead', async (
            source = 'native', originAccountPresentation = null
        ) => {
            return await this.markCurrentChapterAsRead(
                source, originAccountPresentation
            );
        });
        this.#bindGlobal(window, 'manabiRetireRecentMarkUndoPresentation', (cutoffSequence = null) => {
            this.#retireRecentPageMarkUndoOfferIfAtOrBefore(cutoffSequence);
        });
        this.#listen(window, 'resize', () => {
            this.#invalidateVisiblePageSegmentSnapshot();
        });
        this.#listen(window.visualViewport, 'resize', () => {
            this.#invalidateVisiblePageSegmentSnapshot();
        });
        this.#bindGlobal(window, 'manabiInvalidateVisiblePageSegmentSnapshot', (reason = 'manual') => {
            this.#invalidateVisiblePageSegmentSnapshot(reason);
            window.manabiInvalidateEBookSlideSnapshots?.(reason, true);
        });
        this.#bindGlobal(window, 'manabiRefreshVisibleTrackingStatuses', async (reason = 'manual') => {
            if (this.view?.renderer?.snapshotPeekActive === true) {
                this.#deferredTrackingStatusRefreshReason = String(reason || 'manual');
                return;
            }
            const docs = this.#lookupContentWindows().map((view) => view.document).filter(isDocumentLike);
            for (const doc of docs) {
                const snapshot = this.visiblePageSegmentSnapshot;
                if (
                    snapshot
                    && snapshot.generation === this.visiblePageCollectionGeneration
                    && snapshot.doc === doc
                    && (snapshot.result?.visibleSegments?.length ?? 0) > 0
                ) {
                    this.#restoreVisiblePageLookupIndex(
                        doc,
                        snapshot,
                        `visible-status:${reason}:snapshot`,
                        true,
                        { includeSurfaceText: false }
                    );
                    this.#hydrateVisiblePageTracking(doc, snapshot.result, `visible-status:${reason}:snapshot`, true);
                    continue;
                }
                const visibleRange = this.#visibleRangeForDocument(doc);
                this.#visiblePageSegmentResult(doc, visibleRange, `visible-status:${reason}`, {
                    collectionMode: 'visibleStatusRefresh',
                    postIfCached: false,
                });
            }
            await this.#syncPageTrackingButtons(`visible-status:${reason}`);
            this.#postNativeSlideStateReady(`trackingStatuses:${reason}`);
        });
        this.#listen(screen.orientation, 'change', () => {
            this.#invalidateVisiblePageSegmentSnapshot();
        });
    }
    #clearDocumentSegmentCache(doc) {
        doc.__manabiVisibleSegmentCollectionCache = null;
        doc.manabiVisiblePageLookupIndex = null;
        if (doc.defaultView) doc.defaultView.__manabiVisiblePageLookupIndex = null;
    }
    #invalidateVisiblePageSegmentSnapshot(sourceReason = 'unspecified') {
        const shouldResetVisibleGeometry = shouldInvalidateVisibleSegmentGeometryForReason(sourceReason);
        if (shouldResetVisibleGeometry) {
            this.#markAdvance.cancel();
            this.#pendingCommittedUnmarkProjection = null;
            this.visiblePageCollectionGeneration += 1;
            if (this.visiblePageSegmentSnapshot) {
                this.lastInvalidatedVisiblePageSegmentSnapshot = this.visiblePageSegmentSnapshot;
            }
            this.visiblePageSegmentSnapshot = null;
            this.lastPageTrackingStateSignature = null;
            this.lastPageTrackingStateSnapshot = null;
            // These subjects belong to the invalidated visible page. Keeping
            // them would let a tap bypass demand hydration or a late command
            // completion repaint the previous page as the current one.
            this.pageTrackingStates = [];
            this.pageTrackingStatesGeneration = -1;
            this.hasSettledInitialPaginatorLayout = false;
            if (this.initialPaginatorSettleHandle) {
                cancelAnimationFrame(this.initialPaginatorSettleHandle);
                this.initialPaginatorSettleHandle = null;
            }
        }
        const resetReason = String(sourceReason || 'unspecified');
        const shouldResetNativeLookupTargets =
            sourceReason === 'page-turn-start'
            || sourceReason === 'page-turn-swipe-intent'
            || resetReason.includes('renderer.goTo')
            || resetReason.includes('renderer.relocate')
            || resetReason.startsWith('goTo')
            || resetReason.startsWith('relocate');
        const contents = this.view?.renderer?.getContents?.() || [];
        for (const content of contents) {
            const doc = content?.doc ?? content?.document ?? null;
            if (!isDocumentLike(doc)) { continue; }
            if (shouldResetVisibleGeometry) this.#clearDocumentSegmentCache(doc);
            if (shouldResetNativeLookupTargets) {
                doc.__manabiLastVisibleStatusHydrationRequestSignature = null;
            }
            if (doc.defaultView) {
                doc.defaultView.__manabiVisibleSegmentCollectionGeneration = this.visiblePageCollectionGeneration;
            }
        }
        if (shouldResetNativeLookupTargets) {
            this.nativeLookupPublishedBookReadingScopeKey = null;
            window.webkit?.messageHandlers?.nativeLookupHitTargetsUpdated?.postMessage?.({
                targets: [],
                reason: 'visible-page-segment-snapshot.invalidated',
                sourceReason,
                isExplicitReset: true,
                visualViewportScale: Number.isFinite(window.visualViewport?.scale) ? window.visualViewport.scale : 1,
                viewportWidth: window.visualViewport?.width ?? window.innerWidth ?? document.documentElement?.clientWidth ?? null,
                viewportHeight: window.visualViewport?.height ?? window.innerHeight ?? document.documentElement?.clientHeight ?? null,
                viewportLeft: 0,
                viewportTop: 0,
            });
        }
        if (this.pageTrackingRetryHandle) {
            cancelAnimationFrame(this.pageTrackingRetryHandle);
            this.pageTrackingRetryHandle = null;
        }
        if (this.nativeLookupHitTargetRefreshHandle) {
            cancelAnimationFrame(this.nativeLookupHitTargetRefreshHandle);
            this.nativeLookupHitTargetRefreshHandle = null;
        }
        clearTimeout(this.nativeLookupHitTargetRefreshFallbackHandle);
        this.nativeLookupHitTargetRefreshFallbackHandle = null;
        this.nativeLookupHitTargetRefreshGeneration += 1;
        if (!shouldResetNativeLookupTargets && this.hasCompletedLastPositionLoadAttempt === true) {
            this.#scheduleNativeLookupHitTargetRefreshSettle(`invalidation:${sourceReason}`);
        }
        if (shouldResetVisibleGeometry && sourceReason !== 'page-turn-swipe-intent') {
            this.#renderPageTrackingButtons(`invalidation:${sourceReason}`);
            if (!shouldResetNativeLookupTargets && this.hasCompletedLastPositionLoadAttempt === true) {
                this.#schedulePageTrackingSync(`invalidation:${sourceReason}`, null, 2);
            }
        }
    }
    // Demand hydration and background paint must agree on both the
    // subjects and the exact Undo receipt that produced this snapshot.
    #samplePageTrackingState(doc, visibleRange, visibleSegmentsResult, generation, reason, cacheEvent) {
        const isCurrent = () => generation === this.visiblePageCollectionGeneration
            && this.#currentPageTrackingDocument(doc) === doc;
        const pageUndoOffer = this.#pageUndoOfferForDocument(doc);
        const pageTrackingSignature = visibleTrackingSignatureForResult(doc, visibleSegmentsResult, [
            `optimisticSeg=${this.optimisticReadSegmentIdentifiers.size}`,
            `optimisticSen=${this.optimisticSentenceIdentifiersRead.size}`,
            `undoOfferSeq=${pageUndoOffer?.stateSnapshotSequence ?? 0}`,
            `sidecar=${doc.body?.dataset?.mnbNativeSidecarContentFingerprint || ''}`,
            `unmarkRev=${this.articleReadingProgress?.manualSupportRevision ?? ''}`,
            `unmarkEnabled=${this.articleReadingProgress?.manualOverlayUnmarkEnabled === true}`,
            `finished=${this.markedAsFinished === true}`,
            `completion=${this.completionAction?.type ?? 'none'}`,
        ]);
        const cached = this.lastPageTrackingStateSnapshot;
        if (cached?.document === doc && this.lastPageTrackingStateSignature === pageTrackingSignature) {
            manabiTimelineMeasure(cacheEvent, performanceNowMs(), {
                reason, stateCount: cached.states.length, signatureLength: pageTrackingSignature.length,
            }, 0);
            return isCurrent() ? { ...cached, buildStatesElapsedMs: 0 } : null;
        }
        const started = performanceNowMs();
        const { states, diagnostics } = buildVisiblePageTrackingStates(
            doc, this.articleReadingProgress, visibleRange, visibleSegmentsResult, pageUndoOffer
        );
        const buildStatesElapsedMs = performanceNowMs() - started;
        if (!isCurrent()) return null;
        this.lastPageTrackingStateSignature = pageTrackingSignature;
        this.lastPageTrackingStateSnapshot = { document: doc, states, diagnostics };
        return { states, diagnostics, buildStatesElapsedMs };
    }
    async #syncPageTrackingButtons(reason = 'unspecified', explicitDoc = null, retryCount = 0) {
        if (this.#deferPageTrackingDuringPeek()) return;
        const syncStartedAt = performance.now();
        const isRestorePending =
            reason === 'document-load'
            && globalThis.reader
            && globalThis.reader.hasCompletedLastPositionLoadAttempt !== true;
        if (isRestorePending) {
            this.#queuePageTrackingRetry(reason, explicitDoc, retryCount);
            return;
        }
        const doc = this.#currentPageTrackingDocument(explicitDoc);
        if (isDocumentLike(explicitDoc) && !doc) {
            return;
        }
        if (!isDocumentLike(doc)) {
            if (retryCount > 0) {
                this.#queuePageTrackingRetry(reason, explicitDoc, retryCount);
                return;
            }
            this.pageTrackingStates = [];
            this.pageTrackingStatesGeneration = -1;
            this.#pendingCommittedUnmarkProjection = null;
            this.#renderPageTrackingButtons(reason);
            this.#queuePageTrackingRetry(reason, explicitDoc, retryCount);
            return;
        }
        if (this.pageTrackingRetryHandle) {
            cancelAnimationFrame(this.pageTrackingRetryHandle);
            this.pageTrackingRetryHandle = null;
        }
        const pendingUnmark = this.#activePendingCommittedUnmarkProjection(doc);
        if (pendingUnmark && !this.#isPendingCommittedUnmarkProjected(pendingUnmark)) {
            this.#renderPageTrackingButtons(reason);
            return;
        }
        const syncGeneration = this.visiblePageCollectionGeneration;
        const visibleRangeStartedAt = performanceNowMs();
        const visibleRange = this.#visibleRangeForDocument(doc);
        const visibleRangeElapsedMs = performanceNowMs() - visibleRangeStartedAt;
        if (visibleRange?.collapsed === true && retryCount > 0) {
            this.#queuePageTrackingRetry(reason, doc, retryCount);
            return;
        }
        const visibleSegmentsStartedAt = performanceNowMs();
        const visibleSegmentsResult = this.#visiblePageSegmentResult(doc, visibleRange, `page-tracking:${reason}`, {
            includeClientRects: false,
            postLookupTargets: false,
            prepareLookupIndex: false,
        });
        const visibleSegmentsElapsedMs = performanceNowMs() - visibleSegmentsStartedAt;
        if (
            syncGeneration !== this.visiblePageCollectionGeneration
            || this.#currentPageTrackingDocument(doc) !== doc
        ) {
            return;
        }
        const sample = this.#samplePageTrackingState(
            doc, visibleRange, visibleSegmentsResult, syncGeneration, reason, 'pageTracking.buildStates.cache'
        );
        if (!sample) return;
        const { states, diagnostics, buildStatesElapsedMs } = sample;
        const shouldRetryEmptyDocument =
            retryCount > 0
            && diagnostics.stateCount === 0
            && diagnostics.totalSegmentCount === 0
            && (
                !Number.isFinite(diagnostics.viewportWidth)
                || !Number.isFinite(diagnostics.viewportHeight)
                || diagnostics.viewportWidth <= 0
                || diagnostics.viewportHeight <= 0
            );
        if (shouldRetryEmptyDocument) {
            this.#queuePageTrackingRetry(reason, null, retryCount);
            return;
        }
        this.pageTrackingStates = states;
        this.pageTrackingStatesGeneration = syncGeneration;
        this.#clearPendingCommittedUnmarkProjectionIfSatisfied(doc);
        const renderStartedAt = performanceNowMs();
        const renderReason = states.length === 0 && typeof reason === 'string' && reason.startsWith('invalidation:')
            ? `sync-empty:${reason}`
            : reason;
        this.#renderPageTrackingButtons(renderReason);
        const renderElapsedMs = performanceNowMs() - renderStartedAt;
        manabiTimelineMeasure('pageTracking.sync', syncStartedAt, {
            reason,
            retryCount,
            visibleRangeElapsedMs,
            visibleSegmentsElapsedMs,
            buildStatesElapsedMs,
            renderElapsedMs,
            stateCount: diagnostics.stateCount,
            visibleSegmentCount: diagnostics.visibleSegmentCount,
            totalSegmentCount: diagnostics.totalSegmentCount,
            clusterCount: diagnostics.clusterCount,
        }, 100);
    }
    #livePageUndoOffer() {
        // Foreground rendering may run before WebKit drains expired timers.
        // Both the live control and cached neighbors use the same deadline.
        const offer = this.#recentPageMarkUndoOffer;
        return offer && Date.now() < offer.expiresAtMs ? offer : null;
    }
    #pageUndoOfferForDocument(doc) {
        const offer = this.#livePageUndoOffer();
        if (!doc || offer?.document !== doc) return null;
        if (offer.nativeSidecarContentFingerprint
            && offer.nativeSidecarContentFingerprint !== doc.body?.dataset?.mnbNativeSidecarContentFingerprint) return null;
        return offer;
    }
    #setRecentPageMarkUndoOffer(offer) {
        if (!offer || this.#closed || globalThis.reader !== this
            || offer.stateSnapshotSequence <= this.#retiredPageUndoSequence) return;
        this.#retireRecentPageMarkUndoOffer('replaced', false);
        const remainingMs = Number(offer.remainingMs);
        if (!Number.isFinite(remainingMs) || remainingMs <= 0) return;
        if (!offer.segments?.length) return;
        const entry = new PageMarkUndoOffer(offer, Date.now() + remainingMs);
        const delayMs = Math.min(remainingMs, 2_147_483_647);
        entry.timer = setTimeout(() => {
            if (this.#recentPageMarkUndoOffer === entry) {
                this.#retireRecentPageMarkUndoOffer('expired');
            }
        }, delayMs);
        this.#recentPageMarkUndoOffer = entry;
        // A newer full publication can paint Read before this command's
        // acknowledgement. It will not publish again just to expose Undo.
        this.pageTrackingStatesGeneration = -1;
        if (this.#bookReadPublicationReconciling) return;
        if (MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) {
            this.#schedulePageTrackingSync('undo-offered', entry.document);
        } else if (this.articleReadingProgress?.manualSupportRevision === entry.manualSupportRevision) {
            // The read projection won the race. Sample its receipt before
            // releasing the busy button or starting the next card.
            void this.#ensureVisiblePageTrackingState('undo-offered', entry.document)
                .catch(error => console.error(error));
        }
        this.#postNativeSlideStateReady('undo-offered');
    }
    #retireRecentPageMarkUndoOffer(reason = 'retired', refreshUI = true) {
        const previous = this.#recentPageMarkUndoOffer;
        if (!previous) return false;
        this.#recentPageMarkUndoOffer = null;
        if (previous.timer != null) {
            clearTimeout(previous.timer);
        }
        if (refreshUI && !this.#closed && globalThis.reader === this) {
            this.lastPageTrackingStateSignature = null;
            this.lastPageTrackingStateSnapshot = null;
            if (MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) {
                this.#syncPageTrackingButtons(`undo-retired:${reason}`, null, 2).catch(() => {});
            } else {
                this.pageTrackingStatesGeneration = -1;
                this.#scheduleNativeMarkReadStateRefresh(`undo-retired:${reason}`);
            }
        }
        // The visible page can be unchanged while a cached neighbor loses Undo.
        if (!this.#closed && globalThis.reader === this) {
            // A peek or highlight hydration can withhold stateReady. A
            // sequence-specific retirement never needs a page sample.
            if (typeof getNativeSlideControllerBridge === 'function') {
                try {
                    getNativeSlideControllerBridge()?.postMessage?.({
                        action: 'pageUndoRetired', pageUndoSequence: previous.stateSnapshotSequence,
                        packageURL: String(globalThis.manabiLoadEBookURL || ''),
                    });
                } catch (_error) {}
            }
            this.#postNativeSlideStateReady(`undo-retired:${reason}`);
        }
        return true;
    }
    #retireRecentPageMarkUndoOfferIfAtOrBefore(cutoffSequence = null) {
        // A native retirement can overtake the corresponding Mark reply.
        if (Number.isSafeInteger(Number(cutoffSequence))) {
            this.#retiredPageUndoSequence = Math.max(this.#retiredPageUndoSequence, Number(cutoffSequence));
        }
        const offer = this.#recentPageMarkUndoOffer;
        if (!offer) return false;
        if (cutoffSequence == null || !Number.isSafeInteger(Number(cutoffSequence))
            || offer.stateSnapshotSequence <= Number(cutoffSequence)) {
            return this.#retireRecentPageMarkUndoOffer('native-retirement');
        }
        return false;
    }
    #resolveTOCLocation(href) {
        if (typeof href !== 'string' || !href) return null;
        try {
            const resolved = this.view?.book?.resolveHref?.(href);
            if (resolved && Number.isInteger(resolved.index)) {
                const section = this.view?.book?.sections?.[resolved.index];
                // section.id in foliate-js EPUB is the raw decoded archive path
                // (preserving literal '#' in filenames), matching BookReadingChapterLocation.
                if (typeof section?.id === 'string' && section.id.length > 0) {
                    return section.id.replace(/^\/+/, '');
                }
                if (typeof section?.href === 'string' && section.href.length > 0) {
                    const bare = section.href.split('#')[0].replace(/^\/+/, '');
                    try { return decodeURIComponent(bare); } catch (_) { return bare; }
                }
            }
        } catch (_) {}
        const bare = href.split('#')[0].replace(/^\/+/, '');
        try { return decodeURIComponent(bare); } catch (_) { return bare; }
    }
    #syncTOCReadStatuses() {
        if (!this.#tocView?.setChapterReadStatuses) return;
        const statuses = this.articleReadingProgress?.chapterReadStatusesByLocation ?? {};
        this.#tocView.setChapterReadStatuses(statuses, (href) => this.#resolveTOCLocation(href));
    }
    #invalidateBookReadProjection(details) {
        this.#markAdvance.cancel();
        // Neither the endcap nor a temporary sync gap supersedes a Mark.
        // Keep only the original, expiring receipt. Withdraw all command
        // authority until a fresh projection validates its exact scope below.
        this.#bookReadPublicationReconciling = details?.publicationReconciling === true;
        this.nativeLookupPublishedBookReadingScopeKey = null;
        this.#pendingCommittedUnmarkProjection = null;
        const offer = this.#recentPageMarkUndoOffer;
        if (offer && !offer.retainOnInvalidation(details)) {
            this.#retireRecentPageMarkUndoOffer('chapter-state-unavailable', false);
        }
        this.#successfulBookReadPublication = null;
        this.#clearOptimisticMarkReadState('chapter-state-unavailable');
        this.#suspendedMarkGeneration = this.#bookReadPublicationReconciling ? this.#markReadDiagnosticGeneration : null;
        if (!this.#bookReadPublicationReconciling) {
            this.nativeMarkReadRequestCoordinator?.cancelAll('chapter-state-unavailable');
        }
        this.articleReadingProgress = normalizeArticleReadingProgress({});
        this.pageTrackingStates = [];
        this.pageTrackingStatesGeneration = -1;
        this.lastPageTrackingStateSignature = null;
        this.lastPageTrackingStateSnapshot = null;
        this.#renderPageTrackingButtons('chapter-state-unavailable');
    }
    #applyNativeBookReadProjection(state, { passChanged }) {
        this.#bookReadPublicationReconciling = false;
        this.#successfulBookReadPublication = null;
        if (passChanged) {
            this.#pendingCommittedUnmarkProjection = null;
            this.#suspendedMarkGeneration = null;
            this.nativeMarkReadRequestCoordinator?.cancelAll('chapter-pass-changed');
            this.#clearOptimisticMarkReadState('chapter-pass-changed');
            this.#invalidateVisiblePageSegmentSnapshot('chapter-pass-changed');
        }
        const runtime = this.bookReadingRuntime;
        const owner = state.scope ? this.#markReadOwner({
            document: this.#currentPageTrackingDocument(),
        }) : null;
        const current = () => globalThis.reader === this && !this.#closed
            && this.bookReadingRuntime === runtime
            && runtime?.state?.snapshotRevision === state.revision
            && (owner ? this.#isMarkReadOwnerCurrent(owner) : runtime?.state?.context?.isEndPage === true);
        if (!current()) {
            this.#pendingCommittedUnmarkProjection = null;
            return;
        }
        if (!owner) {
            this.#pendingCommittedUnmarkProjection = null;
        }
        const offer = this.#recentPageMarkUndoOffer;
        if (offer && !offer.acceptProjection(state, {
            accountPresentation: runtime.state.accountPresentation,
            document: this.#currentPageTrackingDocument(),
            endcapVisible: this.bookEndcap?.visible === true,
        })) {
            this.#retireRecentPageMarkUndoOffer('projection-changed', false);
            if (!current()) return;
        }
        applyBookReadingProjection(this, state, progress =>
            this.applyBookReadingProgress(progress, 'native-chapter-publication', true));
        this.#resumeConfirmedTurnAfterChapterAdmission();
        if (this.#bookPositionRefreshNeeded && state.scope) {
            this.#refreshBookPositionObservation();
        }
        const nextScopeKey = state.scope ? bookScopeKey(state.scope) : null;
        if (passChanged || this.nativeLookupPublishedBookReadingScopeKey !== nextScopeKey) {
            this.refreshNativeLookupHitTargets?.('chapter-pass-publication');
        }
        if (owner && current()) {
            const publication = { revision: state.revision, owner };
            this.#successfulBookReadPublication = publication;
            const mark = this.#markReadBusyOwners.get('visible-screen');
            // Let the controller accept this publication and any newer partial
            // receipt before treating missing coverage as a withdrawal.
            Promise.resolve().then(() => {
                if (publication !== this.#successfulBookReadPublication) return;
                const { revision } = publication;
                if (mark?.capturesUndoOffer && mark.submittedVisibleStableSegmentIDs
                    && this.#isMarkReadOwnerCurrent(mark)
                    && runtime.state.manualReadCoverage(revision, revision,
                        mark.submittedVisibleStableSegmentIDs) === 'withdrawn') {
                    // The reply may still be in flight. A later independent
                    // read cannot authorize navigation for the withdrawn Mark.
                    mark.withdrawnAtRevision = revision;
                }
                this.#markAdvance.reconsider();
            });
        }
    }
    applyBookReadingProgress(articleReadingProgress, _reason = 'unspecified', scoped = false) {
        // Old unqualified Article refreshes are not authority for a chapter pass.
        if (this.bookReadingRuntime && !scoped) return false;
        const incomingProgress = normalizeArticleReadingProgress(articleReadingProgress);
        const incomingReadSegmentIdentifiers = new Set(incomingProgress.readSegmentIdentifiers);
        const incomingSentenceIdentifiersRead = new Set(incomingProgress.sentenceIdentifiersRead);
        for (const segmentIdentifier of this.optimisticReadSegmentIdentifiers) {
            incomingReadSegmentIdentifiers.add(segmentIdentifier);
        }
        for (const sentenceIdentifier of this.optimisticSentenceIdentifiersRead) {
            incomingSentenceIdentifiersRead.add(sentenceIdentifier);
        }
        incomingProgress.readSegmentIdentifiers = Array.from(incomingReadSegmentIdentifiers);
        incomingProgress.sentenceIdentifiersRead = Array.from(incomingSentenceIdentifiersRead);
        const previousSlideTrackingSignature = this.#nativeSlideTrackingSignature();
        this.articleReadingProgress = incomingProgress;
        this.markedAsFinished = !!this.articleReadingProgress.articleMarkedAsFinished;
        this.bookEndcap?.setFinished(this.markedAsFinished);
        this.#syncTOCReadStatuses();
        this.lastPageTrackingStateSignature = null;
        this.lastPageTrackingStateSnapshot = null;
        for (const content of this.view?.renderer?.getContents?.() || []) {
            const doc = content?.doc ?? content?.document ?? null;
            if (isDocumentLike(doc)) {
                doc.__manabiLastVisibleStatusHydrationRequestSignature = null;
            }
        }
        // Finish waits for native progress to acknowledge the state change. A
        // restart owns renderer navigation until its own promise settles.
        if (this.completionAction?.type === 'finish') {
            this.#invalidateCompletionAction();
        }
        if (MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) {
            this.#syncPageTrackingButtons('progress-applied', null, 2).catch((error) => console.error(error));
        } else {
            this.pageTrackingStatesGeneration = -1;
            if (this.#canPublishNativeMarkReadStateNow()
                && !this.#lastPageReadAppearance
                && !this.#pageActionFeedback
                && !this.#pendingCommittedUnmarkProjection
                && this.#markReadBusyOwners.size === 0) {
                if (this.nativeMarkReadStateRefreshHandle) {
                    cancelAnimationFrame(this.nativeMarkReadStateRefreshHandle);
                    this.nativeMarkReadStateRefreshHandle = null;
                }
                this.#pendingNativeMarkReadStateRefresh = null;
                void this.#ensureVisiblePageTrackingState('progress-applied').catch((error) => console.error(error));
            } else {
                this.#scheduleNativeMarkReadStateRefresh('progress-applied');
            }
        }
        if (this.#nativeSlideTrackingSignature() !== previousSlideTrackingSignature) {
            this.#postNativeSlideStateReady('progress-applied');
        }
    }
    async navigateBookReadingAction(target) {
        const runtime = this.bookReadingRuntime;
        if (!runtime) return { status: 'superseded' };
        const origin = {
            lifecycleGeneration: this.#lifecycleGeneration,
            renderer: this.view?.renderer,
            accountPresentation: runtime.state.accountPresentation,
            locationRevision: runtime.state.locationRevision,
            // Native publishes the newly committed pass before dispatching
            // navigation. An end page has no chapter scope to carry forward.
            scope: runtime.state.context?.scope ?? {
                articleProgressID: target.articleProgressID,
                articleEpochID: target.articleEpochID,
                chapterKey: null, chapterEpochID: null,
            },
        };
        const ownsOrigin = () => this.bookReadingRuntime === runtime && globalThis.reader === this
            && this.#isRendererLifecycleCurrent(origin.lifecycleGeneration, origin.renderer)
            && runtime.state.accountPresentation === origin.accountPresentation
            && runtime.state.locationRevision === origin.locationRevision;
        const navigationTarget = Object.freeze({ ...target });
        const producer = globalThis.manabiArticleProducer;
        let producerOwner = this.#captureProducerEvidence();
        if (!ownsOrigin()) return { status: 'superseded' };
        if (!producerOwner) {
            // Reset has already committed and published its successor pass.
            // Join that pass's producer admission before creating the physical
            // navigation event, never recapture an owner in its later callback.
            if (!runtime.state.admitsNavigation(navigationTarget)) return { status: 'superseded' };
            if (typeof producer?.ready !== 'function') return { status: 'failed' };
            try { producerOwner = await producer.ready(); }
            catch (_) { return { status: ownsOrigin() ? 'failed' : 'superseded' }; }
            if (!ownsOrigin() || globalThis.manabiArticleProducer !== producer
                || !runtime.state.admitsNavigation(navigationTarget)) return { status: 'superseded' };
            if (!ownsOrigin()) return { status: 'superseded' };
            if (!readerArticleProducerOwnerIsCurrent(producerOwner)) return { status: 'failed' };
        }
        return await runtime.navigate(navigationTarget, { onCompleted: isNavigationCurrent => {
            if (this.bookReadingRuntime !== runtime || globalThis.reader !== this
                || !this.#isRendererLifecycleCurrent(origin.lifecycleGeneration, origin.renderer)
                || runtime.state.accountPresentation !== origin.accountPresentation
                || !readerArticleProducerOwnerIsCurrent(producerOwner)
                || this.hasLoadedLastPosition !== true
                || globalThis.__manabiRestoreInProgress === true
                || !isNavigationCurrent()) return;
            const content = getPrimaryRendererContent(this.view?.renderer);
            const doc = content?.doc ?? content?.document ?? null;
            const bookEvent = runtime.captureEvent(doc);
            const scope = bookEvent?.scope;
            if (scope && (scope.articleProgressID !== origin.scope.articleProgressID
                || scope.articleEpochID !== origin.scope.articleEpochID
                || (scope.chapterKey === origin.scope.chapterKey
                    && scope.chapterEpochID !== origin.scope.chapterEpochID))) return;
            if (!isNavigationCurrent() || !readerArticleProducerOwnerIsCurrent(producerOwner)) return;
            markRestorePositionSaveUserInput('book-action-navigation-completed');
            if (!isNavigationCurrent()) return;
            // Resample through the normal publication path. No relocation is
            // fabricated and delayed chapter admission retains this authority.
            if (bookEvent) this.#publishConfirmedPageTurnProgress({ bookEvent, producerOwner });
            else this.#postConfirmedPageTurnProgress(producerOwner, origin);
        } });
    }
    #currentSectionReadState() {
        const currentPageNumber = typeof this.navHUD?.rendererPageSnapshot?.current === 'number'
            ? this.navHUD.rendererPageSnapshot.current
            : (typeof this.navHUD?.lastRelocateDetail?.pageNumber === 'number'
                ? this.navHUD.lastRelocateDetail.pageNumber
                : null);
        const totalPages = typeof this.navHUD?.rendererPageSnapshot?.total === 'number'
            ? this.navHUD.rendererPageSnapshot.total
            : (typeof this.navHUD?.lastRelocateDetail?.pageCount === 'number'
                ? this.navHUD.lastRelocateDetail.pageCount
                : null);
        const pagesLeft = typeof currentPageNumber === 'number' && typeof totalPages === 'number'
            ? Math.max(0, totalPages - currentPageNumber)
            : null;
        const doc = getPrimaryRendererContent(this.view?.renderer)?.doc;
        if (!isDocumentLike(doc)) {
            return {
                allSectionsRead: true,
                reason: 'missing-document',
                documentURL: null,
                currentPageNumber,
                totalPages,
                pagesLeft,
                segmentCount: 0,
                readSegmentCount: 0,
                unreadSegmentCount: 0,
                optimisticReadSegmentCount: this.optimisticReadSegmentIdentifiers.size,
            };
        }
        const snapshotVisibleSegments = this.visiblePageSegmentSnapshot?.doc === doc
            ? (this.visiblePageSegmentSnapshot?.result?.visibleSegments ?? [])
            : [];
        const segmentNodes = snapshotVisibleSegments.length > 0
            ? snapshotVisibleSegments
                .map((item) => item?.node ?? null)
                .filter((segmentNode) => segmentNode?.tagName?.toLowerCase?.() === 'm-m')
            : Array.from(doc.querySelectorAll(manabiReaderSegmentSelector));
        const segmentIdentifiers = segmentNodes
            .map((segmentNode) => segmentIdentifierForNode(segmentNode))
            .filter((identifier) => typeof identifier === 'string' && identifier.length > 0);
        const segmentIdentifierAliasSets = segmentNodes
            .map((segmentNode) => ({
                aliases: segmentIdentifierAliasesForNode(segmentNode),
                sentenceIdentifier: sentenceIdentifierForNode(segmentNode.closest?.(manabiReaderSentenceSelector)),
            }))
            .filter((item) => item.aliases.length > 0);
        if (segmentIdentifiers.length === 0) {
            return {
                allSectionsRead: true,
                reason: 'empty-section',
                documentURL: doc.URL || doc.location?.href || null,
                currentPageNumber,
                totalPages,
                pagesLeft,
                segmentCount: 0,
                readSegmentCount: 0,
                unreadSegmentCount: 0,
                optimisticReadSegmentCount: this.optimisticReadSegmentIdentifiers.size,
            };
        }
        const readSegmentIdentifiers = new Set([
            ...normalizeArticleReadingProgress(this.articleReadingProgress).readSegmentIdentifiers,
            ...this.optimisticReadSegmentIdentifiers,
        ]);
        const readSentenceIdentifiers = new Set([
            ...normalizeArticleReadingProgress(this.articleReadingProgress).sentenceIdentifiersRead,
            ...this.optimisticSentenceIdentifiersRead,
        ]);
        const unreadSegmentCount = segmentIdentifierAliasSets
            .filter((item) => !(item.sentenceIdentifier && readSentenceIdentifiers.has(item.sentenceIdentifier))
                && !item.aliases.some((identifier) => readSegmentIdentifiers.has(identifier)))
            .length;
        return {
            allSectionsRead: unreadSegmentCount === 0,
            reason: 'segments',
            documentURL: doc.URL || doc.location?.href || null,
            currentPageNumber,
            totalPages,
            pagesLeft,
            segmentCount: segmentIdentifiers.length,
            readSegmentCount: segmentIdentifiers.length - unreadSegmentCount,
            unreadSegmentCount,
            optimisticReadSegmentCount: this.optimisticReadSegmentIdentifiers.size,
            segmentSource: snapshotVisibleSegments.length > 0 ? 'visible-snapshot' : 'document-scan',
        };
    }
    #markReadOwner({
        document = null,
        requireVisibleGeneration = false,
        bookReadingScope = this.bookReadingRuntime?.captureScope(document) ?? null,
    } = {}) {
        return {
            lifecycleGeneration: this.#lifecycleGeneration,
            renderer: this.view?.renderer ?? null,
            document,
            requireVisibleGeneration,
            visiblePageCollectionGeneration: this.visiblePageCollectionGeneration,
            bookReadingScope,
            bookReadingRuntime: this.bookReadingRuntime,
            accountPresentation: this.bookReadingRuntime?.state?.accountPresentation ?? null,
            pageLifetime: this.#pageLifetime,
        };
    }
    // Layout and page movement retire the original visible selection. A
    // previously submitted Mark can retain its receipt in the same chapter.
    #ownsSubmittedMarkReceipt(owner) {
        const runtime = this.bookReadingRuntime;
        if (!runtime || !owner?.capturesUndoOffer || !owner.bookEvent
            || owner.bookReadingRuntime !== runtime || owner.pageLifetime !== this.#pageLifetime
            || owner.diagnosticGeneration !== this.#markReadDiagnosticGeneration
            || globalThis.reader !== this || this.#closed
            || !this.#isRendererLifecycleCurrent(owner.lifecycleGeneration, owner.renderer)
            || runtime.state.accountPresentation !== owner.accountPresentation
            || owner.document !== this.#currentPageTrackingDocument()) return false;
        if (runtime.isScopeCurrent(owner.bookReadingScope, owner.document)) return true;
        if (owner.diagnosticGeneration !== this.#suspendedMarkGeneration
            || owner.bookEvent.locationRevision !== runtime.state.locationRevision) return false;
        return this.#bookReadPublicationReconciling || (runtime.state.ready
            && bookScopeKey(runtime.state.context?.scope) === bookScopeKey(owner.bookReadingScope));
    }
    #isMarkReadOwnerCurrent(owner) {
        return !this.#closed && this.#ownsMarkReadOwner(owner);
    }
    #ownsMarkReadOwner(owner) {
        if (!owner || globalThis.reader !== this || owner.pageLifetime !== this.#pageLifetime
            || owner.bookReadingRuntime !== this.bookReadingRuntime) return false;
        if (this.bookReadingRuntime
            && (this.bookReadingRuntime.state.accountPresentation !== owner.accountPresentation
                || !this.bookReadingRuntime.isScopeCurrent(owner.bookReadingScope, owner.document))) return false;
        // Transport disposal can compare the original owner after #closed is
        // set but before generation retirement. Admission/observation belongs
        // to the coordinator; ordinary Reader continuation remains closed.
        if (this.#lifecycleGeneration !== owner.lifecycleGeneration
            || this.view?.renderer !== owner.renderer) return false;
        if (owner.requireVisibleGeneration === true
            && owner.visiblePageCollectionGeneration !== this.visiblePageCollectionGeneration) return false;
        if (owner.document) {
            // Compare the exact committed document without the ordinary
            // UI-live scope predicate: close has already withdrawn UI work,
            // while the coordinator still disposes this original transport.
            const doc = getCurrentRendererDocument(owner.renderer, owner.document);
            if (doc !== owner.document || !isDocumentLike(doc)) return false;
            const scope = this.#documentScopes.get(doc);
            if (scope && (scope.doc !== doc || scope.lifecycleGeneration !== owner.lifecycleGeneration
                || scope.committed !== true || getPrimaryRendererContent(owner.renderer)?.doc !== doc)) return false;
        }
        return true;
    }
    #validatedMarkReadPayload(payload) {
        if (payload?.stableIdentityVersion !== stableEbookSegmentIdentityVersion) return null;
        const segments = Array.isArray(payload?.segments) ? payload.segments : [];
        if (!Array.isArray(payload?.sentenceIdentifiers)) return null;
        const stableSegments = new Map();
        const sameIntegerArray = (left, right) => left.length === right.length
            && left.every((value, index) => Number.isInteger(value) && value === right[index]);
        const sameOptionalIntegerArray = (left, right) => left == null || right == null
            ? left === right
            : sameIntegerArray(left, right);
        for (const segment of segments) {
            const stableSegmentID = typeof segment?.stableSegmentID === 'string'
                ? segment.stableSegmentID
                : '';
            if (
                !stableSegmentID
                || stableSegmentID.trim() !== stableSegmentID
                || !Array.isArray(segment?.jmdictEntryIds)
                || !Array.isArray(segment?.jmnedictEntryIds)
                || !segment.jmdictEntryIds.every(value => Number.isInteger(value) && value > 0)
                || !segment.jmnedictEntryIds.every(value => Number.isInteger(value) && value > 0)
                || (
                    segment.exampleSentenceJMDictIDs != null
                    && (
                        !Array.isArray(segment.exampleSentenceJMDictIDs)
                        || !segment.exampleSentenceJMDictIDs.every(
                            value => Number.isInteger(value) && value > 0
                        )
                    )
                )
                || typeof segment?.searchString !== 'string'
            ) return null;
            const normalized = {
                jmdictEntryIds: segment.jmdictEntryIds,
                jmnedictEntryIds: segment.jmnedictEntryIds,
                searchString: segment.searchString,
                displayText: typeof segment.displayText === 'string'
                    ? segment.displayText
                    : segment.searchString,
                stableSegmentID,
                segmentIdentifier: stableSegmentID,
                runtimeElementID: typeof segment?.runtimeElementID === 'string'
                    ? segment.runtimeElementID
                    : null,
                sentenceIdentifier: typeof segment?.sentenceIdentifier === 'string'
                    ? segment.sentenceIdentifier
                    : null,
                exampleSentence: typeof segment?.exampleSentence === 'string'
                    ? segment.exampleSentence
                    : null,
                exampleSentenceJMDictIDs: Array.isArray(segment?.exampleSentenceJMDictIDs)
                    ? segment.exampleSentenceJMDictIDs
                    : null,
            };
            const existing = stableSegments.get(stableSegmentID);
            if (existing) {
                const sameDurableFacts = sameIntegerArray(
                    existing.jmdictEntryIds,
                    normalized.jmdictEntryIds
                ) && sameIntegerArray(
                    existing.jmnedictEntryIds,
                    normalized.jmnedictEntryIds
                )
                    && existing.searchString === normalized.searchString
                    && existing.displayText === normalized.displayText
                    && existing.sentenceIdentifier === normalized.sentenceIdentifier
                    && existing.exampleSentence === normalized.exampleSentence
                    && sameOptionalIntegerArray(
                        existing.exampleSentenceJMDictIDs,
                        normalized.exampleSentenceJMDictIDs
                    );
                if (!sameDurableFacts) return null;
                continue;
            }
            stableSegments.set(stableSegmentID, normalized);
        }
        const sentenceIdentifiers = Array.from(new Set(
            payload.sentenceIdentifiers
                .filter(identifier => typeof identifier === 'string'
                    && identifier.length > 0)
        ));
        if (stableSegments.size === 0 && sentenceIdentifiers.length === 0) return null;
        return {
            ...payload,
            segments: Array.from(stableSegments.values()),
            sentenceIdentifiers,
        };
    }
    #applyCommittedMarkReadPayload(payload, reason, animateStateID = null) {
        const validatedPayload = this.#validatedMarkReadPayload(payload);
        if (!validatedPayload) return 0;
        const payloadSegmentIdentifiers = validatedPayload.segments
            .map(segment => segment.stableSegmentID);
        for (const segmentIdentifier of payloadSegmentIdentifiers) {
            this.optimisticReadSegmentIdentifiers.add(segmentIdentifier);
        }
        for (const sentenceIdentifier of validatedPayload.sentenceIdentifiers) {
            this.optimisticSentenceIdentifiersRead.add(sentenceIdentifier);
        }
        if (animateStateID) {
            this.pageTrackingAnimateReadStateIDs.add(animateStateID);
        }
        const committedProgress = normalizeArticleReadingProgress(this.articleReadingProgress);
        committedProgress.readSegmentIdentifiers = Array.from(new Set([
            ...committedProgress.readSegmentIdentifiers,
            ...payloadSegmentIdentifiers,
        ]));
        committedProgress.sentenceIdentifiersRead = Array.from(new Set([
            ...committedProgress.sentenceIdentifiersRead,
            ...validatedPayload.sentenceIdentifiers,
        ]));
        this.applyBookReadingProgress(committedProgress, reason, true);
        return validatedPayload.segments.length;
    }
    async #submitMarkReadPayload(payload, {
        sectionID,
        owner,
        reason,
        animateStateID = null,
        producerOwner = null,
        originAccountPresentation = null,
        diagnosticGeneration = null,
        refreshCommittedVisibleState = false,
        captureRecentUndoOffer = false,
    }) {
        const bookReadingRuntime = this.bookReadingRuntime;
        const validatedPayload = this.#validatedMarkReadPayload(payload);
        if (!validatedPayload) {
            this.lastNativeMarkReadRequestOutcome = 'failed';
            this.lastNativeMarkReadRequestErrorCode = 'invalidPayload';
            return { success: false, mayAdvance: false };
        }
        if (!producerOwner) {
            this.lastNativeMarkReadRequestOutcome = 'failed';
            this.lastNativeMarkReadRequestErrorCode = 'producerUnavailable';
            globalThis.manabiArticleProducer?.ready?.().catch?.(() => {});
            return { success: false, mayAdvance: false };
        }
        if (this.bookReadingRuntime !== bookReadingRuntime
            || (bookReadingRuntime && !bookReadingRuntime.isScopeCurrent(owner?.bookReadingScope, owner?.document))) {
            this.lastNativeMarkReadRequestOutcome = 'failed';
            this.lastNativeMarkReadRequestErrorCode = 'staleChapterPass';
            return { success: false, mayAdvance: false };
        }
        if (captureRecentUndoOffer) {
            owner.submittedVisibleStableSegmentIDs = validatedPayload.segments.map(segment => segment.stableSegmentID);
        }
        this.#pendingCommittedUnmarkProjection = null;
        const outcome = await this.nativeMarkReadRequestCoordinator.request({
            sectionID,
            owner,
            context: {
                payload: validatedPayload,
                reason,
                animateStateID,
                accountPresentation: bookReadingRuntime?.state.accountPresentation ?? null,
                bookReadingRuntime,
            },
            message: nativeMarkReadCommandMessage(validatedPayload, {
                topWindowURL: window.top.location.href,
                pageURL: owner?.document?.location?.href ?? null,
                bookReadingScope: owner?.bookReadingScope ?? null,
                documentStartedAtMs: readerDocumentStartedAtMs(window.top)
                    ?? readerDocumentStartedAtMs(),
                ...(typeof originAccountPresentation === 'string'
                    && originAccountPresentation.length > 0
                    ? { manualReadOriginAccountPresentation:
                        originAccountPresentation }
                    : {}),
                producerOwner,
            }),
        });
        const completed = { success: outcome.success === true, mayAdvance: false };
        const receipt = this.#pageActionFeedback;
        if (receipt?.accept(diagnosticGeneration, outcome)
            && diagnosticGeneration !== this.#markReadDiagnosticGeneration
            && this.#isMarkReadOwnerCurrent(receipt.owner)) {
            // A chapter command took the diagnostics. Still obtain the
            // authoritative full projection, without reviving auto-advance.
            refreshCommittedVisibleMarkReadState({ outcome, state: bookReadingRuntime?.state,
                isOwnerCurrent: () => receipt === this.#pageActionFeedback
                    && this.#isMarkReadOwnerCurrent(receipt.owner) });
        }
        // A committed write can itself retire its producer. Preserve the native
        // outcome while preventing an old delivery from replacing a newer tap
        // or another reader's diagnostics; the coordinator still fences display.
        if (diagnosticGeneration !== null && (diagnosticGeneration !== this.#markReadDiagnosticGeneration
            || !this.#isRendererLifecycleCurrent(owner.lifecycleGeneration, owner.renderer)
            || globalThis.reader !== this)) return completed;
        this.lastNativeMarkReadRequestOutcome = outcome.outcomeKnown === false
            ? 'unavailable'
            : outcome.success === true
            ? 'committed'
            : 'failed';
        this.lastNativeMarkReadRequestErrorCode = outcome.errorCode ?? '';
        const isUnmarkCommand = validatedPayload.desiredState === 'unmarked';
        if (!completed.success) {
            if (isUnmarkCommand && outcome.errorCode !== 'cancelled') {
                const shouldRetireOffer = outcome.nativeResult?.retireRecentMarkUndoPresentation === true
                    || [
                        'unavailable', 'expired', 'targetMismatch',
                        'supportRevisionMismatch', 'semanticInterference',
                    ].some((token) => String(outcome.errorCode || '').includes(token));
                if (shouldRetireOffer) {
                    this.#retireRecentPageMarkUndoOffer('unmark-rejected');
                }
                if (this.#isMarkReadOwnerCurrent(owner)) {
                    this.bookReadingRuntime?.state?.refresh?.();
                }
            }
            return completed;
        }
        if (outcome.stale || outcome.presentationAllowed === false) return completed;
        try {
            const current = this.#isMarkReadOwnerCurrent(owner);
            if (!current && !(captureRecentUndoOffer && this.#ownsSubmittedMarkReceipt(owner))) return completed;
            const priorUndoOffer = isUnmarkCommand
                ? (this.#recentPageMarkUndoOffer ?? this.#lastPageReadAppearance?.undoOffer ?? null)
                : null;
            if (isUnmarkCommand) {
                this.#retireRecentPageMarkUndoOffer('unmark-committed', false);
            } else if (captureRecentUndoOffer
                && outcome.nativeResult?.recentMarkUndoAvailable === true
                && typeof outcome.nativeResult?.manualSupportRevision === 'string'
                && outcome.nativeResult.manualSupportRevision.length > 0
                && Number.isSafeInteger(outcome.nativeResult?.stateSnapshotSequence)
                && outcome.nativeResult.stateSnapshotSequence > 0
                && Number(outcome.nativeResult?.recentMarkUndoRemainingMilliseconds) > 0) {
                this.#setRecentPageMarkUndoOffer({
                    scope: { ...owner.bookReadingScope },
                    accountPresentation: owner.accountPresentation,
                    document: owner?.document ?? null,
                    sentenceIdentifiers: validatedPayload.sentenceIdentifiers,
                    segments: validatedPayload.segments,
                    visiblePageStableSegmentIDs: owner.visiblePageStableSegmentIDs,
                    stableIdentityVersion: validatedPayload.stableIdentityVersion,
                    nativeSidecarContentFingerprint: validatedPayload.nativeSidecarContentFingerprint ?? '',
                    manualSupportRevision: outcome.nativeResult.manualSupportRevision,
                    stateSnapshotSequence: outcome.nativeResult.stateSnapshotSequence,
                    remainingMs: Number(outcome.nativeResult.recentMarkUndoRemainingMilliseconds),
                });
            } else {
                this.#retireRecentPageMarkUndoOffer('superseded-by-mark', false);
            }
            if (!current) {
                // Refresh the current chapter through its own projection. The
                // original visible selection cannot paint or advance the page.
                const state = this.bookReadingRuntime?.state;
                refreshCommittedVisibleMarkReadState({ outcome, state,
                    isOwnerCurrent: () => state?.ready === true && this.#ownsSubmittedMarkReceipt(owner) });
                return completed;
            }
            if (refreshCommittedVisibleState) {
                const sequence = outcome.nativeResult?.stateSnapshotSequence;
                owner.minimumReadSnapshotSequence = sequence;
                const state = this.bookReadingRuntime?.state;
                const alreadyProjected = state?.ready === true
                    && Number.isSafeInteger(state.snapshotRevision)
                    && Number.isSafeInteger(sequence)
                    && state.snapshotRevision >= sequence;
                const needsFreshUnmarkSample = !alreadyProjected
                    || this.pageTrackingStatesGeneration !== this.visiblePageCollectionGeneration;
                const pendingUnmark = isUnmarkCommand
                    && needsFreshUnmarkSample
                    && Number.isSafeInteger(sequence)
                    && sequence > 0
                    ? {
                        owner,
                        runtime: this.bookReadingRuntime,
                        document: owner?.document ?? this.#currentPageTrackingDocument(),
                        visiblePageCollectionGeneration: this.visiblePageCollectionGeneration,
                        markReadDiagnosticGeneration: this.#markReadDiagnosticGeneration,
                        minimumSnapshotSequence: sequence,
                        undoOffer: priorUndoOffer,
                    }
                    : null;
                if (pendingUnmark) {
                    this.#pendingCommittedUnmarkProjection = pendingUnmark;
                }
                let refreshedVisibleState = false;
                try {
                    refreshedVisibleState = refreshCommittedVisibleMarkReadState({
                        outcome,
                        state,
                        isOwnerCurrent: () => this.#isMarkReadOwnerCurrent(owner),
                    });
                } finally {
                    if (pendingUnmark && !refreshedVisibleState
                        && this.#pendingCommittedUnmarkProjection === pendingUnmark) {
                        this.#pendingCommittedUnmarkProjection = null;
                    }
                }
                if (pendingUnmark && refreshedVisibleState
                    && this.#activePendingCommittedUnmarkProjection() === pendingUnmark) {
                    // Hold the button busy while the fresh post-Unmark chapter
                    // projection and its visible page sample are in flight so
                    // stale pageTrackingStates never flash read=true, undo=false, busy=false.
                    this.pageTrackingStates = [];
                    this.pageTrackingStatesGeneration = -1;
                    this.lastPageTrackingStateSignature = null;
                    this.lastPageTrackingStateSnapshot = null;
                    if (this.#isPendingCommittedUnmarkProjected(pendingUnmark)) {
                        if (MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) {
                            this.#syncPageTrackingButtons('unmark-committed', null, 2).catch(() => {});
                        } else {
                            this.#scheduleNativeMarkReadStateRefresh('unmark-committed');
                        }
                    }
                }
                // A successful native commit still paints after Cancel, but
                // the user's cancellation withdraws optional page advancement.
                completed.mayAdvance = refreshedVisibleState && outcome.cancellationRequested !== true;
            } else {
                if (this.bookReadingRuntime && !this.bookReadingRuntime.state.noteManualReadSnapshot(outcome.nativeResult?.stateSnapshotSequence)) return completed;
                if (!this.#isMarkReadOwnerCurrent(owner)) return completed;
                this.#applyCommittedMarkReadPayload(
                    outcome.context.payload,
                    outcome.context.reason,
                    outcome.context.animateStateID
                );
            }
        } catch (_error) {
            // Optional publication cannot replace a successfully committed Mark.
        }
        return completed;
    }
    applyMarkSectionAsReadResult(result) {
        return this.nativeMarkReadRequestCoordinator?.settle?.(result) ?? false;
    }
    recoverHistoryReadingStatus(observation) {
        return this.nativeMarkReadRequestCoordinator?.recoverHistoryReadingStatus?.(observation)
            ?? Promise.resolve(false);
    }
    failHistoryReadingStatusRecovery(observation) {
        if (globalThis.reader !== this || this.nativeMarkReadRequestCoordinator?.hasOrdinaryPendingRequests
            || !this.nativeMarkReadRequestCoordinator?.ownsHistoryReadingStatusRecovery?.(observation)
            || this.bookReadingRuntime?.bridge?.recoveryInfo || !this.bookReadingRuntime?.state
            .failHistoryReadingStatusRecovery(observation)) return false;
        return this.nativeMarkReadRequestCoordinator?.failHistoryReadingStatusRecovery?.(observation) ?? false;
    }
    reacknowledgeHistoryReadingStatus(observation) {
        return globalThis.reader === this
            && this.nativeMarkReadRequestCoordinator?.ownsHistoryReadingStatusRecovery?.(observation) === true
            && (this.bookReadingRuntime?.state
            .reacknowledgeHistoryReadingStatus(observation) ?? false);
    }
    buildMarkAllSectionsAsReadPayload() {
        const doc = getPrimaryRendererContent(this.view?.renderer)?.doc;
        if (!isDocumentLike(doc)) {
            return null;
        }
        const bootstrap = segmentMetadataBootstrap(doc);
        const segmentNodes = Array.from(doc.querySelectorAll(manabiReaderSegmentSelector))
            .filter((segmentNode) => !segmentNode.closest('.tippy-box'));
        const segmentsByIdentifier = new Map();
        const sentenceIdentifiers = new Set();
        for (const sentenceNode of doc.querySelectorAll(manabiReaderSentenceSelector)) {
            if (sentenceNode.closest?.('.tippy-box')) continue;
            const sentenceIdentifier = sentenceIdentifierForNode(sentenceNode);
            if (sentenceIdentifier) sentenceIdentifiers.add(sentenceIdentifier);
        }
        for (const segmentNode of segmentNodes) {
            const metadata = segmentMetadataForNode(segmentNode, bootstrap);
            const identity = segmentIdentityForNode(segmentNode, bootstrap, metadata);
            const stableSegmentID = identity.stableID;
            if (typeof stableSegmentID !== 'string' || stableSegmentID.length === 0) {
                return null;
            }
            if (segmentsByIdentifier.has(stableSegmentID)) {
                continue;
            }
            let searchString = metadata?.s || metadata?.ns;
            if (typeof searchString !== 'string' || searchString.length === 0) {
                searchString = segmentNode.textContent?.trim?.() || '';
            }
            if (searchString.length === 0) {
                continue;
            }
            const sentenceNode = segmentNode.closest(manabiReaderSentenceSelector);
            const sentenceIdentifier = sentenceIdentifierForNode(sentenceNode) || metadata?.sentenceID || null;
            if (sentenceIdentifier) {
                sentenceIdentifiers.add(sentenceIdentifier);
            }
            const { sentenceHTML, sentenceJMDictIDs } = buildExampleSentenceForSegment(
                segmentNode,
                bootstrap,
                metadata
            );
            segmentsByIdentifier.set(stableSegmentID, {
                jmdictEntryIds: segmentEntryIDsForNode(segmentNode, 'jmdict', bootstrap, metadata),
                jmnedictEntryIds: segmentEntryIDsForNode(segmentNode, 'jmnedict', bootstrap, metadata),
                searchString,
                displayText: metadata?.x || segmentNode.textContent?.trim?.() || searchString,
                runtimeElementID: identity.elementID,
                stableSegmentID,
                sentenceIdentifier: sentenceIdentifier || null,
                segmentIdentifier: stableSegmentID,
                exampleSentence: sentenceHTML,
                exampleSentenceJMDictIDs: sentenceJMDictIDs,
            });
        }
        if (typeof bootstrap?.segmentIDsBySentenceID?.keys === 'function') {
            for (const sentenceID of bootstrap.segmentIDsBySentenceID.keys()) {
                if (typeof sentenceID === 'string' && sentenceID.length > 0) {
                    sentenceIdentifiers.add(sentenceID);
                }
            }
        }
        if (typeof bootstrap?.sentenceArchive?.keys === 'function') {
            for (const sentenceID of bootstrap.sentenceArchive.keys()) {
                if (typeof sentenceID === 'string' && sentenceID.length > 0) {
                    sentenceIdentifiers.add(sentenceID);
                }
            }
        }
        // bootstrap.byID is keyed by BOTH runtime element IDs (metadata.i) and
        // stable IDs (metadata.sid). Always extract canonical metadata.sid so
        // runtime element IDs are never submitted as stableSegmentIDs.
        const bootstrapSegments = Array.isArray(bootstrap?.segments) && bootstrap.segments.length > 0
            ? bootstrap.segments
            : (typeof bootstrap?.byID?.values === 'function' ? Array.from(bootstrap.byID.values()) : []);
        for (const metadata of bootstrapSegments) {
            const stableSegmentID = metadata?.sid;
            if (typeof stableSegmentID !== 'string' || stableSegmentID.length === 0) continue;
            if (typeof metadata?.sentenceID === 'string' && metadata.sentenceID.length > 0) {
                sentenceIdentifiers.add(metadata.sentenceID);
            }
            if (segmentsByIdentifier.has(stableSegmentID)) continue;
            const searchString = metadata?.s || metadata?.ns || metadata?.x || '';
            const sidecarSentence = bootstrap?.sentenceArchive?.get?.(metadata.sentenceID);
            segmentsByIdentifier.set(stableSegmentID, {
                jmdictEntryIds: segmentEntryIDsForMetadata(metadata, 'jmdict'),
                jmnedictEntryIds: segmentEntryIDsForMetadata(metadata, 'jmnedict'),
                searchString,
                displayText: metadata.x || searchString,
                runtimeElementID: metadata.i ?? null,
                stableSegmentID,
                sentenceIdentifier: metadata.sentenceID ?? null,
                segmentIdentifier: stableSegmentID,
                exampleSentence: sidecarSentence?.sentenceHTML ?? null,
                exampleSentenceJMDictIDs: sidecarSentence?.sentenceJMDictIDs ?? null,
            });
        }
        const payloadSegments = Array.from(segmentsByIdentifier.values());
        const payloadSentenceIdentifiers = Array.from(sentenceIdentifiers);
        if (payloadSegments.length === 0 && payloadSentenceIdentifiers.length === 0) {
            return null;
        }
        return {
            stableIdentityVersion: stableEbookSegmentIdentityVersion,
            nativeSidecarContentFingerprint:
                doc.body?.dataset?.mnbNativeSidecarContentFingerprint || '',
            segments: payloadSegments,
            sentenceIdentifiers: payloadSentenceIdentifiers,
        };
    }
    applyCommittedMarkAllSectionsAsReadPayload(payload) {
        return this.#applyCommittedMarkReadPayload(
            payload,
            'native-mark-all-read-committed'
        );
    }
    // Retained only for older diagnostics. Optimistic publication is prohibited.
    applyOptimisticMarkAllSectionsAsReadPayload(_payload) {
        return 0;
    }
    async markAllSectionsAsRead() {
        this.#markAdvance.cancel();
        ++this.#markReadDiagnosticGeneration;
        const producerOwner = this.#captureProducerEvidence();
        const doc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
        const bookEvent = this.bookReadingRuntime?.captureEvent(doc) ?? null;
        if (this.bookReadingRuntime && !bookEvent) return 0;
        const payload = this.buildMarkAllSectionsAsReadPayload();
        if (!payload || !isDocumentLike(doc)) {
            return 0;
        }
        const result = await this.#submitMarkReadPayload(payload, {
            sectionID: `ebook-mark-all:${this.#lifecycleGeneration}`,
            owner: this.#markReadOwner({
                document: doc,
                bookReadingScope: bookEvent?.scope ?? null,
            }),
            reason: 'native-mark-all-read-committed',
            producerOwner,
        });
        return result.success
            ? (payload.segments.length || payload.sentenceIdentifiers.length)
            : 0;
    }
    async markCurrentChapterAsRead(
        source = 'native-chapter-mark', originAccountPresentation = null
    ) {
        this.#markAdvance.cancel();
        const diagnosticGeneration = ++this.#markReadDiagnosticGeneration;
        const reject = code => this.#rejectNativeMarkRead(code, diagnosticGeneration);
        if (this.#closed || globalThis.reader !== this) return false;
        if (this.bookEndcap?.visible || (this.bookReadingRuntime && !this.bookReadingRuntime.state.ready)) {
            return reject('chapterStateUnavailable');
        }
        if (originAccountPresentation !== null) {
            if (typeof originAccountPresentation !== 'string'
                || this.bookReadingRuntime?.state?.accountPresentation !== originAccountPresentation) {
                return reject('staleAccount');
            }
        }
        const producerOwner = this.#captureProducerEvidence();
        if (!producerOwner) return reject('producerUnavailable');
        const doc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
        if (!isDocumentLike(doc)) return reject('visiblePageUnavailable');
        const bookEvent = this.bookReadingRuntime?.captureEvent(doc) ?? null;
        if (this.bookReadingRuntime && !bookEvent) return reject('staleChapterPass');
        const payload = this.buildMarkAllSectionsAsReadPayload();
        if (!payload) return reject('emptyPayload');
        const result = await this.#submitMarkReadPayload(payload, {
            sectionID: `ebook-chapter-mark:${this.#lifecycleGeneration}:${diagnosticGeneration}`,
            owner: this.#markReadOwner({
                document: doc,
                bookReadingScope: bookEvent?.scope ?? null,
            }),
            reason: 'native-chapter-mark-read-committed',
            refreshCommittedVisibleState: true,
            producerOwner,
            originAccountPresentation,
            diagnosticGeneration,
        });
        return result.success === true;
    }
    markVisiblePageAsRead(source = 'native', originAccountPresentation = null, feedbackID = null) {
        return this.#performPageReadAction('mark', source, originAccountPresentation, feedbackID);
    }
    unmarkVisiblePageAsRead(source = 'native', originAccountPresentation = null, feedbackID = null) {
        return this.#performPageReadAction('unmark', source, originAccountPresentation, feedbackID);
    }
    async #performPageReadAction(action, source, originAccountPresentation, feedbackID) {
        this.#markAdvance.cancel();
        const diagnosticGeneration = ++this.#markReadDiagnosticGeneration;
        const reject = code => this.#rejectNativeMarkRead(code, diagnosticGeneration);
        if (this.#closed || globalThis.reader !== this) return false;
        if (this.bookEndcap?.visible || (this.bookReadingRuntime && !this.bookReadingRuntime.state.ready)) {
            return reject('chapterStateUnavailable');
        }
        if (originAccountPresentation !== null) {
            if (typeof originAccountPresentation !== 'string'
                || this.bookReadingRuntime?.state?.accountPresentation !== originAccountPresentation) {
                return reject('staleAccount');
            }
        }
        // Capture both owners before demand hydration. A replacement
        // lifetime cannot grant authority to a tap on the old page.
        const producerOwner = this.#captureProducerEvidence();
        if (!producerOwner) return reject('producerUnavailable');
        const doc = this.#currentPageTrackingDocument();
        if (!isDocumentLike(doc)) return reject('visiblePageUnavailable');
        const bookEvent = this.bookReadingRuntime?.captureEvent(doc) ?? null;
        if (this.bookReadingRuntime && !bookEvent) return reject('staleChapterPass');
        const stateID = 'visible-screen';
        const owner = this.#markReadOwner({
            document: doc,
            requireVisibleGeneration: true,
            bookReadingScope: bookEvent?.scope ?? null,
        });
        owner.diagnosticGeneration = diagnosticGeneration;
        owner.bookEvent = bookEvent;
        this.#pageActionFeedback = typeof feedbackID === 'string' && feedbackID
            ? new PageActionReceipt(feedbackID, diagnosticGeneration, {
                ...owner, requireVisibleGeneration: false, locationRevision: bookEvent?.locationRevision,
            })
            : null;
        const isMark = action === 'mark';
        const actionLabel = isMark ? 'mark-read' : 'unmark-read';
        const ownsPreparation = () => this.#isRendererLifecycleCurrent(owner.lifecycleGeneration, owner.renderer)
            && owner.visiblePageCollectionGeneration === this.visiblePageCollectionGeneration
            && diagnosticGeneration === this.#markReadDiagnosticGeneration
            && globalThis.reader === this;
        this.#markReadBusyOwners.set(stateID, owner);
        try {
            this.#renderPageTrackingButtons(`${actionLabel}-busy`);
            if (!ownsPreparation()) return false;
            const demand = isMark ? 'native-demand' : 'native-unmark-demand';
            const pageTrackingState = this.#cachedVisiblePageState(doc)
                ?? await this.#ensureVisiblePageTrackingState(`${demand}:${source}`, doc);
            if (!ownsPreparation()) return false;
            if (!readerArticleProducerOwnerIsCurrent(producerOwner)) return reject('producerUnavailable');
            if (originAccountPresentation !== null
                && this.bookReadingRuntime?.state?.accountPresentation !== originAccountPresentation) {
                return reject('staleAccount');
            }
            if (this.bookReadingRuntime && !this.bookReadingRuntime.isEventCurrent(bookEvent)) {
                return reject('staleChapterPass');
            }
            if (!pageTrackingState || this.#currentPageTrackingDocument() !== doc
                || this.#cachedVisiblePageState(doc) !== pageTrackingState) {
                return reject('visiblePageUnavailable');
            }
            if (isMark) {
                // Submission installs its own busy owner before its first await.
                return this.#markPageClusterAsRead(
                    stateID, producerOwner, bookEvent, originAccountPresentation, diagnosticGeneration
                );
            }
            if (!this.#undoOfferForPageState(doc, pageTrackingState)) return reject('unmarkUnavailable');
            const result = await this.#submitMarkReadPayload(pageTrackingState.unmarkPayload, {
                sectionID: `ebook-page-unmark:${stateID}:${this.visiblePageCollectionGeneration}`,
                owner,
                reason: 'native-unmark-read-committed',
                refreshCommittedVisibleState: true,
                producerOwner,
                originAccountPresentation,
                diagnosticGeneration,
            });
            return result.success === true;
        } finally {
            if (this.#markReadBusyOwners.get(stateID) === owner) {
                this.#markReadBusyOwners.delete(stateID);
                if (!this.#closed && globalThis.reader === this) {
                    this.#renderPageTrackingButtons(`${actionLabel}-finished`);
                }
            }
        }
    }
    async #markPageClusterAsRead(
        stateID, producerOwner = null, bookEvent = null,
        originAccountPresentation = null,
        diagnosticGeneration = null
    ) {
        // Shell tracking buttons enter here directly; native admission already
        // supplies its generation before demand hydration.
        if (diagnosticGeneration === null) {
            this.#markAdvance.cancel();
            diagnosticGeneration = ++this.#markReadDiagnosticGeneration;
        }
        producerOwner ??= this.#captureProducerEvidence();
        const pageTrackingState = this.pageTrackingStates.find((state) => state.id === stateID);
        if (!pageTrackingState) {
            return this.#rejectNativeMarkRead('visiblePageUnavailable', diagnosticGeneration);
        }
        if (pageTrackingState.payload.segments.length === 0
            && pageTrackingState.payload.sentenceIdentifiers.length === 0) {
            return this.#rejectNativeMarkRead('emptyPayload', diagnosticGeneration);
        }
        if (pageTrackingState.isRead) {
            return true;
        }
        const doc = this.#currentPageTrackingDocument();
        if (!isDocumentLike(doc)) return this.#rejectNativeMarkRead('visiblePageUnavailable', diagnosticGeneration);
        bookEvent ??= this.bookReadingRuntime?.captureEvent(doc) ?? null;
        if (this.bookReadingRuntime && !this.bookReadingRuntime.isEventCurrent(bookEvent)) return this.#rejectNativeMarkRead('staleChapterPass', diagnosticGeneration);
        const advanceOwner = this.#markReadOwner({
            document: doc,
            requireVisibleGeneration: true,
            bookReadingScope: bookEvent?.scope ?? null,
        });
        advanceOwner.diagnosticGeneration = diagnosticGeneration;
        advanceOwner.bookEvent = bookEvent;
        advanceOwner.capturesUndoOffer = true;
        advanceOwner.visiblePageStableSegmentIDs = pageTrackingState.visiblePageStableSegmentIDs;
        const metrics = this.#displayedPageReadMetrics();
        if (Number.isInteger(metrics?.index) && Number.isInteger(metrics.page)) {
            advanceOwner.pendingPage = { index: metrics.index, page: metrics.page };
        }
        advanceOwner.navigationIsCurrent = captureVisibleMarkReadNavigation(doc);
        this.lastNativeMarkReadRequestOutcome = 'pending';
        this.lastNativeMarkReadRequestErrorCode = '';
        this.#markReadBusyOwners.set(stateID, advanceOwner);
        try {
            this.#renderPageTrackingButtons('mark-read-busy');
            const result = await this.#submitMarkReadPayload(pageTrackingState.payload, {
                sectionID: `ebook-page:${stateID}:${this.visiblePageCollectionGeneration}`,
                owner: advanceOwner,
                reason: 'native-mark-read-committed',
                refreshCommittedVisibleState: true,
                captureRecentUndoOffer: true,
                animateStateID: stateID,
                producerOwner,
                originAccountPresentation,
                diagnosticGeneration,
            });
            if (!result.success) return false;
            if (result.mayAdvance) {
                try { this.#advanceAfterMarkRead(advanceOwner); }
                catch (_error) { /* Navigation cannot replace committed success. */ }
            }
            return true;
        } finally {
            if (this.#markReadBusyOwners.get(stateID) === advanceOwner) {
                this.#markReadBusyOwners.delete(stateID);
                if (!this.#closed && globalThis.reader === this) this.#renderPageTrackingButtons('mark-read-finished');
            }
        }
    }
    #rejectNativeMarkRead(errorCode, generation) {
        if (generation !== this.#markReadDiagnosticGeneration || this.#closed || globalThis.reader !== this) return false;
        this.lastNativeMarkReadRequestOutcome = 'failed';
        this.lastNativeMarkReadRequestErrorCode = errorCode;
        console.debug('# READER ebook-native-mark', 'phase=rejected', `errorCode=${errorCode}`);
        this.#renderPageTrackingButtons('mark-read-rejected');
        return false;
    }
    #deferPageTrackingDuringPeek() {
        // The renderer is temporarily scrolled to a neighbor for a card
        // snapshot. Never publish its subjects or read marker as the live page.
        if (!this.view?.renderer?.snapshotPeekActive) return false;
        this.#deferredPageTrackingSync = true;
        return true;
    }
    #cachedVisiblePageState(doc) {
        if (!doc || this.pageTrackingStatesGeneration !== this.visiblePageCollectionGeneration) return null;
        if (this.lastPageTrackingStateSnapshot && this.lastPageTrackingStateSnapshot.document !== doc) return null;
        const state = this.pageTrackingStates.find(item => item.id === 'visible-screen');
        if (!state || (state.payload?.nativeSidecarContentFingerprint || '')
            !== (doc.body?.dataset?.mnbNativeSidecarContentFingerprint || '')) return null;
        return state;
    }
    #undoOfferForPageState(doc, state) {
        if (!state?.isRead || !state.canUnmark) return null;
        const offer = this.#pageUndoOfferForDocument(doc);
        return offer && state.unmarkPayload?.segments === offer.segments
            && state.unmarkPayload.expectedManualSupportRevision === offer.manualSupportRevision ? offer : null;
    }
    #activePendingCommittedUnmarkProjection(doc = this.#currentPageTrackingDocument()) {
        const pending = this.#pendingCommittedUnmarkProjection;
        if (!pending) return null;
        const runtime = this.bookReadingRuntime;
        const isValid = !this.#closed
            && globalThis.reader === this
            && !this.bookEndcap?.visible
            && isDocumentLike(doc)
            && pending.document === doc
            && pending.visiblePageCollectionGeneration === this.visiblePageCollectionGeneration
            && pending.markReadDiagnosticGeneration === this.#markReadDiagnosticGeneration
            && runtime === pending.runtime
            && runtime?.state?.ready === true
            && this.#isMarkReadOwnerCurrent(pending.owner);
        if (!isValid) {
            this.#pendingCommittedUnmarkProjection = null;
            return null;
        }
        return pending;
    }
    #isPendingCommittedUnmarkProjected(pending = this.#pendingCommittedUnmarkProjection) {
        if (!pending) return true;
        const revision = pending.runtime?.state?.snapshotRevision;
        return pending.runtime?.state?.ready === true
            && Number.isSafeInteger(revision)
            && revision >= pending.minimumSnapshotSequence;
    }
    #clearPendingCommittedUnmarkProjectionIfSatisfied(doc = this.#currentPageTrackingDocument()) {
        const pending = this.#activePendingCommittedUnmarkProjection(doc);
        if (pending && this.#isPendingCommittedUnmarkProjected(pending)) {
            this.#pendingCommittedUnmarkProjection = null;
        }
    }
    async #ensureVisiblePageTrackingState(reason = 'native-demand', explicitDoc = null) {
        const doc = this.#currentPageTrackingDocument(explicitDoc);
        if (isDocumentLike(explicitDoc) && !doc) {
            return null;
        }
        if (!isDocumentLike(doc)) {
            this.pageTrackingStates = [];
            this.pageTrackingStatesGeneration = -1;
            this.#pendingCommittedUnmarkProjection = null;
            this.#renderPageTrackingButtons(`${reason}:no-doc`);
            return null;
        }
        const pendingUnmark = this.#activePendingCommittedUnmarkProjection(doc);
        if (pendingUnmark && !this.#isPendingCommittedUnmarkProjected(pendingUnmark)) {
            return null;
        }
        const cached = this.#cachedVisiblePageState(doc);
        if (cached) {
            this.#clearPendingCommittedUnmarkProjectionIfSatisfied(doc);
            return cached;
        }
        if (this.#deferPageTrackingDuringPeek()) return null;
        const syncGeneration = this.visiblePageCollectionGeneration;
        const visibleRange = this.#visibleRangeForDocument(doc);
        // A collapsed range cannot authorize a new action or advance. A
        // committed Undo already owns this document and page generation.
        // Reproject it using the same snapshot/viewport geometry as button
        // sync, so a missing range never consumes the only publication.
        if (visibleRange?.collapsed === true && !pendingUnmark) return null;
        const visibleSegmentsResult = this.#visiblePageSegmentResult(
            doc,
            visibleRange,
            `mark-read-state:${reason}`,
            {
                includeClientRects: false,
                postLookupTargets: false,
                prepareLookupIndex: false,
                hydrateStatuses: false,
            }
        );
        if (
            syncGeneration !== this.visiblePageCollectionGeneration
            || this.#currentPageTrackingDocument(doc) !== doc
        ) {
            return null;
        }
        const sample = this.#samplePageTrackingState(
            doc, visibleRange, visibleSegmentsResult, syncGeneration, reason, 'pageTracking.ensureState.cache'
        );
        if (!sample) return null;
        const { states } = sample;
        this.pageTrackingStates = states;
        this.pageTrackingStatesGeneration = syncGeneration;
        this.#clearPendingCommittedUnmarkProjectionIfSatisfied(doc);
        this.#renderPageTrackingButtons(reason);
        return states.find((state) => state.id === 'visible-screen') ?? null;
    }
    #renderPageTrackingButtons(reason = 'unspecified') {
        if (globalThis.reader !== this) return;
        const container = document.getElementById('page-tracking-container');
        const buttonHost = document.getElementById('page-tracking-buttons');
        const notifyPageTrackingSideEffects = (available) => {
            try {
                if (previous?.undoOffer !== this.#lastPageReadAppearance?.undoOffer) {
                    this.#postNativeSlideStateReady('undo-appearance');
                }
                const sampled = !this.bookEndcap?.visible && this.bookReadingRuntime?.state.ready === true
                    && this.pageTrackingStatesGeneration === this.visiblePageCollectionGeneration;
                // An empty page or a hidden control can hand off immediately.
                // A real button still awaiting its producer cannot.
                const needsControl = mayShowPage && (!!visibleState || !!completionAction);
                this.view?.renderer?.pageTrackingDidPublish?.(available || (sampled && !needsControl));
            } catch (_error) {}
        };
        const postNativeMarkReadState = (available, state = null, isBusy = false) => {
            try {
                window.webkit?.messageHandlers?.ebookNativeMarkReadState?.postMessage?.({
                    available: !!available,
                    isRead: !!state?.isRead,
                    canUnmark: !!state?.canUnmark,
                    isBusy: !!isBusy,
                    hasAnyMarkedReadContent: !!state?.hasAnyMarkedReadContent,
                    settledPageActionID,
                    stateID: state?.id ?? null,
                    reason,
                    requestOutcome: this.lastNativeMarkReadRequestOutcome ?? 'none',
                    requestErrorCode: this.lastNativeMarkReadRequestErrorCode ?? '',
                });
            } catch (_error) {}
            notifyPageTrackingSideEffects(available);
        };
        const pageTrackingStates = this.pageTrackingStates || [];
        const hasStates = pageTrackingStates.length > 0;
        const completionAction = this.completionAction;
        const producerReady = this.#markReadProducerReadiness?.ready
            ?? readerArticleProducerIsOptional();
        const mayShowPage = !this.#closed && !this.bookEndcap?.visible
            && (!this.bookReadingRuntime || this.bookReadingRuntime.state.ready)
            && document.body?.dataset?.mnbMarkReadButtonsVisible !== 'false';
        const markReadButtonsVisible = mayShowPage && producerReady;
        const visibleState = pageTrackingStates.find((state) => state.id === 'visible-screen') ?? null;
        // Layout invalidation can land between the committed read sample and
        // the Mark request's final control update. Keep the same page's paint
        // while it is awaiting a sample, including through those control renders.
        const metrics = this.#displayedPageReadMetrics();
        const doc = this.#currentPageTrackingDocument();
        const pageOffer = this.#undoOfferForPageState(doc, visibleState);
        const previous = this.#lastPageReadAppearance;
        const samePage = metrics && doc && previous?.doc === doc && previous.index === metrics.index
            && previous.page === metrics.page && !completionAction && !this.#closed && !this.bookEndcap?.visible;
        const awaitingSample = !visibleState && mayShowPage
            && this.pageTrackingStatesGeneration !== this.visiblePageCollectionGeneration
            && (reason === 'invalidation:renderer.relocate'
                || reason === 'invalidation:renderer.goTo' || reason === 'invalidation:document-load'
                || /^invalidation:(font-(size|family)-change(-child)?|layout-change|resize|orientation)$/.test(reason)
                || /^(un)?mark-read-(busy|finished|rejected)$/.test(reason)
                || reason === 'producer-ready' || reason === 'producer-unavailable');
        const pendingUnmark = this.#activePendingCommittedUnmarkProjection(doc);
        const awaitingUnmarkProjection = pendingUnmark !== null;
        const holdSamePageAppearance = samePage && (awaitingSample || this.#bookReadPublicationReconciling || awaitingUnmarkProjection);
        if (!holdSamePageAppearance) {
            this.#lastPageReadAppearance = visibleState && !completionAction && mayShowPage && doc && Number.isInteger(metrics?.page)
                ? { doc, index: metrics.index, page: metrics.page, isRead: !!visibleState.isRead,
                    undoOffer: pageOffer }
                : null;
        }
        const nativeMarkReadState = completionAction
            ? {
                id: `completion-action:${completionAction.type ?? 'unknown'}`,
                isRead: false,
                hasAnyMarkedReadContent: false,
            }
            : visibleState;
        const nativeMarkReadAvailable = markReadButtonsVisible && (!!completionAction || !!nativeMarkReadState);
        const nativeAppearance = holdSamePageAppearance ? {
            isRead: previous.isRead,
            canUnmark: awaitingUnmarkProjection
                ? Boolean(pendingUnmark.undoOffer ?? previous.undoOffer)
                : this.#hasCurrentPageUndoAppearance(),
        } : nativeMarkReadState?.canUnmark && !pageOffer
            ? { ...nativeMarkReadState, canUnmark: false } : nativeMarkReadState;
        if (holdSamePageAppearance) reason = (this.#bookReadPublicationReconciling || awaitingUnmarkProjection)
            ? 'invalidation:same-page-reconciling' : 'invalidation:same-page';
        else if (!producerReady && mayShowPage && visibleState) reason = 'producer-unavailable';
        const nativeMarkReadBusy = completionAction
            ? !!this.completionActionBusy
            : (mayShowPage || holdSamePageAppearance)
                && (this.#isPageTrackingBusy('visible-screen') || (holdSamePageAppearance && awaitingUnmarkProjection));
        if (this.#pageActionFeedback && doc && this.#pageActionFeedback.owner.document !== doc) {
            this.#pageActionFeedback = null;
        }
        const feedback = this.#pageActionFeedback;
        const publication = this.#successfulBookReadPublication;
        const settledPageActionID = feedback && this.#isMarkReadOwnerCurrent(feedback.owner)
            && nativeMarkReadAvailable && !nativeMarkReadBusy && !completionAction && !holdSamePageAppearance
            && this.pageTrackingStatesGeneration === this.visiblePageCollectionGeneration
            && this.#isMarkReadOwnerCurrent(publication?.owner)
            ? feedback.settledID(this.bookReadingRuntime?.state, publication.revision) : null;
        const renderSignature = JSON.stringify({
            hasContainer: container instanceof HTMLElement,
            hasButtonHost: buttonHost instanceof HTMLElement,
            visible: markReadButtonsVisible,
            endcapVisible: !!this.bookEndcap?.visible,
            completion: completionAction ? {
                type: completionAction.type ?? null,
                tone: completionAction.tone ?? null,
                label: completionAction.label ?? null,
                busy: !!this.completionActionBusy,
            } : null,
            states: pageTrackingStates.map((state) => ({
                id: state.id,
                isRead: !!state.isRead,
                canUnmark: !!state.canUnmark,
                hasAnyMarkedReadContent: !!state.hasAnyMarkedReadContent,
                shortLabel: state.shortLabel,
                fullLabel: state.fullLabel,
                busy: this.#isPageTrackingBusy(state.id),
                animate: this.pageTrackingAnimateReadStateIDs.has(state.id),
            })),
            native: {
                available: !!nativeMarkReadAvailable,
                stateID: nativeMarkReadState?.id ?? null,
                isRead: !!nativeAppearance?.isRead,
                canUnmark: !!nativeAppearance?.canUnmark,
                isBusy: !!nativeMarkReadBusy,
                settledPageActionID,
                hasAnyMarkedReadContent: !!nativeMarkReadState?.hasAnyMarkedReadContent,
                requestOutcome: this.lastNativeMarkReadRequestOutcome ?? 'none',
                requestErrorCode: this.lastNativeMarkReadRequestErrorCode ?? '',
                unavailableReason: nativeMarkReadAvailable
                    ? null
                    : (typeof reason === 'string' ? reason : String(reason ?? '')),
            },
        });
        if (this.lastRenderedPageTrackingSignature === renderSignature) {
            notifyPageTrackingSideEffects(nativeMarkReadAvailable);
            return;
        }
        this.lastRenderedPageTrackingSignature = renderSignature;
        const clearHTMLButtons = () => {
            if (container instanceof HTMLElement) container.hidden = true;
            if (buttonHost instanceof HTMLElement) {
                buttonHost.hidden = true;
                buttonHost.innerHTML = '';
            }
        };

        const deferReadMarker = holdSamePageAppearance || (reason === 'invalidation:renderer.relocate'
            && this.view?.renderer?.nativeSlideCommitActive === true);
        const finishWithoutHTMLButtons = (available = nativeMarkReadAvailable) => {
            if (!deferReadMarker) {
                this.#updatePageReadMarker(reason, visibleState);
            }
            this.navHUD?.refreshAuxiliaryLayout?.();
            postNativeMarkReadState(available, nativeAppearance, nativeMarkReadBusy);
        };
        if (!(container instanceof HTMLElement) || !(buttonHost instanceof HTMLElement)) {
            finishWithoutHTMLButtons();
            return;
        }

        if (!MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) {
            clearHTMLButtons();
            finishWithoutHTMLButtons();
            return;
        }

        const shouldShowPageTracking = markReadButtonsVisible && (!!completionAction || hasStates);
        container.hidden = !shouldShowPageTracking;
        buttonHost.hidden = !shouldShowPageTracking;
        if (!shouldShowPageTracking) {
            buttonHost.innerHTML = '';
            finishWithoutHTMLButtons(false);
            return;
        }
        if (completionAction) {
            const isBusy = !!this.completionActionBusy;
            buttonHost.innerHTML = `
                <button
                    class="page-read-button mnb-tracking-button"
                    data-completion-action="${completionAction.type}"
                    data-completion-tone="${completionAction.tone}"
                    data-mnb-force-expanded="true"
                    aria-label="${completionAction.label}"
                    ${isBusy ? 'disabled' : ''}
                >
                    <span class="mnb-tracking-button-status" aria-hidden="true"></span>
                    <span class="mnb-tracking-button-label" aria-hidden="true">${completionAction.label}</span>
                    <span class="sr-only">${completionAction.label}</span>
                </button>
            `;
            this.#updatePageReadMarker(reason, null);
            this.navHUD?.syncPageTrackingButtonsNavigationDisabled?.();
            this.navHUD?.refreshAuxiliaryLayout?.();
            this.#scheduleInitialPaginatorSettle('page-tracking-render.completion-action');
            postNativeMarkReadState(true, nativeMarkReadState, isBusy);
            return;
        }
        postNativeMarkReadState(
            nativeMarkReadAvailable,
            nativeAppearance,
            nativeMarkReadBusy
        );
        buttonHost.innerHTML = pageTrackingStates.map((state) => {
            const isBusy = this.#isPageTrackingBusy(state.id)
                || (state.id === 'visible-screen' && holdSamePageAppearance && awaitingUnmarkProjection);
            const readState = isBusy ? 'pending' : (state.isRead ? 'complete' : 'ready');
            const shouldAnimateRead = this.pageTrackingAnimateReadStateIDs.has(state.id)
                && state.id === 'visible-screen'
                && !!state.isRead
                && !isBusy;
            if (shouldAnimateRead || (this.pageTrackingAnimateReadStateIDs.has(state.id) && !!state.isRead && !isBusy)) {
                this.pageTrackingAnimateReadStateIDs.delete(state.id);
            }
            return `
                <button
                    class="page-read-button mnb-tracking-button"
                    data-page-tracking-id="${state.id}"
                    data-read-state="${readState}"
                    data-mnb-animate-read="${shouldAnimateRead ? 'true' : 'false'}"
                    data-mnb-tracking-section-read="${state.isRead ? 'true' : 'false'}"
                    data-mnb-has-any-marked-read="${state.hasAnyMarkedReadContent ? 'true' : 'false'}"
                    aria-label="${state.fullLabel}"
                    ${state.isRead || isBusy ? 'disabled' : ''}
                >
                    <span class="mnb-tracking-button-status" aria-hidden="true">
                        <span class="mnb-tracking-status-checkmark" aria-hidden="true"></span>
                    </span>
                    <span class="mnb-tracking-button-label" aria-hidden="true">${state.shortLabel}</span>
                    <span class="sr-only">${state.fullLabel}</span>
                </button>
            `;
        }).join('');
        this.#updatePageReadMarker(reason, visibleState);
        this.navHUD?.syncPageTrackingButtonsNavigationDisabled?.();
        this.navHUD?.refreshAuxiliaryLayout?.();
        this.#scheduleInitialPaginatorSettle('page-tracking-render');
    }
    #applyLogicalPageTurnNavigationVisibility(direction, source, details = {}) {
        if (direction !== 'forward' && direction !== 'backward') {
            return;
        }
        const shouldHide = direction === 'forward';
        try {
            recordPageTurnNavigationIntent?.(direction, source, {
                isRTL: this.isRTL,
                ...details,
            });
        } catch (_) {}
        try {
            this.navHUD?.setHideNavigationDueToScroll?.(shouldHide, source, {
                direction,
                isRTL: this.isRTL,
                ...details,
            });
        } catch (error) {
            manabiTimelineMark('pageTurn.navigationVisibility.hudError', {
                direction,
                source,
                message: error?.message || String(error),
            });
        }
        postEbookNavigationVisibilityToNative?.(shouldHide, source, {
            direction,
            isRTL: this.isRTL,
            ...details,
        });
    }
    async #runPageTurn({
        stage,
        prepare = null,
        move,
        complete = null,
        markInputSource = null,
        clearReadChromeReason = 'page-turn-start',
        deferVisiblePageResetUntilMovement = false,
        ignoreIfPageTurnInFlight = false,
        ignoreIfRendererNavigationInFlight = false,
        serializedContinuation = false,
        details = {},
        producerOwner = this.#captureProducerEvidence(),
    }) {
        if (this.#closed) {
            return this.#readerClosedPageTurnResult('before-reader-turn');
        }
        if (typeof move !== 'function') {
            return { ignored: true, reason: 'missingMoveHandler' };
        }
        // Revoke even while a native turn is preparing or waiting in the
        // existing queue: its intent already supersedes optional Mark advance.
        this.#markAdvance.cancel();
        const frame = this.#currentPageTrackingDocument()?.defaultView;
        try { frame?.manabiObserveAutomaticScrollNavigation?.(); } catch (_) {}
        const turnOriginScope = this.bookReadingRuntime?.state.snapshotScope;
        const turnOrigin = turnOriginScope ? {
            lifecycleGeneration: this.#lifecycleGeneration,
            renderer: this.view?.renderer,
            accountPresentation: this.bookReadingRuntime.state.accountPresentation,
            scope: { ...turnOriginScope },
        } : null;
        if (this.#pageTurnInFlight && !serializedContinuation) {
            if (ignoreIfPageTurnInFlight) {
                return { ignored: true, reason: 'pageTurnInFlight' };
            }
            this.#queuedPageTurnRun?.resolve?.({
                ignored: true,
                reason: 'pageTurnQueuedSuperseded',
            });
            this.view?.renderer?.preemptSlideSettle?.();
            return await new Promise((resolve, reject) => {
                this.#queuedPageTurnRun = {
                    stage,
                    prepare,
                    move,
                    complete,
                    markInputSource,
                    clearReadChromeReason,
                    deferVisiblePageResetUntilMovement,
                    ignoreIfPageTurnInFlight,
                    ignoreIfRendererNavigationInFlight,
                    details,
                    producerOwner,
                    resolve,
                    reject,
                };
            });
        }

        // Slide previews and speculative peeks are reversible. Let relocation
        // withdraw the old marker and lookup targets only after real movement.
        deferVisiblePageResetUntilMovement ||= this.#usesSlidePageTurns();
        const renderer = this.view?.renderer;
        const lifetime = this.#pageLifetime;
        const generation = this.#lifecycleGeneration;
        const runtime = this.bookReadingRuntime;
        const account = runtime?.state?.accountPresentation;
        const turnOwnerIsCurrent = () => globalThis.reader === this
            && this.#isRendererLifecycleCurrent(generation, renderer)
            && lifetime === this.#pageLifetime && runtime === this.bookReadingRuntime
            && account === runtime?.state?.accountPresentation;
        const isLookupTurn = details.lookupRelocateSequence != null;
        const lookupOriginIsCurrent = () => !isLookupTurn
            || (turnOwnerIsCurrent() && details.lookupRelocateSequence === this.#relocateSequence);
        const staleLookupTurn = () => ({
            ignored: true,
            reason: 'lookupNavigationSuperseded',
            movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
        });
        const waitForSlideInput = async () => {
            let pending;
            while ((pending = renderer.pendingSlideInput)) {
                if (!await pending || !turnOwnerIsCurrent() || !lookupOriginIsCurrent()) return false;
            }
            return true;
        };
        const startedAt = performanceNowMs();
        this.#pageTurnInFlight = true;
        let result = null;
        let restoredUncommittedTargets = false;
        let moveStarted = false;
        let visibleResetAttempted = false;
        let completionPublished = false;
        const publishCompletion = (value) => {
            if (completionPublished || typeof complete !== 'function') return;
            completionPublished = true;
            try {
                complete(value);
            } catch (error) {
                manabiTimelineMark('pageTurn.reader.run.completionError', {
                    stage,
                    markInputSource,
                    message: error?.message || String(error),
                });
            }
        };
        const completionValue = (value, movementDisposition) => {
            if (value && typeof value === 'object') return value;
            return {
                moved: movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.moved,
                authoritativeNoMove:
                    movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
                movementNotOwned:
                    movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
                movementUncertain:
                    movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.unknown,
                movementDisposition,
                ...(restoredUncommittedTargets
                    ? { restoredUncommittedTargets: true }
                    : {}),
            };
        };
        try {
            // Never use the temporary viewport as the keyboard/lookup origin.
            const rendererOwnershipRefusedBeforeSetup =
                (renderer?.pendingSlideInput && !await waitForSlideInput())
                || (ignoreIfRendererNavigationInFlight && rendererNavigationInFlight(this.view?.renderer));
            let preparedMove;
            if (!lookupOriginIsCurrent()) {
                result = staleLookupTurn();
            } else if (rendererOwnershipRefusedBeforeSetup) {
                result = {
                    ignored: true,
                    reason: 'rendererNavigationInFlight',
                    rendererOwnershipPhase: 'before-reader-turn',
                };
            } else {
                if (markInputSource) {
                    markRestorePositionSavePageTurnInput(markInputSource);
                }
                preparedMove = typeof prepare === 'function'
                    ? await prepare()
                    : undefined;
                if (this.#closed) {
                    result = this.#readerClosedPageTurnResult('after-prepare');
                } else if (!lookupOriginIsCurrent()) {
                    result = staleLookupTurn();
                } else {
                    const rendererOwnershipRefused =
                        (renderer?.pendingSlideInput && !await waitForSlideInput())
                        || (ignoreIfRendererNavigationInFlight && rendererNavigationInFlight(this.view?.renderer));
                    if (preparedMove?.skipMove === true) {
                        result = preparedMove.result;
                    } else if (rendererOwnershipRefused) {
                        result = {
                            ignored: true,
                            reason: 'rendererNavigationInFlight',
                            rendererOwnershipPhase: 'before-renderer-attempt',
                        };
                    } else {
                        const executeMove = async () => {
                            if (this.#closed) {
                                return this.#readerClosedPageTurnResult('before-renderer-attempt');
                            }
                            // runWithNavigationIntent enters through a promise boundary.
                            // Recheck renderer ownership inside that boundary before the
                            // destructive reset and renderer call become one attempt.
                            if (
                                (renderer?.pendingSlideInput && !await waitForSlideInput())
                                || (ignoreIfRendererNavigationInFlight && rendererNavigationInFlight(this.view?.renderer))
                            ) {
                                return {
                                    ignored: true,
                                    reason: 'rendererNavigationInFlight',
                                    rendererOwnershipPhase: 'renderer-attempt',
                                };
                            }
                            if (!lookupOriginIsCurrent()) return staleLookupTurn();
                            if (!deferVisiblePageResetUntilMovement) {
                                visibleResetAttempted = true;
                                this.#clearVisiblePageReadChrome(clearReadChromeReason);
                            }
                            // Errors before this point are safe, authoritative no-ops.
                            // Once the renderer is invoked, a throw can follow visible
                            // mutation or relocation and must remain ambiguous.
                            moveStarted = true;
                            return await move(preparedMove);
                        };
                        result = markInputSource
                            ? await runWithNavigationIntent({
                                source: markInputSource,
                                stage,
                                pageTurn: true,
                                ...details,
                            }, executeMove)
                            : await executeMove();
                    }
                }
            }
            if (this.#closed) {
                result = this.#readerClosedPageTurnResult('after-renderer-attempt');
            } else if (isLookupTurn && (!turnOwnerIsCurrent() || (!lookupOriginIsCurrent()
                && pageTurnMovementDisposition(result) === PAGE_TURN_MOVEMENT_DISPOSITION.noMove))) {
                // A move can relocate itself, while a late no-move receipt
                // cannot declare a competing relocation's targets ready.
                result = staleLookupTurn();
            }
            const movementDisposition = pageTurnMovementDisposition(result);
            if (shouldRequestConfirmedPageTurnProgress(movementDisposition)) {
                // Capture both immutable authorities before the debounce.
                // The callback may run after a frame or chapter-pass change.
                this.#postConfirmedPageTurnProgress(producerOwner, turnOrigin);
            }
            if (
                movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.noMove
                && !deferVisiblePageResetUntilMovement
            ) {
                this.#restoreNativeLookupTargetsAfterUncommittedPageTurn(
                    `${stage}.no-move`
                );
                restoredUncommittedTargets = true;
            }
            // A tentative lookup turn never commits its reset here. A real move
            // emits renderer relocation, whose normal invalidation is the single
            // destructive commit point. This avoids clearing freshly collected
            // destination geometry if relocation settled before this promise.
            let returnValue;
            if (result && typeof result === 'object') {
                returnValue = {
                    ...result,
                    movementDisposition,
                    ...(restoredUncommittedTargets
                        ? { restoredUncommittedTargets: true }
                        : {}),
                };
            } else if (result === true || result === false) {
                returnValue = result;
            } else {
                returnValue = {
                    movementDisposition,
                    ...(restoredUncommittedTargets
                        ? { restoredUncommittedTargets: true }
                        : {}),
                };
            }
            publishCompletion(completionValue(returnValue, movementDisposition));
            return returnValue;
        } catch (error) {
            if (this.#closed) {
                const closedResult = this.#readerClosedPageTurnResult('turn-error');
                publishCompletion(closedResult);
                return closedResult;
            }
            if (!moveStarted && !lookupOriginIsCurrent()) {
                const superseded = staleLookupTurn();
                publishCompletion(superseded);
                return superseded;
            }
            if (!moveStarted) {
                const rendererOwnershipRefused =
                    ignoreIfRendererNavigationInFlight
                    && rendererNavigationInFlight(this.view?.renderer);
                if (rendererOwnershipRefused) {
                    const setupOwnershipResult = {
                        ignored: true,
                        moved: false,
                        movementNotOwned: true,
                        movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
                        failureReason: 'rendererNavigationInFlight',
                        rendererOwnershipPhase: 'setup-error',
                        error: error?.message || String(error),
                    };
                    publishCompletion(setupOwnershipResult);
                    return setupOwnershipResult;
                }
                if (visibleResetAttempted) {
                    try {
                        this.#restoreNativeLookupTargetsAfterUncommittedPageTurn(
                            `${stage}.setup-error`
                        );
                        restoredUncommittedTargets = true;
                    } catch (_restoreError) {}
                }
                manabiTimelineMark('pageTurn.reader.run.setupError', {
                    stage,
                    markInputSource,
                    message: error?.message || String(error),
                    elapsedMs: safeRound(performanceNowMs() - startedAt, 1),
                });
                const setupErrorResult = {
                    moved: false,
                    authoritativeNoMove: true,
                    movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
                    failureReason: 'pageTurnSetupError',
                    error: error?.message || String(error),
                    ...(restoredUncommittedTargets
                        ? { restoredUncommittedTargets: true }
                        : {}),
                };
                publishCompletion(setupErrorResult);
                return setupErrorResult;
            }
            manabiTimelineMark('pageTurn.reader.run.error', {
                stage,
                markInputSource,
                message: error?.message || String(error),
                elapsedMs: safeRound(performanceNowMs() - startedAt, 1),
            });
            if (document.body?.classList?.contains?.('loading')
                && !rendererNavigationInFlight(this.view?.renderer)) {
                this.setLoadingIndicator(false, 'pageTurn.error', { terminal: true });
            }
            throw error;
        } finally {
            manabiTimelineMeasure('pageTurn.run', startedAt, {
                stage,
                markInputSource,
                queued: false,
                hasQueuedPageTurn: !!this.#queuedPageTurnRun,
            }, 0);
            const queuedPageTurnRun = this.#queuedPageTurnRun;
            this.#queuedPageTurnRun = null;
            if (this.#closed) {
                queuedPageTurnRun?.resolve?.(
                    this.#readerClosedPageTurnResult('queued-continuation')
                );
                this.#pageTurnInFlight = false;
            } else if (queuedPageTurnRun) {
                queueMicrotask(() => {
                    void this.#runPageTurn({
                        ...queuedPageTurnRun,
                        serializedContinuation: true,
                    })
                        .then(queuedPageTurnRun.resolve)
                        .catch(queuedPageTurnRun.reject);
                });
            } else {
                this.#pageTurnInFlight = false;
            }
        }
    }
    #restoreNativeLookupTargetsAfterUncommittedPageTurn(reason) {
        this.#scheduleNativeLookupHitTargetRefreshSettle(
            `page-turn-uncommitted:${reason}`
        );
        postNativeLookupPageTurnDisplayReady(
            `page-turn-uncommitted:${reason}`
        );
    }
    #pageReadMarkerTransitionMode(reason = 'unspecified') {
        const value = String(reason || '');
        if (
            value === 'page-turn-start'
            || value.startsWith('relocate')
            || value.startsWith('lazy:relocate')
            || value.startsWith('invalidation:renderer.relocate')
            || value.startsWith('lazy:invalidation:renderer.relocate')
            || value.startsWith('invalidation:renderer.goTo')
            || value.startsWith('lazy:invalidation:renderer.goTo')
            || value.startsWith('invalidation:page-turn')
            || value.startsWith('goTo')
            || value.startsWith('did-display')
            || value.startsWith('page-tracking-visibility.relocate')
        ) {
            return 'instant';
        }
        return 'animated';
    }
    #updatePageReadMarker(reason, state, explicitDoc = null) {
        const isRead = !!state?.isRead && !this.#closed && !this.completionAction && !this.bookEndcap?.visible;
        const doc = isDocumentLike(explicitDoc)
            ? explicitDoc
            : (getPrimaryRendererContent(this.view?.renderer)?.doc ?? null);
        // A silent peek owns the outer marker until capture finishes. A
        // producer refresh or Undo can still replace the live page's state.
        // Save it for restoration without touching the neighbor's pixels.
        const peek = this.#snapshotPeekSavedState;
        if (peek && peek.doc === doc && this.view?.renderer?.snapshotPeekActive) {
            const value = isRead ? 'true' : 'false';
            if (peek.savedPageReadMarkerRead !== value) {
                peek.savedPageReadMarkerRead = value;
                peek.didModifyPageReadMarker = true;
                this.#postNativeSlideStateReady(`page-read-marker:${reason}`);
            }
            return;
        }
        const body = document.body;
        this.#syncPageReadMarkerAxis(doc);
        const previousRead = body?.getAttribute?.('data-page-read-marker-read');
        const read = isRead ? 'true' : 'false';
        if (!isRead && previousRead !== 'true') {
            if (previousRead !== read) {
                body?.setAttribute?.('data-page-read-marker-transition', this.#pageReadMarkerTransitionMode(reason));
                body?.setAttribute?.('data-page-read-marker-read', read);
            }
            return;
        }
        this.#syncPageReadMarkerGeometry(doc);
        if (previousRead === read) return;
        body?.setAttribute?.('data-page-read-marker-transition', this.#pageReadMarkerTransitionMode(reason));
        body?.setAttribute?.('data-page-read-marker-read', read);
        if ((previousRead === 'true') !== isRead && this.view?.renderer?.snapshotPeekActive !== true) {
            this.#postNativeSlideStateReady(`page-read-marker:${reason}`);
        }
    }
    #syncPageReadMarkerAxis(doc) {
        const body = document.body;
        const axis = doc?.body?.classList?.contains?.('reader-vertical-writing') ? 'block' : 'inline';
        if (body?.getAttribute?.('data-page-read-marker-axis') !== axis) {
            body?.setAttribute?.('data-page-read-marker-axis', axis);
        }
        return axis;
    }
    #syncPageReadMarkerGeometry(doc) {
        this.#syncPageReadMarkerAxis(doc);
        const readerStage = document.getElementById?.('reader-stage') ?? null;
        if (typeof HTMLElement !== 'function' || !(readerStage instanceof HTMLElement)) {
            return;
        }
        const preferredFoliateView = this.view?.isConnected ? this.view : null;
        const liveFoliateView =
            (preferredFoliateView && preferredFoliateView.offsetParent !== null ? preferredFoliateView : null)
            || document.querySelector?.('foliate-view:not([hidden])')
            || preferredFoliateView
            || null;
        const stageRect = readerStage.getBoundingClientRect();
        const livePaginator = typeof resolveFoliatePaginator === 'function'
            ? resolveFoliatePaginator(liveFoliateView)
            : null;
        // The shell owns this decoration. The paginator's content viewport
        // supplies its insets even when the current page has only one line.
        const paginatorRect = livePaginator?.getPageContentViewportRect?.();
        const contentRect = paginatorRect?.width > 0 && paginatorRect.height > 0 ? paginatorRect : null;
        if (contentRect && stageRect.width > 0) {
            const left = Math.max(0, contentRect.left - stageRect.left);
            const right = Math.max(0, stageRect.left + stageRect.width - contentRect.left - contentRect.width);
            readerStage.style.setProperty('--mnb-ebook-read-marker-top-left', `${left}px`);
            readerStage.style.setProperty('--mnb-ebook-read-marker-top-right', `${right}px`);
        } else {
            readerStage.style.removeProperty('--mnb-ebook-read-marker-top-left');
            readerStage.style.removeProperty('--mnb-ebook-read-marker-top-right');
        }
        const rootStyle = typeof getComputedStyle === 'function'
            ? getComputedStyle(document.documentElement)
            : null;
        const thickness = parseFloat(rootStyle?.getPropertyValue?.('--mnb-tracking-section-border-size')) || 2;
        const sideNavWidth = parseFloat(rootStyle?.getPropertyValue?.('--side-nav-width')) || 32;
        const markerAnchorRect = contentRect ?? liveFoliateView?.getBoundingClientRect?.();
        if (markerAnchorRect && markerAnchorRect.width > 0 && markerAnchorRect.height > 0 && stageRect.width > 0) {
            const markerLeft = Math.max(0, markerAnchorRect.left - stageRect.left - thickness);
            const markerTop = Math.max(0, markerAnchorRect.top - stageRect.top);
            readerStage.style.setProperty('--mnb-ebook-read-marker-side-left', `${markerLeft}px`);
            readerStage.style.setProperty('--mnb-ebook-read-marker-side-top', `${markerTop}px`);
            readerStage.style.setProperty('--mnb-ebook-read-marker-side-height', `${markerAnchorRect.height}px`);
        } else if (stageRect.width > 0) {
            const markerLeft = Math.max(0, sideNavWidth - thickness);
            readerStage.style.setProperty('--mnb-ebook-read-marker-side-left', `${markerLeft}px`);
            readerStage.style.setProperty('--mnb-ebook-read-marker-side-top', '0px');
            readerStage.style.setProperty('--mnb-ebook-read-marker-side-height', `${stageRect.height}px`);
        } else {
            readerStage.style.removeProperty('--mnb-ebook-read-marker-side-left');
            readerStage.style.removeProperty('--mnb-ebook-read-marker-side-top');
            readerStage.style.removeProperty('--mnb-ebook-read-marker-side-height');
        }
    }
    #clearVisiblePageReadChrome(reason = 'unspecified') {
        this.#lastPageReadAppearance = null;
        if (reason === 'page-turn-start') {
            this.#invalidateVisiblePageSegmentSnapshot(reason);
        }
        if (document.body?.getAttribute?.('data-page-read-marker-read') === 'false') return;
        document.body?.setAttribute?.('data-page-read-marker-transition', this.#pageReadMarkerTransitionMode(reason));
        document.body?.setAttribute?.('data-page-read-marker-read', 'false');
    }
    #clearOptimisticMarkReadState(_reason = 'unspecified') {
        this.optimisticReadSegmentIdentifiers.clear();
        this.optimisticSentenceIdentifiersRead.clear();
    }
    #queuePageTrackingRetry(reason, explicitDoc, retryCount) {
        if (this.#closed) return;
        if (retryCount <= 0) {
            return;
        }
        if (this.pageTrackingRetryHandle) {
            cancelAnimationFrame(this.pageTrackingRetryHandle);
        }
        this.pageTrackingRetryHandle = requestAnimationFrame(() => {
            this.pageTrackingRetryHandle = null;
            if (this.#closed) return;
            this.#syncPageTrackingButtons(reason, explicitDoc, retryCount - 1).catch((error) => console.error(error));
        });
    }
    #schedulePageTrackingSync(reason = 'unspecified', explicitDoc = null, retryCount = 0) {
        if (this.#closed) return;
        if (!MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) {
            this.#scheduleNativeMarkReadStateRefresh(reason, explicitDoc);
            return;
        }
        if (this.pageTrackingDeferredHandle) {
            cancelAnimationFrame(this.pageTrackingDeferredHandle);
            this.pageTrackingDeferredHandle = null;
        }
        if (this.pageTrackingDeferredFrameHandle) {
            cancelAnimationFrame(this.pageTrackingDeferredFrameHandle);
            this.pageTrackingDeferredFrameHandle = null;
        }
        if (this.pageTrackingDeferredReadyCleanup) {
            this.pageTrackingDeferredReadyCleanup();
            this.pageTrackingDeferredReadyCleanup = null;
        }
        const targetDoc = explicitDoc ?? document;
        const runOnStableFrame = () => {
            if (this.#closed) return;
            this.pageTrackingDeferredHandle = requestAnimationFrame(() => {
                this.pageTrackingDeferredHandle = null;
                if (this.#closed) return;
                this.pageTrackingDeferredFrameHandle = requestAnimationFrame(() => {
                    this.pageTrackingDeferredFrameHandle = null;
                    if (this.#closed) return;
                    this.#syncPageTrackingButtons(reason, explicitDoc, retryCount).catch((error) => console.error(error));
                });
            });
        };
        if (targetDoc?.readyState === 'loading') {
            const onReady = () => {
                this.pageTrackingDeferredReadyCleanup = null;
                runOnStableFrame();
            };
            targetDoc.addEventListener('DOMContentLoaded', onReady, { once: true });
            this.pageTrackingDeferredReadyCleanup = () => {
                targetDoc.removeEventListener('DOMContentLoaded', onReady);
            };
            return;
        }
        runOnStableFrame();
    }
    #canPublishNativeMarkReadStateNow() {
        return !this.#closed
            && globalThis.__manabiRestoreInProgress !== true
            && document.body?.classList?.contains?.('loading') !== true;
    }
    #flushPendingNativeMarkReadStateRefresh(flushReason = 'unspecified', { synchronous = false } = {}) {
        if (!this.#canPublishNativeMarkReadStateNow()) return;
        const pending = this.#pendingNativeMarkReadStateRefresh;
        const needsInitialPublish =
            this.pageTrackingStatesGeneration !== this.visiblePageCollectionGeneration
            && (!this.bookReadingRuntime || this.bookReadingRuntime.state?.ready === true);
        if (!pending && !needsInitialPublish) return;
        this.#pendingNativeMarkReadStateRefresh = null;
        const effectiveReason = pending ? `${pending.reason}.flush:${flushReason}` : flushReason;
        const effectiveDoc = pending?.explicitDoc ?? null;
        if (synchronous) {
            if (this.nativeMarkReadStateRefreshHandle) {
                cancelAnimationFrame(this.nativeMarkReadStateRefreshHandle);
                this.nativeMarkReadStateRefreshHandle = null;
            }
            void this.#ensureVisiblePageTrackingState(effectiveReason, effectiveDoc).catch((error) => console.error(error));
            return;
        }
        this.#scheduleNativeMarkReadStateRefresh(effectiveReason, effectiveDoc);
    }
    #scheduleNativeMarkReadStateRefresh(reason = 'unspecified', explicitDoc = null) {
        if (this.#closed) return;
        if (!this.#canPublishNativeMarkReadStateNow()) {
            this.#pendingNativeMarkReadStateRefresh = { reason, explicitDoc };
            if (this.nativeMarkReadStateRefreshHandle) {
                cancelAnimationFrame(this.nativeMarkReadStateRefreshHandle);
                this.nativeMarkReadStateRefreshHandle = null;
            }
            return;
        }
        this.#pendingNativeMarkReadStateRefresh = null;
        if (this.nativeMarkReadStateRefreshHandle) {
            cancelAnimationFrame(this.nativeMarkReadStateRefreshHandle);
            this.nativeMarkReadStateRefreshHandle = null;
        }
        this.nativeMarkReadStateRefreshHandle = requestAnimationFrame(() => {
            this.nativeMarkReadStateRefreshHandle = null;
            if (this.#closed) return;
            if (!this.#canPublishNativeMarkReadStateNow()) {
                this.#pendingNativeMarkReadStateRefresh = { reason, explicitDoc };
                return;
            }
            this.#ensureVisiblePageTrackingState(`lazy:${reason}`, explicitDoc).catch((error) => console.error(error));
        });
    }
    #visibleRangeForDocument(doc) {
        return visibleRangeForNavigationHUDDocument(this.navHUD, doc);
    }
    #collectVisiblePageSegmentGeometry(doc, visibleRange = null, reason = 'visible-page-segment-result', {
        includeClientRects = true,
        includeSegmentMetadata = true,
        viewportSampleDensity = null,
        minimumViewportSampleSegmentCount = 0,
        seedSegmentNodes = null,
        seedSegmentSource = null,
        useOrderedDocumentWindow = false,
    } = {}) {
        const result = collectVisibleSegmentNodesFromRange(doc, visibleRange, {
            includeClientRects,
            includeSegmentMetadata,
            reason,
            viewportSampleDensity,
            minimumViewportSampleSegmentCount,
            seedSegmentNodes,
            seedSegmentSource,
            useOrderedDocumentWindow,
        });
        return includeSegmentMetadata ? prepareVisibleSegmentsResult(result, doc) : result;
    }
    #prepareVisiblePageLookupIndex(doc, result, reason = 'unspecified', prepareLookupIndex = true, {
        includeSurfaceText = true,
    } = {}) {
        return prepareLookupIndex ? buildVisiblePageLookupIndex(doc, result, reason, { includeSurfaceText }) : null;
    }
    #restoreVisiblePageLookupIndex(doc, snapshot, reason = 'unspecified', prepareLookupIndex = true, {
        includeSurfaceText = true,
    } = {}) {
        if (!prepareLookupIndex || !snapshot) {
            return null;
        }
        if (snapshot.lookupIndex && visibleLookupIndexNeedsSidecarRefresh(doc, snapshot.lookupIndex)) {
            snapshot.lookupIndex = this.#prepareVisiblePageLookupIndex(doc, snapshot.result, `${reason}:sidecar-refresh`, true, {
                includeSurfaceText,
            });
        }
        if (snapshot.lookupIndex) {
            doc.manabiVisiblePageLookupIndex = snapshot.lookupIndex;
            if (doc.defaultView) {
                doc.defaultView.__manabiVisiblePageLookupIndex = snapshot.lookupIndex;
            }
            return snapshot.lookupIndex;
        }
        snapshot.lookupIndex = this.#prepareVisiblePageLookupIndex(doc, snapshot.result, reason, true, {
            includeSurfaceText,
        });
        return snapshot.lookupIndex;
    }
    #postVisiblePageLookupTargets(doc, result, reason = 'unspecified', shouldPost = true) {
        if (!shouldPost) return null;
        if (this.view?.renderer?.pageTurnPreviewActive || this.view?.renderer?.snapshotPeekActive) {
            this.#deferredNativeLookupHitTargetRefreshReason = String(reason || 'unspecified');
            return null;
        }
        // A delayed callback must never publish after its iframe stops being
        // the renderer's committed displayed document.
        if (getCurrentRendererDocument(this.view?.renderer, doc) !== doc) return null;
        const transition = nativeLookupFramePublicationTransition({
            previousFrameKey: this.nativeLookupPublishedFrameKey,
            document: doc,
        });
        if (!transition.frameKey) return null;
        if (transition.shouldResetPreviousTargets) {
            this.nativeLookupPublishedBookReadingScopeKey = null;
            // Deliberately omit nativeLookupFrameKey. Swift treats this as a
            // destructive sequence barrier, so a delayed old-frame publication
            // cannot repopulate targets after the displayed-frame handoff.
            window.webkit?.messageHandlers?.nativeLookupHitTargetsUpdated?.postMessage?.({
                targets: [],
                reason: 'nativeLookup.displayedFrameChanged',
                sourceReason: reason,
                isExplicitReset: true,
                isAuthoritativeTargetSet: true,
                visualViewportScale: Number.isFinite(window.visualViewport?.scale) ? window.visualViewport.scale : 1,
                viewportWidth: window.visualViewport?.width ?? window.innerWidth ?? document.documentElement?.clientWidth ?? null,
                viewportHeight: window.visualViewport?.height ?? window.innerHeight ?? document.documentElement?.clientHeight ?? null,
                viewportLeft: 0,
                viewportTop: 0,
            });
        }
        this.nativeLookupPublishedFrameKey = transition.frameKey;
        const publishedScopeKey = bookScopeKey(this.bookReadingRuntime?.captureScope(doc) ?? null);
        const postedCount = postNativeLookupHitTargetsForVisibleSegments(doc, result, reason);
        this.nativeLookupPublishedBookReadingScopeKey = postedCount > 0 ? publishedScopeKey : null;
        return postedCount;
    }
    #hydrateVisiblePageTracking(doc, result, reason, hydrateStatuses, options = {}) {
        if (!hydrateStatuses || !result?.visibleSegments?.length) return;
        hydrateVisibleTrackingStatusesForVisibleSegments(doc, result, reason, {
            ...options,
            adjacentSegmentCount: statusHydrationRadius(this.view?.renderer, options.adjacentSegmentCount),
        });
    }
    #renderableContentProbeResult(doc, visibleRange = null, reason = 'initial-renderable-probe') {
        // This probe only decides whether content is ready to reveal. Finishing the
        // lookup/status critical section here can synchronously apply tracking state
        // and force whole-book layout before the loading cover reaches its first
        // paint. The deferred visible-target refresh finishes that work after reveal.
        return renderableContentProbeResultForDocument(doc, visibleRange, reason);
    }
    #readAloudMarker = null;
    #pendingReadAloudMarker = null;
    #flushReadAloudMarker() {
        const pending = this.#pendingReadAloudMarker;
        if (!pending) return;
        this.#pendingReadAloudMarker = null;
        if (this.view?.renderer !== pending.renderer || this.#currentPageTrackingDocument() !== pending.doc) return;
        // The preview belongs to the user. Restore only the latest highlight,
        // without starting a second turn, whether they committed or cancelled.
        return this.setReadAloudSentence(pending.id, pending.sectionIndex, pending.owner, false, pending.start, pending.length);
    }
    clearReadAloudSentence(owner) {
        if (!owner) return false;
        const queued = this.#pendingReadAloudMarker?.owner === owner;
        if (queued) this.#pendingReadAloudMarker = null;
        if (this.#readAloudMarker?.owner !== owner) return queued;
        this.#readAloudMarker.node.ownerDocument.defaultView?.manabi_clearReadAloudWord?.();
        this.#readAloudMarker.node.classList.remove('mnb-tts-current-sentence');
        this.#readAloudMarker = null;
        return true;
    }
    async setReadAloudSentence(id, sectionIndex, owner, follow, start = 0, length = 0, paused = false) {
        const renderer = this.view?.renderer;
        const doc = this.#currentPageTrackingDocument();
        if (!doc || !id || !owner || this.#closed || globalThis.reader !== this
            || this.bookEndcap?.visible || getPrimaryRendererContentIndex(renderer) !== sectionIndex) return false;
        this.#pendingReadAloudMarker = null;
        const previous = this.#readAloudMarker;
        if (paused && previous?.owner === owner) {
            // Pause can arrive with the same spoken range while a turn is
            // waiting to commit. Retire the turn without clearing that paint.
            previous.turn = {};
            previous.seekOrigin = null;
        }
        if (renderer.snapshotPeekActive || renderer.pageTurnPreviewActive) {
            if (previous && previous.owner !== owner) this.clearReadAloudSentence(previous.owner);
            this.#pendingReadAloudMarker = { renderer, doc, id, sectionIndex, owner, start, length };
            return false;
        }
        const sameSentence = previous?.id === id && previous.owner === owner
            && previous.node.ownerDocument === doc && previous.node.isConnected;
        if (sameSentence && previous.start === start && previous.length === length) return true;
        const node = sameSentence ? previous.node : doc.querySelector(`m-s[sid="${CSS.escape(id)}"]`);
        if (!sameSentence) this.clearReadAloudSentence(previous?.owner);
        if (!node) return false;
        if (!sameSentence) node.classList.add('mnb-tts-current-sentence');
        const word = doc.defaultView?.manabi_updateReadAloudWord?.(node, start, length, { includeFragments: true });
        // didFinish may already be turning to this sentence when its first
        // willSpeak arrives. Share that turn only during continuous playback.
        const turn = sameSentence && follow && length > 0 ? previous.turn : {};
        // A playing seek briefly clears the spoken range. Keep its origin
        // for the first real word, subject to navigation since the seek.
        const seekOrigin = sameSentence && follow && !length && previous.word
            ? { word: previous.word, isCurrent: captureVisibleMarkReadNavigation(doc) } : null;
        const marker = { id, node, owner, start, length, word, turn, seekOrigin };
        this.#readAloudMarker = marker;
        // The first word can be on the previous page of a split sentence.
        // Follow only after a spoken word was actually visible here.
        const origin = sameSentence ? previous.word ?? previous.seekOrigin?.word : previous?.word;
        if (sameSentence && (!origin || !word || origin === word)) return true;

        // Only follow continuous playback from a sentence still on screen.
        // Starting, restoring, or reading ahead by hand must never pull the
        // reader back to the beginning of a sentence on the previous page.
        if (!follow || previous?.owner !== owner || previous.node.ownerDocument !== doc
            || !previous.node.isConnected || !renderer.scrollToReadAloudSentence) return true;
        const navigationIsCurrent = sameSentence && previous.seekOrigin
            ? previous.seekOrigin.isCurrent : captureVisibleMarkReadNavigation(doc);
        const canFollow = () => navigationIsCurrent?.() === true
            && this.#readAloudMarker?.turn === turn && !this.#closed && globalThis.reader === this
            && this.view?.renderer === renderer && this.#currentPageTrackingDocument() === doc
            && !this.bookEndcap?.visible && !this.#pageTurnInFlight && !this.#markAdvance.pending
            && !renderer.scrolled && !renderer.navigationInFlight && !renderer.pageTurnPreviewActive
            && !renderer.snapshotPeekActive && !renderer.pendingSlideInput
            && !isLookupPresented(document.body);
        if (!canFollow()) return true;
        const { visibleBounds } = viewportBoundsForReaderDocument(doc);
        // Sentence wrappers use display:contents. Measure their painted text.
        const isVisible = target => {
            if (Array.isArray(target)) return target.some(isVisible);
            const range = target.startContainer ? target : doc.createRange();
            if (range !== target) range.selectNodeContents(target);
            return positiveClientRectsForNode(range, { includeBoundingFallback: false })
                .some(rect => rectIntersectsBounds(rect, visibleBounds));
        };
        const target = word || node;
        if (!visibleBounds || isVisible(target) || !isVisible(origin || previous.node)) return true;
        try {
            await renderer.scrollToReadAloudSentence(Array.isArray(target) ? target[0] : target, () => {
                if (!canFollow()) throw new DOMException('Read Aloud navigation superseded', 'AbortError');
            });
        } catch (error) {
            if (error?.name !== 'AbortError' && canFollow()) throw error;
        }
        return this.#readAloudMarker?.turn === turn;
    }
    async readAloudPage(doc) {
        const renderer = this.view?.renderer;
        const sequence = this.#relocateSequence;
        const generation = this.visiblePageCollectionGeneration;
        const isCurrent = () => !this.#closed && globalThis.reader === this
            && renderer === this.view?.renderer && this.#relocateSequence === sequence
            && generation === this.visiblePageCollectionGeneration && !renderer.pageTurnPreviewActive
            && !this.bookEndcap?.visible && this.#currentPageTrackingDocument() === doc;
        if (!renderer || !isCurrent()) return null;
        // Snapshot capture scrolls the live frame under a cover. Text can
        // finish loading during capture, so check the page again before sampling.
        let pending = renderer.pendingSlideInput;
        if (renderer.snapshotPeekActive && !pending) return null;
        await doc.defaultView?.manabi_waitForExternalSegmentSidecar?.();
        if (!isCurrent()) return null;
        pending ??= renderer.pendingSlideInput;
        while (pending) {
            if (!await pending || !isCurrent()) return null;
            pending = renderer.pendingSlideInput;
        }
        if (renderer.snapshotPeekActive) return null;
        // A chapter iframe can span many vertical pages. Use the same clipped
        // page geometry as lookup, without publishing targets or painting.
        const result = this.#visiblePageSegmentResult(doc, this.#visibleRangeForDocument(doc), 'read-aloud', {
            includeClientRects: false, postLookupTargets: false,
            prepareLookupIndex: false, hydrateStatuses: false,
        });
        // Lookup sampling includes neighboring segments to avoid misses at
        // page boundaries. Only painted fragments on this page can start speech.
        const { visibleBounds } = viewportBoundsForReaderDocument(doc);
        const sentenceIdentifiers = new Set();
        for (const item of result.visibleSegments) {
            const id = item.segmentMetadata?.sentenceID || item.sentenceIdentifier;
            if (!id || sentenceIdentifiers.has(id)) continue;
            if (positiveClientRectsForNode(item.node).some(rect => rectIntersectsBounds(rect, visibleBounds))) {
                sentenceIdentifiers.add(id);
            }
        }
        return {
            sectionIndex: getPrimaryRendererContentIndex(this.view?.renderer),
            sentenceIdentifiers: [...sentenceIdentifiers],
        };
    }
    visiblePageSegmentResult(doc, visibleRange = null, reason = 'visible-page-segment-result', options = {}) {
        return this.#visiblePageSegmentResult(doc, visibleRange, reason, options);
    }
    #visiblePageSegmentResult(doc, visibleRange = null, reason = 'visible-page-segment-result', options = {}) {
        const resolvedOptions = visiblePageSegmentCollectionOptions(options?.collectionMode, options);
        const {
            postIfCached = false,
            includeClientRects = true,
            includeSegmentMetadata = true,
            postLookupTargets = true,
            prepareLookupIndex = true,
            hydrateStatuses = true,
            hydrateStatusesSynchronously = true,
            hydrateAdjacentStatusSegmentCount,
            hydrateAllowPartialTrackedWords = false,
            hydrateRetainHiddenEbookStatusClasses = false,
            viewportSampleDensity = null,
            minimumViewportSampleSegmentCount = 0,
            seedSegmentNodes = null,
            seedSegmentSource = null,
            useOrderedDocumentWindow = false,
            includeLookupSurfaceText = true,
        } = resolvedOptions;
        const collectionStartedAt = performanceNowMs();
        const hydration = {
            synchronous: hydrateStatusesSynchronously,
            adjacentSegmentCount: hydrateAdjacentStatusSegmentCount,
            allowPartialTrackedWords: hydrateAllowPartialTrackedWords,
            retainHiddenEbookStatusClasses: hydrateRetainHiddenEbookStatusClasses,
        };
        const effectivePostLookupTargets = postLookupTargets;
        const effectiveIncludeClientRects = includeClientRects;
        const collectionVisibleRange = visibleRange;
        if (doc?.defaultView) {
            doc.defaultView.__manabiVisibleSegmentCollectionGeneration = this.visiblePageCollectionGeneration;
        }
        const snapshot = this.visiblePageSegmentSnapshot;
        if (snapshot
            && snapshot.generation === this.visiblePageCollectionGeneration
            && snapshot.doc === doc
            && snapshot.visibleRange === collectionVisibleRange
            && snapshot.includeSegmentMetadata === includeSegmentMetadata
            && (snapshot.includeClientRects === effectiveIncludeClientRects || (snapshot.includeClientRects === true && effectiveIncludeClientRects === false))) {
            manabiTimelineMeasure('visibleSegments.snapshot', collectionStartedAt, {
                reason,
                hit: true,
                includeClientRects: effectiveIncludeClientRects,
                requestedClientRects: includeClientRects,
                postLookupTargets: effectivePostLookupTargets,
                snapshotIncludesClientRects: snapshot.includeClientRects,
                visibleSegmentCount: snapshot.result?.visibleSegments?.length ?? 0,
                source: snapshot.result?.segmentCandidateSource ?? null,
                frameLeft: snapshot.result?.frameLeft ?? null,
                frameTop: snapshot.result?.frameTop ?? null,
                containerLeft: snapshot.result?.containerLeft ?? null,
                containerTop: snapshot.result?.containerTop ?? null,
                firstVisibleSegmentID: snapshot.result?.visibleSegments?.[0]?.node?.id ?? null,
            }, 50);
            if (effectivePostLookupTargets && postIfCached) {
                const postedTargetCount = this.#postVisiblePageLookupTargets(doc, snapshot.result, reason, true);
                if (snapshot.result && postedTargetCount !== null) {
                    snapshot.result.nativeLookupTargetCount = postedTargetCount;
                }
            }
            this.#restoreVisiblePageLookupIndex(doc, snapshot, `${reason}:cached`, prepareLookupIndex, {
                includeSurfaceText: includeLookupSurfaceText,
            });
            this.#hydrateVisiblePageTracking(doc, snapshot.result, `${reason}:cached`, hydrateStatuses, hydration);
            return snapshot.result;
        }
        const result = this.#collectVisiblePageSegmentGeometry(doc, collectionVisibleRange, reason, {
            includeClientRects: effectiveIncludeClientRects,
            includeSegmentMetadata,
            viewportSampleDensity,
            minimumViewportSampleSegmentCount,
            seedSegmentNodes,
            seedSegmentSource,
            useOrderedDocumentWindow,
        });
        const isEmptyBroadEbookResult =
            isEbookContentDocument(doc)
            && (result?.visibleSegments?.length ?? 0) === 0
            && (
                result?.segmentCandidateSource === 'ebook-broad-range-empty'
                || result?.segmentCandidateSource === 'ebook-bounded-empty'
            );
        if (isEmptyBroadEbookResult
            && snapshot
            && snapshot.doc === doc
            && snapshot.includeSegmentMetadata === includeSegmentMetadata
            && (snapshot.result?.visibleSegments?.length ?? 0) > 0) {
            this.#restoreVisiblePageLookupIndex(doc, snapshot, `${reason}:preserved`, prepareLookupIndex, {
                includeSurfaceText: includeLookupSurfaceText,
            });
            this.#hydrateVisiblePageTracking(doc, snapshot.result, `${reason}:preserved`, hydrateStatuses, hydration);
            return snapshot.result;
        }
        this.visiblePageSegmentSnapshot = {
            generation: this.visiblePageCollectionGeneration,
            doc,
            visibleRange: collectionVisibleRange,
            includeClientRects: effectiveIncludeClientRects,
            includeSegmentMetadata,
            result,
            lookupIndex: this.#prepareVisiblePageLookupIndex(doc, result, reason, prepareLookupIndex, {
                includeSurfaceText: includeLookupSurfaceText,
            }),
        };
        manabiTimelineMeasure('visibleSegments.snapshot', collectionStartedAt, {
            reason,
            hit: false,
            includeClientRects: effectiveIncludeClientRects,
            requestedClientRects: includeClientRects,
            postLookupTargets: effectivePostLookupTargets,
            visibleSegmentCount: result?.visibleSegments?.length ?? 0,
            totalSegmentCount: result?.totalSegmentCount ?? 0,
            source: result?.segmentCandidateSource ?? null,
            frameLeft: result?.frameLeft ?? null,
            frameTop: result?.frameTop ?? null,
            frameWidth: result?.frameWidth ?? null,
            frameHeight: result?.frameHeight ?? null,
            containerLeft: result?.containerLeft ?? null,
            containerTop: result?.containerTop ?? null,
            containerWidth: result?.containerWidth ?? null,
            containerHeight: result?.containerHeight ?? null,
            hasExpectedPaginatorContainer: result?.hasExpectedPaginatorContainer === true,
            firstVisibleSegmentID: result?.visibleSegments?.[0]?.node?.id ?? null,
        }, 50);
        const postedTargetCount = this.#postVisiblePageLookupTargets(doc, result, reason, effectivePostLookupTargets);
        if (result && postedTargetCount !== null) {
            result.nativeLookupTargetCount = postedTargetCount;
        }
        this.#hydrateVisiblePageTracking(doc, result, reason, hydrateStatuses, hydration);
        return result;
    }
    #scheduleNativeLookupHitTargetRefreshSettle(reason = 'unspecified', explicitDoc = null) {
        if (this.#closed) return;
        if (this.#shouldDeferNativeLookupHitTargetRefresh(reason)) {
            this.#deferNativeLookupHitTargetRefresh(reason, explicitDoc);
            return;
        }
        // This refresh supersedes any request retained before the display gate opened.
        this.pendingNativeLookupHitTargetRefresh = null;
        if (this.nativeLookupHitTargetRefreshHandle) {
            cancelAnimationFrame(this.nativeLookupHitTargetRefreshHandle);
            this.nativeLookupHitTargetRefreshHandle = null;
        }
        clearTimeout(this.nativeLookupHitTargetRefreshFallbackHandle);
        this.nativeLookupHitTargetRefreshFallbackHandle = null;
        const generation = (this.nativeLookupHitTargetRefreshGeneration || 0) + 1;
        this.nativeLookupHitTargetRefreshGeneration = generation;
        const finishInitialForegroundCriticalSection =
            globalThis.__manabiFinishInitialForegroundCriticalSection;
        const runRefresh = async () => {
            if (this.#closed) return;
            const attachedDocuments = this.#lookupContentWindows()
                .map((view) => view.document)
                .filter(isDocumentLike);
            // didDisplay means Foliate has already columnized a usable page. Do not
            // hold its first lookup/status pass behind fonts.ready: remote or custom
            // fonts can settle much later, leaving the initially visible page inert.
            // The document-load font callback schedules one corrective geometry pass
            // if font metrics actually finish after this provisional pass.
            if (generation !== this.nativeLookupHitTargetRefreshGeneration) {
                return;
            }
            if (!shouldPublishForDocumentFrame({
                scheduledGeneration: generation,
                currentGeneration: this.nativeLookupHitTargetRefreshGeneration,
                explicitDocument: isDocumentLike(explicitDoc) ? explicitDoc : null,
                currentDocuments: attachedDocuments,
            })) {
                return;
            }
            this.nativeLookupHitTargetRefreshHandle = null;
            if (this.#shouldDeferNativeLookupHitTargetRefresh(reason)) {
                this.#deferNativeLookupHitTargetRefresh(reason, explicitDoc);
                return;
            }
            const currentDocs = isDocumentLike(explicitDoc)
                ? [explicitDoc]
                : attachedDocuments;
            const primaryContent = getPrimaryRendererContent(this.view?.renderer);
            const primaryDoc = primaryContent?.doc ?? primaryContent?.document ?? null;
            let primaryVisibleResult = null;
            try {
                for (const doc of currentDocs) {
                    if (
                        doc?.body?.dataset?.mnbNativeSidecarDelivery === 'external'
                        && !doc.manabiExternalSegmentSidecar
                        && typeof doc.defaultView?.manabi_waitForExternalSegmentSidecar === 'function'
                    ) {
                        await doc.defaultView.manabi_waitForExternalSegmentSidecar();
                        if (this.#closed || generation !== this.nativeLookupHitTargetRefreshGeneration) {
                            return;
                        }
                        const refreshedDocuments = this.#lookupContentWindows()
                            .map((view) => view.document)
                            .filter(isDocumentLike);
                        if (!shouldPublishForDocumentFrame({
                            scheduledGeneration: generation,
                            currentGeneration: this.nativeLookupHitTargetRefreshGeneration,
                            // A refresh without an explicit target still captured a
                            // specific frame before yielding to the sidecar load.
                            explicitDocument: doc,
                            currentDocuments: refreshedDocuments,
                        })) {
                            return;
                        }
                        if (this.#shouldDeferNativeLookupHitTargetRefresh(reason)) {
                            this.#deferNativeLookupHitTargetRefresh(reason, explicitDoc);
                            return;
                        }
                    }
                    const visibleRange = this.#visibleRangeForDocument(doc);
                    const result = this.#visiblePageSegmentResult(
                        doc,
                        visibleRange,
                        `scheduled:${reason}`,
                        { postIfCached: true }
                    );
                    if (doc === primaryDoc) {
                        primaryVisibleResult = result;
                    }
                }
                if (
                    document.body?.classList?.contains?.('loading') === true
                    && (primaryVisibleResult?.visibleSegments?.length ?? 0) > 0
                ) {
                    await this.clearLoadingForRelocatedVisibleContent(
                        `native-lookup-refresh:${reason}`,
                        primaryVisibleResult
                    );
                }
            } finally {
                // reader.open() resolves before WebKit's first didDisplay/columnization pass.
                // Keep noncritical native work suppressed through this first visible target and
                // status refresh, which is the deterministic point at which the page is ready
                // for interaction. Later page refreshes find no active initial-load lease.
                if (
                    !this.#closed
                    && generation === this.nativeLookupHitTargetRefreshGeneration
                ) {
                    finishInitialForegroundCriticalSection?.(
                        `nativeLookupRefresh.completed:${reason}`
                    );
                }
            }
        };
        let didRun = false;
        let fallbackHandle = null;
        const runOnce = () => {
            if (didRun) return;
            didRun = true;
            if (this.nativeLookupHitTargetRefreshHandle != null) {
                cancelAnimationFrame(this.nativeLookupHitTargetRefreshHandle);
                this.nativeLookupHitTargetRefreshHandle = null;
            }
            if (fallbackHandle != null) {
                clearTimeout(fallbackHandle);
                if (this.nativeLookupHitTargetRefreshFallbackHandle === fallbackHandle) {
                    this.nativeLookupHitTargetRefreshFallbackHandle = null;
                }
                fallbackHandle = null;
            }
            void runRefresh();
        };
        fallbackHandle = setTimeout(runOnce, 250);
        this.nativeLookupHitTargetRefreshFallbackHandle = fallbackHandle;
        this.nativeLookupHitTargetRefreshHandle = typeof requestAnimationFrame === 'function'
            ? requestAnimationFrame(runOnce)
            : null;
    }
    #shouldDeferNativeLookupHitTargetRefresh(reason = 'unspecified') {
        if (this.view?.renderer?.pageTurnPreviewActive === true
            || this.view?.renderer?.snapshotPeekActive === true) {
            return true;
        }
        if (reason === 'manual') {
            return false;
        }
        return globalThis.__manabiRestoreInProgress === true
            || (
                document.body?.classList?.contains?.('loading') === true
                && this.hasReachedLoadingDidDisplayBoundary !== true
            )
            || this.hasCompletedLastPositionLoadAttempt !== true;
    }
    #deferNativeLookupHitTargetRefresh(reason = 'unspecified', explicitDoc = null) {
        this.pendingNativeLookupHitTargetRefresh = {
            reason,
            explicitDoc: isDocumentLike(explicitDoc) && this.hasCompletedLastPositionLoadAttempt === true ? explicitDoc : null,
            deferredAtMs: performanceNowMs(),
        };
    }
    #flushPendingNativeLookupHitTargetRefresh(reason = 'unspecified') {
        const pending = this.pendingNativeLookupHitTargetRefresh;
        if (!pending || this.#shouldDeferNativeLookupHitTargetRefresh(`${pending.reason}.flush`)) {
            return;
        }
        this.pendingNativeLookupHitTargetRefresh = null;
        this.visiblePageSegmentSnapshot = null;
        this.#scheduleNativeLookupHitTargetRefreshSettle(`${pending.reason}.flush:${reason}`, pending.explicitDoc);
    }
    completeLastPositionLoadAttempt(reason = 'unspecified') {
        this.hasCompletedLastPositionLoadAttempt = true;
        // didDisplay may have deferred visible lookup/status enrichment until the
        // restore attempt became terminal. Flush at that state transition;
        // otherwise a failed restore leaves the terminal visible page inert.
        this.#flushPendingNativeLookupHitTargetRefresh(`last-position-attempt-completed:${reason}`);
        this.#flushPendingNativeMarkReadStateRefresh(`last-position-attempt-completed:${reason}`, { synchronous: true });
    }
    completeLastPositionLoad(reason = 'unspecified') {
        this.hasLoadedLastPosition = true;
        this.completeLastPositionLoadAttempt(reason);
        this.#refreshBookPositionObservation();
    }
    refreshNativeLookupHitTargets(reason = 'manual') {
        if (this.#shouldDeferNativeLookupHitTargetRefresh(reason)) {
            this.#deferNativeLookupHitTargetRefresh(reason);
            return;
        }
        this.visiblePageSegmentSnapshot = null;
        this.#scheduleNativeLookupHitTargetRefreshSettle(reason);
    }
    refreshNativeMarkReadState(reason = 'manual') {
        this.#scheduleNativeMarkReadStateRefresh(reason);
    }
    #updateEbookSubscriptionPreviewPageState({
        localSectionIndex = null,
    } = {}) {
        const isFirstPageInSection = localSectionIndex === 0;
        const docs = this.view?.renderer?.getContents?.()
            ?.map((content) => content?.doc)
            ?.filter(isDocumentLike) || [];
        let changed = false;
        for (const doc of docs) {
            const body = doc.body;
            if (!body) continue;
            const isSubscribed = body.getAttribute('data-mnb-subscription-is-active') === 'true'
                || body.getAttribute('data-manabi-subscription-is-active') === 'true';
            const previewValue = !isSubscribed && isFirstPageInSection ? 'true' : 'false';
            let docChanged = false;
            if (body.getAttribute('data-mnb-ebook-subscription-preview-page') !== previewValue) {
                body.setAttribute('data-mnb-ebook-subscription-preview-page', previewValue);
                docChanged = true;
            }
            if (body.getAttribute('data-manabi-ebook-subscription-preview-page') !== previewValue) {
                body.setAttribute('data-manabi-ebook-subscription-preview-page', previewValue);
                docChanged = true;
            }
            if (docChanged) {
                changed = true;
                doc.manabi_lastVisibleTrackingStatusHydrationSignature = null;
                doc.__manabiLastVisibleStatusHydrationRequestSignature = null;
            }
        }
        return changed;
    }
    #nativeSlideThemeBackground() {
        try {
            const primaryDoc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
            for (const el of [document.body, document.documentElement, primaryDoc?.body, primaryDoc?.documentElement]) {
                if (!el) continue;
                const view = el.ownerDocument?.defaultView ?? globalThis;
                const bg = view?.getComputedStyle?.(el)?.backgroundColor || '';
                if (bg && bg !== 'transparent' && bg !== 'rgba(0, 0, 0, 0)') {
                    return bg;
                }
            }
        } catch (_error) {}
        return '';
    }
    #nativeSlidePresentationSignature() {
        const renderer = this.view?.renderer ?? null;
        const primaryDoc = getPrimaryRendererContent(renderer)?.doc ?? null;
        const metrics = renderer?.settledSlideMetricsSnapshot ?? null;
        const mainBody = document.body;
        const docBody = primaryDoc?.body ?? null;
        return [
            mainBody?.dataset?.mnbReaderPresentationStateSignature ?? '',
            docBody?.dataset?.mnbReaderPresentationStateSignature ?? '',
            mainBody?.getAttribute?.('data-mnb-color-scheme') ?? '',
            mainBody?.getAttribute?.('data-mnb-light-theme') ?? '',
            mainBody?.getAttribute?.('data-mnb-dark-theme') ?? '',
            docBody?.getAttribute?.('data-mnb-color-scheme') ?? '',
            docBody?.getAttribute?.('data-mnb-light-theme') ?? '',
            docBody?.getAttribute?.('data-mnb-dark-theme') ?? '',
            mainBody?.getAttribute?.('data-manabi-color-scheme') ?? '',
            mainBody?.getAttribute?.('data-manabi-light-theme') ?? '',
            mainBody?.getAttribute?.('data-manabi-dark-theme') ?? '',
            docBody?.getAttribute?.('data-mnb-subscription-is-active') ?? '',
            docBody?.getAttribute?.('data-manabi-subscription-is-active') ?? '',
            docBody?.getAttribute?.('data-mnb-writing-direction') ?? '',
            docBody?.dataset?.mnbFoliateWritingMode ?? '',
            metrics?.vertical ?? '',
            metrics?.rtl ?? '',
            docBody?.dataset?.mnbFuriganaEnabled ?? '',
            docBody?.dataset?.mnbFuriganaOriginalOnly ?? '',
            docBody?.dataset?.mnbRomajiModeEnabled ?? '',
            docBody?.dataset?.mnbFamiliarFuriganaEnabled ?? '',
            docBody?.dataset?.mnbLearningFuriganaEnabled ?? '',
            docBody?.dataset?.mnbKnownFuriganaEnabled ?? '',
            docBody?.dataset?.mnbLearningStatusVisibility ?? '',
            docBody?.dataset?.mnbShowFamiliar ?? '',
            docBody?.dataset?.mnbShowKnown ?? '',
            docBody?.dataset?.mnbJlptLevelsEnabled ?? '',
            docBody?.dataset?.mnbTrackingHighlightsEnabled ?? '',
            docBody?.dataset?.mnbStatusFilter ?? '',
            globalThis.manabiReaderFontSizeCSS ?? '',
            docBody?.style?.fontSize ?? '',
            docBody?.style?.fontWeight ?? '',
            mainBody?.style?.getPropertyValue?.('--mnb-webview-obscured-top-inset') ?? '',
            mainBody?.style?.getPropertyValue?.('--mnb-webview-obscured-bottom-inset') ?? '',
            this.#nativeSlideThemeBackground(),
        ].join('|');
    }
    #nativeSlideTrackingState() {
        const primaryDoc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
        const docBody = primaryDoc?.body ?? null;
        const progress = this.articleReadingProgress ?? primaryDoc?.manabi_articleReadingProgress;
        const hasServerPrepaint = Boolean(primaryDoc?.getElementById?.('manabi-ebook-initial-paint-css'));
        const trackingEnabledRaw = docBody?.dataset?.mnbTrackingEnabled ?? '';
        const trackingEnabledToken = hasServerPrepaint && (trackingEnabledRaw === '' || trackingEnabledRaw === 'true')
            ? 'prepaint'
            : trackingEnabledRaw;
        const trackingModelVersion = Number(hasServerPrepaint
            ? primaryDoc?.manabi_trackingMutationVersion
            : primaryDoc?.manabi_trackingModelVersion) || 0;
        const paintSignature = [
            trackingEnabledToken,
            hasServerPrepaint ? '1' : (primaryDoc?.manabi_trackedWordsInitialized === true ? '1' : '0'),
            hasServerPrepaint ? '1' : (primaryDoc?.manabi_ebookTrackingInitialized === true ? '1' : '0'),
            String(primaryDoc?.manabi_visibleTrackingPaintVersion ?? 0),
            progress?.articleMarkedAsFinished === true ? '1' : '0',
        ].join('|');
        const previous = this.#nativeSlideProgressState;
        const segmentList = progress?.readSegmentIdentifiers;
        const sentenceList = progress?.sentenceIdentifiersRead;
        if (!previous || previous.segmentList !== segmentList || previous.sentenceList !== sentenceList) {
            const segments = new Set(segmentList ?? []);
            const sentences = new Set(sentenceList ?? []);
            const sameMembers = (before, after) => {
                if (before?.size !== after.size) return false;
                for (const value of after) {
                    if (!before.has(value)) return false;
                }
                return true;
            };
            const unchanged = previous
                && sameMembers(previous.segments, segments) && sameMembers(previous.sentences, sentences);
            this.#nativeSlideProgressState = {
                segmentList, sentenceList, segments, sentences,
                revision: (previous?.revision ?? 0) + (unchanged ? 0 : 1),
            };
        }
        const progressState = this.#nativeSlideProgressState;
        const signature = [
            paintSignature,
            trackingModelVersion,
            progressState.revision,
            String(progress?.manualSupportRevision ?? ''),
        ].join('|');
        return { signature, paintSignature, progressState, hasServerPrepaint, trackingModelVersion };
    }
    #displayedPageReadMetrics() {
        const renderer = this.view?.renderer;
        if (!renderer?.stagingDifferentSection) return renderer?.settledSlideMetricsSnapshot;
        // The paginator's layout index advances before the visible iframe
        // commits. Font callbacks during staging still belong to the outgoing
        // card. Use its last page for paint only, never to authorize a tap.
        const previous = this.#lastPageReadAppearance;
        return previous && previous.index === renderer.displayedIndex
            && previous.doc === this.#currentPageTrackingDocument() ? previous : null;
    }
    #hasCurrentPageUndoAppearance() {
        const offer = this.#recentPageMarkUndoOffer;
        const appearance = this.#lastPageReadAppearance;
        const metrics = this.#displayedPageReadMetrics();
        return !!offer && appearance?.undoOffer === offer && this.#pageUndoOfferForDocument(appearance.doc) === offer
            && appearance.index === metrics?.index && appearance.page === metrics?.page
            && appearance.doc === getPrimaryRendererContent(this.view.renderer)?.doc;
    }
    #nativeSlideTrackingSignature() {
        return this.#nativeSlideTrackingState().signature;
    }
    #nativeSlideTrackingReuse(previous, next) {
        if (!previous || previous.signature === next.signature
            || previous.doc !== next.doc || previous.layout !== next.layout
            || previous.paintSignature !== next.paintSignature
            || MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS) return null;
        let changedEntryIDs = null;
        if (previous.trackingModelVersion !== next.trackingModelVersion) {
            const mutation = next.doc?.manabi_lastSnapshotWordMutation;
            if (!previous.hasServerPrepaint || !next.hasServerPrepaint
                || next.trackingModelVersion !== previous.trackingModelVersion + 1
                || mutation?.version !== next.trackingModelVersion
                || !Array.isArray(mutation.entryIDs) || mutation.entryIDs.length === 0
                || mutation.entryIDs.length > 128) return null;
            changedEntryIDs = mutation.entryIDs;
        }
        const subjectsUnchanged = (subjects, before, after) => {
            for (const subject of subjects) {
                if (before.has(subject) !== after.has(subject)) return false;
            }
            return true;
        };
        const proofs = this.#nativeSlideSnapshotReadProofs.get(next.doc);
        if (!proofs) return null;
        const tokens = [];
        for (const [token, proof] of proofs) {
            if (proof.signature !== previous.signature || proof.layout !== next.layout
                || proof.metadataGeneration !== next.metadataGeneration) continue;
            if (changedEntryIDs && (!proof.entryIDs || changedEntryIDs.some(id => proof.entryIDs.has(id)))) continue;
            if (!subjectsUnchanged(proof.segments, previous.progressState.segments, next.progressState.segments)
                || !subjectsUnchanged(proof.sentences, previous.progressState.sentences, next.progressState.sentences)) continue;
            proof.signature = next.signature;
            tokens.push(token);
        }
        return tokens.length > 0 ? { from: previous.signature, tokens } : null;
    }
    #nativeSlideProofLayout(metrics, presentationSignature, packageURL) {
        return JSON.stringify([packageURL, metrics?.index, metrics?.pages, metrics?.size, metrics?.scrollProp,
            metrics?.vertical, metrics?.rtl, presentationSignature]);
    }
    #liveNavigationHiddenState() {
        if (this.navHUD && typeof this.navHUD.hideNavigationDueToScroll === 'boolean') {
            return this.navHUD.hideNavigationDueToScroll === true;
        }
        return document.body?.classList?.contains?.('nav-hidden-due-to-scroll') === true;
    }
    getNativeSlideTrackingSignature() {
        return this.#nativeSlideTrackingSignature();
    }
    notifyNativeSlideStateReady(reason = 'manual') {
        this.#postNativeSlideStateReady(reason);
    }
    resetNativeSlideStateDedupe() {
        this.#lastPostedNativeSlideStateKey = null;
        this.#lastPostedNativeSlideTrackingState = null;
    }
    #postNativeSlideStateReady(reason = 'unknown') {
        const bridge = typeof getNativeSlideControllerBridge === 'function'
            ? getNativeSlideControllerBridge()
            : null;
        if (!bridge) return;
        if (this.#closed) {
            this.resetNativeSlideStateDedupe();
            try { bridge.postMessage({ action: 'stateReady', enabled: false, reason: 'closed' }); } catch (_error) {}
            return;
        }
        const renderer = this.view?.renderer;
        if (!renderer) return;
        if (renderer.snapshotPeekActive === true) {
            this.#deferredNativeSlideStateReadyReason = String(reason || 'unknown');
            return;
        }
        const slideEnabled = renderer.getAttribute?.('page-turn') === 'slide'
            && !renderer.scrolled
            && $('#side-bar')?.classList?.contains?.('show') !== true
            && this.bookEndcap?.visible !== true;
        if (!slideEnabled) {
            this.resetNativeSlideStateDedupe();
            try { bridge.postMessage({ action: 'stateReady', enabled: false, reason }); } catch (_error) {}
            return;
        }
        if (document.body?.classList?.contains?.('loading') === true
            || document.documentElement?.dataset?.mnbReaderRenderReady !== '1') {
            return;
        }
        const primaryDoc = getPrimaryRendererContent(renderer)?.doc ?? null;
        const activeHydrationCount = typeof primaryDoc?.__manabiVisibleStatusHydrationActiveCount === 'number'
            ? primaryDoc.__manabiVisibleStatusHydrationActiveCount
            : (globalThis.__manabiVisibleStatusHydrationActiveCount || 0);
        const metrics = renderer.settledSlideMetricsSnapshot;
        if (!metrics || !Number.isFinite(metrics.page) || !Number.isFinite(metrics.pages) || metrics.pages < 3) {
            return;
        }
        const packageURL = String(globalThis.manabiLoadEBookURL || '');
        if (this.#deferredTrackingStatusRefreshReason != null || activeHydrationCount > 0) {
            // The committed control can be ready before the highlighted pixels.
            // A turn may start before hydration finishes on this page.
            if (reason === 'undo-appearance' && !renderer.stagingDifferentSection
                && this.#lastPageReadAppearance?.isRead && this.#hasCurrentPageUndoAppearance()) {
                const offer = this.#lastPageReadAppearance.undoOffer;
                try {
                    bridge.postMessage({
                        action: 'pageUndoOffered', packageURL,
                        sectionIndex: metrics.index, pageIndex: metrics.page, totalPages: metrics.pages,
                        presentationSignature: this.#nativeSlidePresentationSignature(),
                        currentPageIsRead: true, currentPageCanUnmark: true,
                        pageUndoSequence: offer.stateSnapshotSequence,
                    });
                } catch (_error) {}
            }
            return;
        }
        const liveNavHidden = this.#liveNavigationHiddenState();
        const presentationSignature = this.#nativeSlidePresentationSignature();
        const trackingState = this.#nativeSlideTrackingState();
        const trackingSignature = trackingState.signature;
        const themeBackground = this.#nativeSlideThemeBackground();
        const reading = metrics.reading ?? renderer.pageTurnDirection;
        const hasPrevSection = metrics.hasPrevSection === true;
        const hasNextSection = metrics.hasNextSection === true;
        const currentPageIsRead = document.body?.getAttribute?.('data-page-read-marker-read') === 'true';
        const pageUndoSequence = this.#livePageUndoOffer()?.stateSnapshotSequence ?? 0;
        const currentPageCanUnmark = currentPageIsRead && this.#hasCurrentPageUndoAppearance();
        const forcePost = reason === 'didDisplay'
            || reason === 'navHiddenTransitionSettled'
            || reason === 'pageTurnStyleSlide'
            || reason === 'closeSideBar'
            || reason === 'trackedWordsUpdated'
            || reason === 'deferred:trackedWordsUpdated';
        const stateKey = [
            packageURL,
            metrics.index,
            metrics.page,
            metrics.pages,
            liveNavHidden ? '1' : '0',
            presentationSignature,
            trackingSignature,
            themeBackground,
            reading,
            hasPrevSection ? '1' : '0',
            hasNextSection ? '1' : '0',
            currentPageIsRead ? '1' : '0',
            currentPageCanUnmark ? '1' : '0',
            pageUndoSequence,
        ].join('\u001f');
        if (!forcePost && this.#lastPostedNativeSlideStateKey === stateKey) {
            return;
        }
        this.#lastPostedNativeSlideStateKey = stateKey;
        const publication = {
            ...trackingState,
            doc: primaryDoc,
            metadataGeneration: primaryDoc?.manabiSegmentMetadataGeneration ?? 0,
            layout: this.#nativeSlideProofLayout(metrics, presentationSignature, packageURL),
        };
        const trackingReuse = this.#nativeSlideTrackingReuse(this.#lastPostedNativeSlideTrackingState, publication);
        this.#lastPostedNativeSlideTrackingState = publication;
        try {
            bridge.postMessage({
                action: 'stateReady',
                enabled: true,
                reason,
                packageURL,
                sectionIndex: metrics.index,
                pageIndex: metrics.page,
                totalPages: metrics.pages,
                liveNavHidden,
                presentationSignature,
                trackingSignature,
                ...(trackingReuse ? { trackingReuse } : {}),
                themeBackground,
                reading,
                hasPrevSection,
                hasNextSection,
                currentPageIsRead,
                currentPageCanUnmark,
                pageUndoSequence,
            });
        } catch (_error) {}
    }
    canRunSilentSnapshotHarvest({ includeExpandDiag = false } = {}) {
        if (this.#closed) return { ok: false, reason: 'closed' };
        const renderer = this.view?.renderer;
        if (!renderer) return { ok: false, reason: 'noRenderer' };
        if (renderer.getAttribute?.('page-turn') !== 'slide' || renderer.scrolled) {
            return { ok: false, reason: 'notSlidePaginated' };
        }
        if (
            renderer.pageTurnPreviewActive
            || renderer.navigationInFlight
            || renderer.snapshotPeekActive
            || this.#markAdvance.pending
            || this.#pageTurnInFlight
        ) {
            return { ok: false, reason: 'busy' };
        }
        if (
            document.body?.classList?.contains?.('loading') === true
            || document.documentElement?.dataset?.mnbReaderRenderReady !== '1'
        ) {
            return { ok: false, reason: 'loading' };
        }
        if (isLookupPresented(document.body)) {
            return { ok: false, reason: 'lookupPresented' };
        }
        if ($('#side-bar')?.classList?.contains?.('show') === true) {
            return { ok: false, reason: 'sidebarOpen' };
        }
        if (this.bookEndcap?.visible) {
            return { ok: false, reason: 'endcapVisible' };
        }
        const doc = getPrimaryRendererContent(renderer)?.doc ?? null;
        if (!isDocumentLike(doc) || !doc.body) {
            return { ok: false, reason: 'noDocument' };
        }
        if (isLookupPresented(doc.body)) {
            return { ok: false, reason: 'lookupPresented' };
        }
        if (
            this.#pendingSlideHighlights
            || doc.body.__manabiPendingEbookNavigationTransition != null
            || doc.defaultView?.manabi_hasPendingEbookTrackingNavigationTransition?.() === true
        ) {
            return { ok: false, reason: 'pendingNavTransition' };
        }
        if (
            typeof doc.body.__manabiNavigationTransitionUntilMs === 'number'
            && performanceNowMs() < doc.body.__manabiNavigationTransitionUntilMs
        ) {
            return { ok: false, reason: 'navTransitionInFlight' };
        }
        try {
            const selection = doc.defaultView?.getSelection?.();
            if (selection && !selection.isCollapsed) {
                return { ok: false, reason: 'selectionActive' };
            }
        } catch (_error) {}
        if (this.#deferredTrackingStatusRefreshReason != null) {
            return { ok: false, reason: 'pendingTrackingRefresh' };
        }
        if (
            this.nativeMarkReadStateRefreshHandle != null
            || this.pageTrackingDeferredHandle != null
            || this.pageTrackingDeferredFrameHandle != null
            || this.pageTrackingRetryHandle != null
            || this.#pendingCommittedUnmarkProjection != null
        ) {
            return { ok: false, reason: 'pendingPageTrackingRefresh' };
        }
        const activeHydrationCount = typeof doc.__manabiVisibleStatusHydrationActiveCount === 'number'
            ? doc.__manabiVisibleStatusHydrationActiveCount
            : (globalThis.__manabiVisibleStatusHydrationActiveCount || 0);
        if (activeHydrationCount > 0) {
            return { ok: false, reason: 'hydrationInFlight' };
        }
        const metrics = renderer.settledSlideMetricsSnapshot;
        if (
            !metrics
            || !Number.isFinite(metrics.page)
            || !Number.isFinite(metrics.pages)
            || metrics.pages < 3
            || metrics.page < 1
            || metrics.page > metrics.pages - 2
        ) {
            return { ok: false, reason: 'unsettledMetrics' };
        }
        // The read bar has its own opacity transition. Highlight transitions
        // can start several frames after a reveal, especially under load.
        // Capture settled pixels only, ignoring unrelated book animations.
        const active = animation => animation.pending || animation.playState === 'running';
        const markerAnimating = id => document.getElementById?.(id)?.getAnimations?.().some(active);
        if (markerAnimating('page-read-marker-top') || markerAnimating('page-read-marker-side')
            || doc.getAnimations?.().some(animation => active(animation)
                && (animation.transitionProperty === '--mnb-seg-nav-color'
                    || animation.transitionProperty === '--mnb-seg-highlight-color'
                    || animation.transitionProperty === '--mnb-tracking-highlight-alpha'
                    || animation.transitionProperty === '--mnb-highlight-fill-opacity'))) {
            return { ok: false, reason: 'paintInFlight' };
        }
        const currentPageIsRead = document.body?.getAttribute?.('data-page-read-marker-read') === 'true';
        const result = {
            ok: true,
            packageURL: String(globalThis.manabiLoadEBookURL || ''),
            sectionIndex: metrics.index,
            pageIndex: metrics.page,
            stationaryPaint: `${this.#relocateSequence}:${currentPageIsRead ? 1 : 0}`,
            totalPages: metrics.pages,
            liveNavHidden: this.#liveNavigationHiddenState(),
            presentationSignature: this.#nativeSlidePresentationSignature(),
            trackingSignature: this.#nativeSlideTrackingSignature(),
            themeBackground: this.#nativeSlideThemeBackground(),
            reading: metrics.reading ?? renderer.pageTurnDirection,
            hasPrevSection: metrics.hasPrevSection === true,
            hasNextSection: metrics.hasNextSection === true,
            currentPageIsRead,
            currentPageCanUnmark: this.#hasCurrentPageUndoAppearance(),
            pageUndoSequence: this.#livePageUndoOffer()?.stateSnapshotSequence ?? 0,
        };
        if (includeExpandDiag === true && typeof renderer.getExpandedSlideMetricsDiag === 'function') {
            const expandDiag = renderer.getExpandedSlideMetricsDiag();
            if (expandDiag) result.expandDiag = expandDiag;
        }
        return result;
    }
    async beginLiveSlideMissJump({ seq = null, page, simulatedNavHidden } = {}) {
        const result = await this.beginSilentSnapshotPeek({
            page,
            simulatedNavHidden,
            allowDuringCovering: true,
            liveSlideJumpSeq: seq,
        });
        if (result?.ok) {
            this.view?.renderer?.setLiveSlideJumpTarget?.(seq, result.page);
        }
        return result;
    }
    finalizePeekForCommittedTurn() {
        ++this.#snapshotPeekGeneration;
        this.#snapshotPeekEndTailPending = false;
        const renderer = this.view?.renderer ?? null;
        this.#snapshotPeekSavedState?.restorePagePaint?.();
        this.#snapshotPeekSavedState = null;
        // Intentionally preserve `#snapshotPeekSavedTransitionSuppressed` and
        // `mnb-snapshot-peek-no-transition` until the committing `relocate`
        // paint gate (or `cleanupPendingPeekTransitionSuppression`) finishes,
        // so handing off a forward peek to a backward turn never flashes a transition.
        renderer?.endSnapshotPeek?.({ keepSuppressedUntilCleared: false, skipScrollRestore: true });
        return { ok: true };
    }
    #restorePendingPeekTransitionSuppression(source, targetDoc = null) {
        const renderer = this.view?.renderer ?? null;
        const pendingPagePaintRestore = this.#snapshotPeekPendingPagePaintTransitionRestore;
        this.#snapshotPeekPendingPagePaintTransitionRestore = null;
        if (typeof pendingPagePaintRestore === 'function') {
            try { pendingPagePaintRestore(); } catch (_error) {}
        }
        if (this.#snapshotPeekSavedReadMarkerTransition !== undefined) {
            const savedTransition = this.#snapshotPeekSavedReadMarkerTransition;
            this.#snapshotPeekSavedReadMarkerTransition = undefined;
            if (document.body) {
                try {
                    if (savedTransition === null) {
                        document.body.removeAttribute?.('data-page-read-marker-transition');
                    } else {
                        document.body.setAttribute?.('data-page-read-marker-transition', savedTransition);
                    }
                } catch (_error) {}
            }
        }
        const transitionToRestore = this.#snapshotPeekSavedTransitionSuppressed;
        this.#snapshotPeekSavedTransitionSuppressed = null;
        if (!this.#closed && typeof transitionToRestore === 'boolean') {
            const targetDocWin = targetDoc?.defaultView
                ?? getPrimaryRendererContent(renderer)?.doc?.defaultView
                ?? null;
            try {
                targetDocWin?.manabi_refreshEbookTrackingPaintNavigationState?.(
                    this.#liveNavigationHiddenState(),
                    {
                        source,
                        suppressTransition: transitionToRestore,
                    }
                );
            } catch (_error) {}
        }
        document.documentElement?.classList?.remove?.('mnb-snapshot-peek-no-transition');
    }
    cleanupPendingPeekTransitionSuppression({ discardDeferredPageProgress = false } = {}) {
        if (discardDeferredPageProgress) {
            // The failed turn skipped scroll restoration. Its temporary
            // viewport cannot supply live controls or reading progress.
            this.#deferredPageProgress = null;
            this.#deferredPageTrackingSync = false;
        }
        const renderer = this.view?.renderer ?? null;
        if (renderer?.snapshotPeekActive === true) return;
        this.#restorePendingPeekTransitionSuppression('snapshot-peek-commit-cleanup');
        if (!this.#closed && this.#snapshotPeekSavedState == null && !this.#snapshotPeekEndTailPending) {
            this.#flushDeferredSnapshotPeekWork();
        }
    }
    *#snapshotReadSubjects(doc, visibleSegmentsResult) {
        const visibleSegments = visibleSegmentsResult?.visibleSegments;
        if (!Array.isArray(visibleSegments) || visibleSegments.length === 0) return;
        const existingBootstrap = visibleSegmentsResult?.segmentMetadataBootstrap;
        const bootstrap = existingBootstrap && existingBootstrap.renderabilityOnly !== true
            ? existingBootstrap
            : segmentMetadataBootstrap(doc);
        for (const item of visibleSegments) {
            // The prepaint fast path measures geometry without decoding
            // metadata. Resolve its runtime node through the actual sidecar.
            const meta = item?.segmentMetadata
                ?? bootstrap?.byID?.get?.(item?.node?.id)
                ?? bootstrap?.byID?.get?.(item?.segmentIdentifier) ?? null;
            const segmentIdentifier = item?.segmentIdentifier ?? meta?.sid;
            if (typeof segmentIdentifier !== 'string' || segmentIdentifier.length === 0) continue;
            const aliases = Array.isArray(item?.segmentIdentifierAliases) && item.segmentIdentifierAliases.length > 0
                ? [...item.segmentIdentifierAliases]
                : [segmentIdentifier];
            if (typeof meta?.sid === 'string' && meta.sid.length > 0 && !aliases.includes(meta.sid)) {
                aliases.push(meta.sid);
            }
            if (typeof meta?.i === 'string' && meta.i.length > 0 && !aliases.includes(meta.i)) {
                aliases.push(meta.i);
            }
            yield {
                segmentIdentifier,
                snapshotSidecarMetadata: meta,
                snapshotDOMSentenceIdentifier: item.sentenceIdentifier,
                segmentIdentifierAliases: aliases,
                sentenceIdentifier: meta?.sentenceID ?? item?.sentenceIdentifier,
            };
        }
    }
    #isPeekVisibleSegmentsMarkedRead(doc, visibleSegmentsResult) {
        const { segments: readSegmentIdentifiers, sentences: readSentenceIdentifiers } =
            this.#nativeSlideTrackingState().progressState;
        if (readSegmentIdentifiers.size === 0 && readSentenceIdentifiers.size === 0) return false;
        let visibleCount = 0;
        for (const item of this.#snapshotReadSubjects(doc, visibleSegmentsResult)) {
            visibleCount += 1;
            if (!visibleMarkReadSegmentIsRead(item.segmentIdentifier, item, readSegmentIdentifiers, readSentenceIdentifiers)) return false;
        }
        return visibleCount > 0;
    }
    #snapshotWindowCoversPage(doc, result) {
        if (result?.segmentCandidateSource !== 'ordered-document-window'
            || !result.visibleSegments?.length || result.missingIdentifierCount > 0
            || result.seedWindowUnknownProbeCount > 0) return false;
        // A float or positioned block can bring a later run back on screen.
        // Ask WebKit for the two excluded ranges, without enumerating their
        // words or treating a binary search hit as evidence of completeness.
        try {
            const nodes = orderedSegmentNodesForDocument(doc).nodes;
            const start = result.seedWindowStart;
            const end = result.seedWindowEnd;
            if (!Number.isInteger(start) || !Number.isInteger(end)
                || start < 0 || start > end || end >= nodes.length) return false;
            const bounds = viewportBoundsForReaderDocument(doc).visibleBounds;
            if (!bounds) return false;
            const outside = (first, last) => {
                const range = doc.createRange();
                range.setStartBefore(nodes[first]);
                range.setEndAfter(nodes[last]);
                const rect = range.getBoundingClientRect();
                return rectHasPositiveFiniteSize(rect) && !rectIntersectsBounds(rect, bounds);
            };
            return (start === 0 || outside(0, start - 1))
                && (end === nodes.length - 1 || outside(end + 1, nodes.length - 1));
        } catch {
            return false;
        }
    }
    #rememberNativeSlideSnapshotReadState(doc, page, visibleSegmentsResult) {
        const renderer = this.view?.renderer;
        const metrics = renderer?.settledSlideMetricsSnapshot;
        if (!metrics || getPrimaryRendererContent(renderer)?.doc !== doc
            || !Number.isInteger(page) || page < 1 || page > metrics.pages - 2
            || visibleSegmentsResult.visibleSegments.length > 2048) return null;
        const segments = new Set();
        const sentences = new Set();
        let entryIDs = new Set();
        let visibleCount = 0;
        for (const item of this.#snapshotReadSubjects(doc, visibleSegmentsResult)) {
            if (!item.snapshotSidecarMetadata) return null;
            visibleCount += 1;
            segments.add(item.segmentIdentifier);
            for (const alias of item.segmentIdentifierAliases) segments.add(alias);
            if (item.sentenceIdentifier) sentences.add(item.sentenceIdentifier);
            if (item.snapshotDOMSentenceIdentifier) sentences.add(item.snapshotDOMSentenceIdentifier);
            const { j, n } = item.snapshotSidecarMetadata;
            const lexicalIDs = Array.isArray(j) && j.length === 0 && Array.isArray(n) ? n : j;
            if (!Array.isArray(lexicalIDs) || !lexicalIDs.every(Number.isSafeInteger)) {
                entryIDs = null;
            } else if (entryIDs) {
                for (const id of lexicalIDs) entryIDs.add(id);
            }
        }
        if (visibleCount === 0 || visibleCount !== visibleSegmentsResult.visibleSegments.length) return null;
        const token = ++this.#nextNativeSlideSnapshotReadProof;
        const layout = this.#nativeSlideProofLayout(
            metrics, this.#nativeSlidePresentationSignature(), String(globalThis.manabiLoadEBookURL || '')
        );
        let proofs = this.#nativeSlideSnapshotReadProofs.get(doc);
        if (!proofs) {
            proofs = new Map();
            this.#nativeSlideSnapshotReadProofs.set(doc, proofs);
        }
        proofs.set(token, {
            signature: this.#nativeSlideTrackingSignature(), layout, segments, sentences, entryIDs,
            metadataGeneration: doc.manabiSegmentMetadataGeneration ?? 0,
        });
        // Keep at most two native lookahead windows. Losing evidence makes an entry stale.
        if (proofs.size > 24) {
            proofs.delete(proofs.keys().next().value);
        }
        return token;
    }
    async beginSilentSnapshotPeek({
        page, simulatedNavHidden, allowDuringCovering = false, liveSlideJumpSeq = null,
        nativeCaptureAfterScreenUpdates = false,
    } = {}) {
        const renderer = this.view?.renderer ?? null;
        const clearStalePeekSuppressionIfIdle = (targetDoc = null) => {
            if (this.#snapshotPeekSavedState != null || this.#snapshotPeekEndTailPending) return;
            this.#restorePendingPeekTransitionSuppression('snapshot-peek-restore-flag', targetDoc);
            renderer?.finishSnapshotPeekSuppression?.();
            if (!this.#closed) {
                this.#flushDeferredSnapshotPeekWork();
            }
        };
        if (this.#closed || !renderer || typeof renderer.beginSnapshotPeek !== 'function') {
            clearStalePeekSuppressionIfIdle();
            return { ok: false, reason: 'unavailable' };
        }
        const doc = getPrimaryRendererContent(renderer)?.doc ?? null;
        const body = doc?.body ?? null;
        if (!isDocumentLike(doc) || !body) {
            clearStalePeekSuppressionIfIdle(doc);
            return { ok: false, reason: 'noDocument' };
        }
        let pendingSavedState = null;
        if (!this.#snapshotPeekSavedState) {
            const docWin = doc.defaultView;
            const cloneSegmentSet = (value) => {
                if (!value) return null;
                if (value instanceof Set || (typeof docWin?.Set === 'function' && value instanceof docWin.Set)) {
                    const SetCtor = typeof docWin?.Set === 'function' ? docWin.Set : Set;
                    return new SetCtor(value);
                }
                return null;
            };
            const navBar = this.navHUD?.navBar ?? document.getElementById?.('nav-bar') ?? null;
            const initialLiveNavHidden = this.#liveNavigationHiddenState();
            pendingSavedState = {
                doc,
                body,
                navBar,
                savedNavBarHidden: navBar?.classList?.contains?.('nav-hidden-due-to-scroll') === true,
                lastAppliedNavHidden: initialLiveNavHidden,
                didModifyNavPaint: false,
                didModifyNavBar: false,
                didModifyPageReadMarker: false,
                savedPageReadMarkerRead: document.body?.getAttribute?.('data-page-read-marker-read') ?? null,
                savedPageReadMarkerTransition: this.#snapshotPeekSavedReadMarkerTransition !== undefined
                    ? this.#snapshotPeekSavedReadMarkerTransition
                    : (document.body?.getAttribute?.('data-page-read-marker-transition') ?? null),
                liveNavHidden: initialLiveNavHidden,
                previousBodyNavHidden: body.__manabiNavigationHiddenDueToScroll,
                previousBodyPrevNavHidden: body.__manabiPreviousNavigationHiddenDueToScroll,
                subPreviewMnb: body.getAttribute('data-mnb-ebook-subscription-preview-page'),
                subPreviewManabi: body.getAttribute('data-manabi-ebook-subscription-preview-page'),
                previousTransitionSuppressed: null,
                savedVisibleTrackingSegments: cloneSegmentSet(docWin?.__manabiVisibleTrackingStatusSegments),
                savedVisibleTrackingVisualSegments: cloneSegmentSet(docWin?.__manabiVisibleTrackingVisualStatusSegments),
                savedVisibleJLPTLevelSegments: cloneSegmentSet(docWin?.__manabiVisibleJLPTLevelSegments),
                savedHydrationSignature: doc.manabi_lastVisibleTrackingStatusHydrationSignature,
                savedParentHydrationRequestSignature: doc.__manabiLastVisibleStatusHydrationRequestSignature,
                savedTrackingModelVersion: Number(doc.manabi_trackingModelVersion ?? 0) || 0,
            };
        }
        let docStyleMutated = false;
        const pendingPagePaintRestore = this.#snapshotPeekPendingPagePaintTransitionRestore;
        this.#snapshotPeekPendingPagePaintTransitionRestore = null;
        if (typeof pendingPagePaintRestore === 'function') {
            try { pendingPagePaintRestore(); } catch (_error) {}
        }
        const previous = this.#snapshotPeekSavedState;
        if (previous?.restorePagePaint) {
            previous.restorePagePaint();
            previous.restorePagePaint = null;
            docStyleMutated = true;
        }
        const peek = renderer.beginSnapshotPeek(page, { allowDuringCovering, liveSlideJumpSeq });
        if (!peek?.ok) {
            clearStalePeekSuppressionIfIdle(doc);
            return { ok: false, reason: peek?.reason ?? 'peekFailed' };
        }
        const generation = ++this.#snapshotPeekGeneration;
        this.#snapshotPeekEndTailPending = false;
        if (!this.#snapshotPeekSavedState && pendingSavedState) {
            this.#snapshotPeekSavedState = pendingSavedState;
        }
        // A staged card still paints its source even if the HUD already
        // matches the jump. Retire its reveal before yielding to another frame.
        if (liveSlideJumpSeq !== null && this.#pendingSlideHighlights?.doc === doc) {
            const targetHidden = Boolean(simulatedNavHidden);
            this.clearPendingSlideHighlights(doc, targetHidden);
            docStyleMutated = true;
            this.#snapshotPeekSavedTransitionSuppressed ??= false;
            this.#snapshotPeekSavedState.lastAppliedNavHidden = targetHidden;
            this.#snapshotPeekSavedState.didModifyNavPaint = true;
        }
        // WebKit may defer a programmatic scroll. Do not use the outgoing
        // page's geometry to paint or identify the requested destination.
        if (peek.atTarget?.() === false) {
            await this.#waitForAnimationFrames(1);
            if (this.#closed || generation !== this.#snapshotPeekGeneration
                || this.view?.renderer !== renderer || !peek.atTarget()) {
                return { ok: false, reason: 'positionChanged' };
            }
        }
        let navBarNeedsOuterFrameFlush = false;
        let peekPageIsRead = false;
        let peekPageUndoSequence = 0;
        let nativeSlideReadProofToken = null;
        let traceCanSkip = false;
        let traceDidHydrate = false;
        const traceNowMs = () => (typeof performance !== 'undefined' && typeof performance?.now === 'function' ? performance.now() : Date.now());
        const tracePeekStartedAt = traceNowMs();
        let traceRafStartedAt = tracePeekStartedAt;
        try {
            const isFirstPageInSection = peek.page === 1;
            const isSubscribed = body.getAttribute('data-mnb-subscription-is-active') === 'true'
                || body.getAttribute('data-manabi-subscription-is-active') === 'true';
            const previewValue = !isSubscribed && isFirstPageInSection ? 'true' : 'false';
            if (body.getAttribute('data-mnb-ebook-subscription-preview-page') !== previewValue) {
                body.setAttribute('data-mnb-ebook-subscription-preview-page', previewValue);
                docStyleMutated = true;
            }
            if (body.getAttribute('data-manabi-ebook-subscription-preview-page') !== previewValue) {
                body.setAttribute('data-manabi-ebook-subscription-preview-page', previewValue);
                docStyleMutated = true;
            }
            const canSkipSnapshotPeekHydration = Boolean(doc.getElementById?.('manabi-ebook-initial-paint-css'))
                && isSubscribed
                && (Number(doc.manabi_trackingMutationVersion ?? 0) || 0) === 0
                && (Number(doc.manabi_visibleTrackingPaintVersion ?? 0) || 0) === 0
                && body.dataset?.mnbTrackingEnabled !== 'false'
                && body.dataset?.mnbTrackingHighlightsEnabled !== 'false'
                && body.dataset?.mnbLearningStatusVisibility !== 'hidden'
                && body.dataset?.mnbJlptLevelsEnabled !== 'true'
                && !body.dataset?.mnbStatusFilter
                && body.dataset?.mnbShowKnown === 'false'
                && body.dataset?.mnbShowFamiliar === 'false';
            traceCanSkip = canSkipSnapshotPeekHydration;
            const targetNavHidden = Boolean(simulatedNavHidden);
            const saved = this.#snapshotPeekSavedState;
            const navHiddenUnchanged = saved.lastAppliedNavHidden === targetNavHidden;
            const localPaint = doc.defaultView?.manabi_applySnapshotNavigationPaint;
            const useLocalPaint = !allowDuringCovering && liveSlideJumpSeq === null
                && !saved.didModifyNavPaint && saved.liveNavHidden !== targetNavHidden
                && typeof localPaint === 'function';
            // Hydrate at the real visibility so retained words are still valid
            // when a speculative capture ends. Live jumps keep their final paint.
            body.__manabiNavigationHiddenDueToScroll = useLocalPaint ? saved.liveNavHidden : targetNavHidden;
            const refreshChapterPaint = () => {
                body.__manabiNavigationHiddenDueToScroll = targetNavHidden;
                saved.didModifyNavPaint = true;
                docStyleMutated = true;
                return doc.defaultView?.manabi_refreshEbookTrackingPaintNavigationState?.(
                    targetNavHidden, { source: 'snapshot-peek', suppressTransition: true }
                );
            };
            let refresh = !useLocalPaint && !navHiddenUnchanged ? refreshChapterPaint() : null;
            let peekVisible = null;
            const recordCoverage = !allowDuringCovering && liveSlideJumpSeq === null
                && typeof localPaint === 'function';
            const progressForPeek = this.articleReadingProgress;
            const hasAnyChapterReadProgress = Boolean(
                (Array.isArray(progressForPeek?.readSegmentIdentifiers) && progressForPeek.readSegmentIdentifiers.length > 0)
                || (Array.isArray(progressForPeek?.sentenceIdentifiersRead) && progressForPeek.sentenceIdentifiersRead.length > 0)
            );
            if (!canSkipSnapshotPeekHydration || recordCoverage || hasAnyChapterReadProgress) {
                // Bypass the live page's visiblePageSegmentSnapshot on every peek.
                peekVisible = this.#collectVisiblePageSegmentGeometry(doc, null, 'snapshot-peek', {
                    includeClientRects: false,
                    includeSegmentMetadata: !canSkipSnapshotPeekHydration,
                    useOrderedDocumentWindow: true,
                });
                if (!canSkipSnapshotPeekHydration && (peekVisible?.visibleSegments?.length ?? 0) > 0) {
                    hydrateVisibleTrackingStatusesForVisibleSegments(doc, peekVisible, 'snapshot-peek', {
                        synchronous: true,
                        adjacentSegmentCount: 0,
                        allowPartialTrackedWords: true,
                        retainHiddenEbookStatusClasses: true,
                    });
                    traceDidHydrate = true;
                    docStyleMutated = true;
                }
            }
            const coversPage = !allowDuringCovering && this.#snapshotWindowCoversPage(doc, peekVisible);
            if (useLocalPaint) {
                if (coversPage) {
                    saved.restorePagePaint = localPaint(peekVisible.visibleSegments, targetNavHidden);
                    if (saved.restorePagePaint) docStyleMutated = true;
                }
                if (!saved.restorePagePaint) refresh = refreshChapterPaint();
            }
            peekPageIsRead = hasAnyChapterReadProgress && this.#isPeekVisibleSegmentsMarkedRead(doc, peekVisible);
            if (peekPageIsRead && this.#recentPageMarkUndoOffer) {
                const identifiers = Array.from(this.#snapshotReadSubjects(doc, peekVisible), item => item.segmentIdentifier);
                const bootstrap = peekVisible?.segmentMetadataBootstrap;
                const offer = this.#pageUndoOfferForDocument(doc);
                if (matchesVisiblePageUndoOffer(
                    doc, this.articleReadingProgress, offer, identifiers,
                    bootstrap && !bootstrap.renderabilityOnly ? bootstrap : segmentMetadataBootstrap(doc)
                )) peekPageUndoSequence = offer.stateSnapshotSequence;
            }
            if (coversPage) {
                nativeSlideReadProofToken = this.#rememberNativeSlideSnapshotReadState(doc, peek.page, peekVisible);
            }
            let readMarkerMutated = false;
            if (document.body?.setAttribute) {
                const currentReadMarkerAttr = document.body.getAttribute?.('data-page-read-marker-read') === 'true';
                if (currentReadMarkerAttr !== peekPageIsRead) {
                    if (peekPageIsRead) {
                        this.#syncPageReadMarkerGeometry(doc);
                    }
                    document.documentElement?.classList?.add?.('mnb-snapshot-peek-no-transition');
                    document.body.setAttribute('data-page-read-marker-transition', 'instant');
                    document.body.setAttribute('data-page-read-marker-read', peekPageIsRead ? 'true' : 'false');
                    if (this.#snapshotPeekSavedState) {
                        this.#snapshotPeekSavedState.didModifyPageReadMarker = true;
                    }
                    navBarNeedsOuterFrameFlush = true;
                    readMarkerMutated = true;
                }
            }
            const navBar = this.#snapshotPeekSavedState?.navBar
                ?? this.navHUD?.navBar
                ?? document.getElementById?.('nav-bar')
                ?? null;
            const navBarNeedsClassSync = Boolean(navBar?.classList)
                && (navBar.classList.contains?.('nav-hidden-due-to-scroll') === true) !== targetNavHidden;
            navBarNeedsOuterFrameFlush = navBarNeedsOuterFrameFlush || navBarNeedsClassSync;
            if ((!navHiddenUnchanged || navBarNeedsClassSync) && navBar?.classList) {
                document.documentElement?.classList?.add?.('mnb-snapshot-peek-no-transition');
                navBar.classList.toggle?.('nav-hidden-due-to-scroll', targetNavHidden);
                const navPrimaryText = this.navHUD?.navPrimaryText
                    ?? document.getElementById?.('nav-primary-text')
                    ?? null;
                if (navPrimaryText?.dataset) {
                    navPrimaryText.dataset.labelVariant = targetNavHidden ? 'compact' : 'full';
                }
                if (this.#snapshotPeekSavedState) {
                    this.#snapshotPeekSavedState.didModifyNavBar = true;
                }
                if (navBarNeedsClassSync) {
                    void navBar.offsetHeight;
                }
            }
            if (readMarkerMutated && !navBarNeedsClassSync) {
                void document.body.offsetHeight;
            }
            if (this.#snapshotPeekSavedState) {
                saved.lastAppliedNavHidden = saved.restorePagePaint ? saved.liveNavHidden : targetNavHidden;
            }
            if (
                this.#snapshotPeekSavedTransitionSuppressed === null
                && typeof refresh?.previousTransitionSuppressed === 'boolean'
            ) {
                this.#snapshotPeekSavedTransitionSuppressed = refresh.previousTransitionSuppressed;
            }
            if (
                this.#snapshotPeekSavedState
                && this.#snapshotPeekSavedState.previousTransitionSuppressed === null
                && typeof this.#snapshotPeekSavedTransitionSuppressed === 'boolean'
            ) {
                this.#snapshotPeekSavedState.previousTransitionSuppressed = this.#snapshotPeekSavedTransitionSuppressed;
            }
            if (docStyleMutated) {
                void body.offsetHeight;
            }
        } catch (_error) {
            return { ok: false, reason: 'snapshotPaintFailed' };
        }
        const docWin = doc.defaultView;
        const waitForDocFrame = () => (
            typeof docWin?.requestAnimationFrame === 'function'
                ? new Promise((resolve) => {
                    let settled = false;
                    const done = () => {
                        if (settled) return;
                        settled = true;
                        resolve();
                    };
                    const timer = setTimeout(done, 50);
                    docWin.requestAnimationFrame(() => {
                        clearTimeout(timer);
                        done();
                    });
                })
                : Promise.resolve()
        );
        traceRafStartedAt = traceNowMs();
        // WebKit's afterScreenUpdates capture waits for the prepared DOM.
        // Live jumps have no following capture and still need the frame here.
        if (nativeCaptureAfterScreenUpdates !== true || liveSlideJumpSeq !== null) {
            await (
                (navBarNeedsOuterFrameFlush || allowDuringCovering) && docWin !== window
                    ? Promise.all([waitForDocFrame(), this.#waitForAnimationFrames(1)])
                    : waitForDocFrame()
            );
        }
        const tracePeekDoneAt = traceNowMs();
        if (
            this.#closed
            || this.#snapshotPeekGeneration !== generation
            || this.view?.renderer !== renderer
            || renderer.snapshotPeekActive !== true
        ) {
            return { ok: false, reason: 'aborted' };
        }
        if (peek.atTarget?.() === false) {
            return { ok: false, reason: 'positionChanged' };
        }
        return {
            ok: true,
            page: peek.page,
            totalPages: peek.totalPages,
            pageIsRead: peekPageIsRead,
            pageCanUnmark: peekPageUndoSequence > 0,
            pageUndoSequence: peekPageUndoSequence,
            nativeSlideReadProofToken,
            traceCanSkip,
            traceDidHydrate,
            traceNavSync: navBarNeedsOuterFrameFlush,
            traceDomMs: Math.round((traceRafStartedAt - tracePeekStartedAt) * 10) / 10,
            traceRafMs: Math.round((tracePeekDoneAt - traceRafStartedAt) * 10) / 10,
        };
    }
    peekSavedVisibleTrackingSegmentsForDocument(doc) {
        const saved = this.#snapshotPeekSavedState;
        if (!saved || saved.doc !== doc) return null;
        return saved.savedVisibleTrackingSegments ?? null;
    }
    #restoreSnapshotPeekDomState(saved, { refreshNavPaint = true, deferTransitionRestore = false } = {}) {
        if (typeof saved?.restorePagePaint === 'function') {
            if (deferTransitionRestore) {
                const finish = saved.restorePagePaint({ deferTransitionRestore: true });
                if (typeof finish === 'function') {
                    const prev = this.#snapshotPeekPendingPagePaintTransitionRestore;
                    this.#snapshotPeekPendingPagePaintTransitionRestore = prev
                        ? () => { try { prev(); } finally { finish(); } }
                        : finish;
                }
            } else {
                saved.restorePagePaint();
            }
        }
        const didModifyNavPaint = saved?.didModifyNavPaint === true;
        const didModifyNavBar = saved?.didModifyNavBar === true;
        if (saved?.body) {
            try {
                if (saved.subPreviewMnb === null) {
                    saved.body.removeAttribute('data-mnb-ebook-subscription-preview-page');
                } else {
                    saved.body.setAttribute('data-mnb-ebook-subscription-preview-page', saved.subPreviewMnb);
                }
                if (saved.subPreviewManabi === null) {
                    saved.body.removeAttribute('data-manabi-ebook-subscription-preview-page');
                } else {
                    saved.body.setAttribute('data-manabi-ebook-subscription-preview-page', saved.subPreviewManabi);
                }
                saved.body.__manabiNavigationHiddenDueToScroll = saved.previousBodyNavHidden;
                saved.body.__manabiPreviousNavigationHiddenDueToScroll = saved.previousBodyPrevNavHidden;
                const docWin = saved.doc?.defaultView;
                if (docWin) {
                    if (saved.savedVisibleTrackingSegments) {
                        docWin.__manabiVisibleTrackingStatusSegments = saved.savedVisibleTrackingSegments;
                    } else {
                        delete docWin.__manabiVisibleTrackingStatusSegments;
                    }
                    if (saved.savedVisibleTrackingVisualSegments) {
                        docWin.__manabiVisibleTrackingVisualStatusSegments = saved.savedVisibleTrackingVisualSegments;
                    } else {
                        delete docWin.__manabiVisibleTrackingVisualStatusSegments;
                    }
                    if (saved.savedVisibleJLPTLevelSegments) {
                        docWin.__manabiVisibleJLPTLevelSegments = saved.savedVisibleJLPTLevelSegments;
                    } else {
                        delete docWin.__manabiVisibleJLPTLevelSegments;
                    }
                }
                if (saved.doc) {
                    const currentModelVersion = Number(saved.doc.manabi_trackingModelVersion ?? 0) || 0;
                    if (currentModelVersion === saved.savedTrackingModelVersion) {
                        saved.doc.manabi_lastVisibleTrackingStatusHydrationSignature = saved.savedHydrationSignature;
                        saved.doc.__manabiLastVisibleStatusHydrationRequestSignature = saved.savedParentHydrationRequestSignature;
                    } else {
                        saved.doc.manabi_lastVisibleTrackingStatusHydrationSignature = null;
                        saved.doc.__manabiLastVisibleStatusHydrationRequestSignature = null;
                        if (this.#deferredNativeSlideStateReadyReason !== 'trackedWordsUpdated') {
                            this.#deferredTrackingStatusRefreshReason ??= 'tracking-model-advanced-during-peek';
                        }
                    }
                }
                if (refreshNavPaint && didModifyNavPaint) {
                    docWin?.manabi_refreshEbookTrackingPaintNavigationState?.(this.#liveNavigationHiddenState(), {
                        source: 'snapshot-peek-restore',
                        suppressTransition: true,
                    });
                }
            } catch (_error) {}
        }
        if (didModifyNavBar && saved?.navBar?.classList) {
            try {
                const targetNavBarHidden = typeof this.navHUD?.hideNavigationDueToScroll === 'boolean'
                    ? this.navHUD.hideNavigationDueToScroll
                    : Boolean(saved.savedNavBarHidden);
                saved.navBar.classList.toggle?.(
                    'nav-hidden-due-to-scroll',
                    targetNavBarHidden
                );
                this.navHUD?._applyLabelVariant?.();
            } catch (_error) {}
        }
        if (saved?.didModifyPageReadMarker === true && document.body) {
            try {
                if (saved.savedPageReadMarkerRead === 'true') {
                    this.#syncPageReadMarkerGeometry(saved.doc);
                }
                document.documentElement?.classList?.add?.('mnb-snapshot-peek-no-transition');
                document.body.setAttribute?.('data-page-read-marker-transition', 'instant');
                if (saved.savedPageReadMarkerRead === null) {
                    document.body.removeAttribute?.('data-page-read-marker-read');
                } else {
                    document.body.setAttribute?.('data-page-read-marker-read', saved.savedPageReadMarkerRead);
                }
                void document.body.offsetHeight;
                if (deferTransitionRestore) {
                    if (this.#snapshotPeekSavedReadMarkerTransition === undefined) {
                        this.#snapshotPeekSavedReadMarkerTransition = saved.savedPageReadMarkerTransition;
                    }
                } else if (saved.savedPageReadMarkerTransition === null) {
                    document.body.removeAttribute?.('data-page-read-marker-transition');
                } else {
                    document.body.setAttribute?.('data-page-read-marker-transition', saved.savedPageReadMarkerTransition);
                }
            } catch (_error) {}
        }
    }
    handleRendererSnapshotPeekEnd() {
        this.#flushReadAloudMarker();
        // When Reader itself ended the peek (`endSilentSnapshotPeek` or
        // `finalizePeekForCommittedTurn`), `#snapshotPeekSavedState` is already cleared.
        // Only clean up when the renderer terminated a peek externally (e.g. `#goTo`).
        if (this.#closed || !this.#snapshotPeekSavedState) return;
        ++this.#snapshotPeekGeneration;
        this.#snapshotPeekEndTailPending = false;
        const saved = this.#snapshotPeekSavedState;
        this.#snapshotPeekSavedState = null;
        const willRefreshInTransitionRestore = typeof this.#snapshotPeekSavedTransitionSuppressed === 'boolean';
        this.#restoreSnapshotPeekDomState(saved, {
            refreshNavPaint: !willRefreshInTransitionRestore,
        });
        this.#restorePendingPeekTransitionSuppression('snapshot-peek-aborted', saved?.doc ?? null);
        this.#flushDeferredSnapshotPeekWork();
    }
    async endSilentSnapshotPeek({ skipScrollRestore = false } = {}) {
        const generation = ++this.#snapshotPeekGeneration;
        const renderer = this.view?.renderer ?? null;
        renderer?.clearLiveSlideJumpTarget?.();
        const saved = this.#snapshotPeekSavedState;
        this.#snapshotPeekSavedState = null;
        this.#restoreSnapshotPeekDomState(saved, {
            refreshNavPaint: true,
            deferTransitionRestore: !skipScrollRestore,
        });
        renderer?.endSnapshotPeek?.({ keepSuppressedUntilCleared: !skipScrollRestore, skipScrollRestore });
        if (skipScrollRestore) {
            this.#restorePendingPeekTransitionSuppression('snapshot-peek-restore-flag', saved?.doc ?? null);
            this.#flushDeferredSnapshotPeekWork();
            return { ok: true };
        }
        // Keep tracking and read-marker transitions suppressed across the 2-rAF paint fence
        // on both the outer document and chapter iframe while the opaque native curtain is raised.
        this.#snapshotPeekEndTailPending = true;
        const docWin = saved?.doc?.defaultView ?? null;
        const waitForDocFrames = async (count) => {
            if (!docWin || docWin === window || typeof docWin.requestAnimationFrame !== 'function') return;
            for (let i = 0; i < count; i += 1) {
                await new Promise((resolve) => {
                    let settled = false;
                    const done = () => {
                        if (settled) return;
                        settled = true;
                        resolve();
                    };
                    const timer = setTimeout(done, 50);
                    docWin.requestAnimationFrame(() => {
                        clearTimeout(timer);
                        done();
                    });
                });
            }
        };
        try {
            await Promise.all([this.#waitForAnimationFrames(2), waitForDocFrames(2)]);
        } finally {
            if (this.#snapshotPeekGeneration === generation || this.#closed) {
                this.#snapshotPeekEndTailPending = false;
            }
        }
        if (this.#snapshotPeekGeneration === generation || this.#closed) {
            this.#restorePendingPeekTransitionSuppression('snapshot-peek-restore-flag', saved?.doc ?? null);
            renderer?.finishSnapshotPeekSuppression?.();
            this.#flushDeferredSnapshotPeekWork();
        }
        return { ok: true };
    }
    #flushDeferredSnapshotPeekWork() {
        if (this.#closed) return;
        if (this.#deferredPageTrackingSync && !this.view?.renderer?.snapshotPeekActive) {
            this.#deferredPageTrackingSync = false;
            this.#schedulePageTrackingSync('snapshot-peek-ended', null, 2);
        }
        if (this.#deferredPageProgress && !this.view?.renderer?.snapshotPeekActive) {
            const pending = this.#deferredPageProgress;
            this.#deferredPageProgress = null;
            if (pending.renderer === this.view?.renderer && pending.sequence === this.#relocateSequence) {
                this.#dispatchUpdateReadingProgressMessage(pending.message);
            }
        }
        if (!this.view?.renderer?.snapshotPeekActive && this.#bookPositionRefreshNeeded) {
            this.#refreshBookPositionObservation();
        }
        const deferredInvalidation = globalThis.__manabiDeferredEBookSlideInvalidation;
        if (deferredInvalidation) {
            globalThis.__manabiDeferredEBookSlideInvalidation = null;
            if (typeof deferredInvalidation.liveNavHidden === 'boolean') {
                globalThis.manabiInvalidateEBookSlideSnapshots?.(
                    deferredInvalidation.reason,
                    deferredInvalidation.reschedule,
                    { liveNavHidden: deferredInvalidation.liveNavHidden }
                );
            } else {
                globalThis.manabiInvalidateEBookSlideSnapshots?.(
                    deferredInvalidation.reason,
                    deferredInvalidation.reschedule
                );
            }
        }
        let didTriggerTrackingRefresh = false;
        const deferredTrackingRefreshReason = this.#deferredTrackingStatusRefreshReason;
        const deferredStateReadyReason = this.#deferredNativeSlideStateReadyReason;
        if (deferredStateReadyReason) {
            this.#deferredNativeSlideStateReadyReason = null;
        }
        if (deferredTrackingRefreshReason) {
            this.#deferredTrackingStatusRefreshReason = null;
            if (typeof globalThis.manabiRefreshVisibleTrackingStatuses === 'function') {
                didTriggerTrackingRefresh = true;
                void Promise.resolve(
                    globalThis.manabiRefreshVisibleTrackingStatuses(deferredTrackingRefreshReason)
                ).catch(() => {
                    if (deferredStateReadyReason && !this.#closed) {
                        this.#postNativeSlideStateReady(`deferred:${deferredStateReadyReason}`);
                    }
                });
            }
        }
        if (deferredStateReadyReason && !didTriggerTrackingRefresh) {
            this.#postNativeSlideStateReady(`deferred:${deferredStateReadyReason}`);
        }
        const deferredLookupRefreshReason = this.#deferredNativeLookupHitTargetRefreshReason;
        if (deferredLookupRefreshReason) {
            this.#deferredNativeLookupHitTargetRefreshReason = null;
            this.refreshNativeLookupHitTargets(`deferred:${deferredLookupRefreshReason}`);
        } else {
            this.#flushPendingNativeLookupHitTargetRefresh('snapshot-peek-ended');
        }
    }
    get pendingSlideHighlightID() { return this.#pendingSlideHighlights?.id }
    get pendingSlideHighlightTransition() {
        const pending = this.#pendingSlideHighlights;
        if (!pending) return null;
        return {
            id: pending.id,
            fromHidden: pending.fromHidden,
            toHidden: pending.toHidden,
        };
    }
    get pendingNativeChainedSourceNavHidden() {
        return this.#pendingNativeChainedSourceNavHidden;
    }
    set pendingNativeChainedSourceNavHidden(value) {
        this.#pendingNativeChainedSourceNavHidden = typeof value === 'boolean' ? value : null;
    }

    clearPendingSlideHighlights(doc = null, targetHidden = null, { suppressTransition = true } = {}) {
        const pending = this.#pendingSlideHighlights;
        if (!pending) return false;
        this.#pendingSlideHighlights = null;
        clearTimeout(pending.fallback);
        const targetDoc = doc ?? pending.doc ?? null;
        const resolvedHidden = typeof targetHidden === 'boolean'
            ? targetHidden
            : this.#liveNavigationHiddenState();
        targetDoc?.defaultView?.manabi_refreshEbookTrackingPaintNavigationState?.(resolvedHidden, {
            source: 'native-slide-clear-pending',
            suppressTransition,
            cancelTransitionStage: true,
        });
        return true;
    }

    async applySamePageNativeSlideNavigationVisibility(direction, { sourceNavHidden, renderer }) {
        if (this.#closed || renderer !== this.view?.renderer) return 'superseded';
        if (typeof this.navHUD?.hideNavigationDueToScroll !== 'boolean') {
            return 'unchanged';
        }
        const desiredHidden = direction > 0;
        const previousHidden = this.#liveNavigationHiddenState();
        if (previousHidden !== desiredHidden) {
            const logicalDirection = desiredHidden ? 'forward' : 'backward';
            recordPageTurnNavigationIntent(logicalDirection, 'native-slide.same-page');
            this.navHUD.setHideNavigationDueToScroll(desiredHidden, 'relocate.page-turn', {
                direction: logicalDirection,
                reportedDirection: logicalDirection,
                isRTL: this.navHUD.isRTL,
                reason: 'page',
            });
        }

        // A deferred card can differ from WebKit's page, and the HUD can veto a reveal.
        // Animate from the card the user saw to the visibility the HUD actually accepted.
        const fromHidden = typeof sourceNavHidden === 'boolean' ? sourceNavHidden : previousHidden;
        const toHidden = this.#liveNavigationHiddenState();
        const sequence = this.#relocateSequence;
        const doc = getPrimaryRendererContent(renderer)?.doc ?? null;
        if (!isDocumentLike(doc) || !doc.body) return 'unchanged';
        // Native release drops the slide ID before the chapter finishes its
        // animation frames. A following card can already show the destination.
        // Retire the older chapter paint even when the HUD target did not move.
        if (previousHidden === toHidden && fromHidden === toHidden && !this.#pendingSlideHighlights
            && !doc.defaultView?.manabi_hasPendingEbookTrackingNavigationTransition?.()) {
            return 'unchanged';
        }
        doc.body.__manabiPendingEbookNavigationTransition = null;
        doc.body.__manabiPreviousNavigationHiddenDueToScroll = toHidden;
        doc.body.__manabiNavigationHiddenDueToScroll = toHidden;
        const staged = this.stageNativeSlideHighlights(doc, fromHidden, toHidden);
        let previousTransitionSuppressed;
        if (!staged) {
            previousTransitionSuppressed = this.clearPendingSlideHighlights(doc, toHidden) ? false
                : doc.defaultView?.manabi_refreshEbookTrackingPaintNavigationState?.(toHidden, {
                    source: 'native-slide-same-page',
                    suppressTransition: true,
                    cancelTransitionStage: true,
                })?.previousTransitionSuppressed;
        }

        // The paginator has released its lock. A relocation or a newer paint stage
        // owns the page if it arrived while these frames were being drawn.
        const pending = this.#pendingSlideHighlights;
        await this.#waitForAnimationFrames(2);
        if (this.#closed) return 'superseded';
        const sameDocument = renderer === this.view?.renderer && doc === getPrimaryRendererContent(renderer)?.doc;
        const liveHidden = this.#liveNavigationHiddenState();
        if (sameDocument && !staged) {
            this.#restoreNativeSlideTransitionSuppression(doc, previousTransitionSuppressed, 'native-slide-same-page.restore-flag');
        }
        if (pending !== this.#pendingSlideHighlights) return 'superseded';
        if (!sameDocument || sequence !== this.#relocateSequence || toHidden !== liveHidden) {
            if (pending) this.clearPendingSlideHighlights(doc, liveHidden, { suppressTransition: false });
            return 'superseded';
        }
        return staged ? 'staged' : 'unchanged';
    }

    #restoreNativeSlideTransitionSuppression(doc, previous, source) {
        const renderer = this.view?.renderer;
        // Tracking can invalidate its geometry while the same document still
        // owns the paint flag. Only a new stage or document replaces that owner.
        if (this.#closed || typeof previous !== 'boolean' || !doc
            || doc !== getPrimaryRendererContent(renderer)?.doc
            || this.#pendingSlideHighlights?.doc === doc) return;
        if (renderer?.snapshotPeekActive === true) {
            // The peek sampled our temporary suppression. Pass it the original
            // baseline without changing any pixels while it is being captured.
            if (!previous) this.#snapshotPeekSavedTransitionSuppressed = false;
            return;
        }
        doc.defaultView?.manabi_refreshEbookTrackingPaintNavigationState?.(
            this.#liveNavigationHiddenState(), { source, suppressTransition: previous }
        );
    }

    // Native commit can overlap the spring. The incoming page must keep
    // the same paint as its snapshot until the cover actually comes off.
    stageNativeSlideHighlights(doc, fromHidden, toHidden) {
        if (!doc?.body || typeof fromHidden !== 'boolean' || fromHidden === toHidden) return false;
        const stage = doc.defaultView?.manabi_prepareEbookTrackingPaintNavigationTransition?.({
            fromHidden, toHidden, reason: 'native-slide',
        });
        if (!stage?.staged) return false;
        clearTimeout(this.#pendingSlideHighlights?.fallback);
        const id = ++this.#highlightSerial;
        const pending = { doc, id, token: stage.token, fromHidden, toHidden };
        this.#pendingSlideHighlights = pending;
        // A terminated native animation must not leave paint suppression latched.
        pending.fallback = setTimeout(() => this.revealNativeSlideHighlights(id), 1000);
        pending.fallback?.unref?.();
        return true;
    }

    revealNativeSlideHighlights(id, { animate = true } = {}) {
        const pending = this.#pendingSlideHighlights;
        if (!pending || pending.id !== id) return false;
        this.#pendingSlideHighlights = null;
        clearTimeout(pending.fallback);
        const { doc, token } = pending;
        if (this.#closed || !doc.body) return false;
        const result = doc.defaultView?.manabi_commitEbookTrackingPaintNavigationTransition?.(token, { animate });
        if (!result?.committed) return false;
        if (!animate) return true;
        // Keep speculative harvest off the live page throughout the fade.
        doc.body.__manabiNavigationTransitionUntilMs = performanceNowMs() + 380;
        clearTimeout(this.#navHiddenHarvestRescheduleTimer);
        this.#navHiddenHarvestRescheduleTimer = setTimeout(() => {
            this.#navHiddenHarvestRescheduleTimer = null;
            if (!this.#closed) this.#postNativeSlideStateReady('navHiddenTransitionSettled');
        }, 380);
        return true;
    }

    waitForPendingNativeSlideRelocatePaint(timeoutMs) {
        return this.#slidePaint.wait(timeoutMs);
    }
    async #waitForAnimationFrames(count = 1) {
        const frameCount = Math.max(0, Number(count) || 0);
        for (let index = 0; index < frameCount; index += 1) {
            await new Promise((resolve) => requestAnimationFrame(() => resolve()));
        }
    }
    async #settleInitialPaginatorLayout(reason = 'unknown', { force = false, forceRender = false } = {}) {
        if (this.#closed) {
            return { rendered: false, reason: 'reader-closed' };
        }
        if (MANABI_DISABLE_INITIAL_PAGINATOR_SETTLE) {
            return { rendered: false, reason: 'initial-paginator-settle-disabled' };
        }
        if (this.hasSettledInitialPaginatorLayout && !force) {
            return { rendered: false, reason: 'already-settled' };
        }
        const renderer = this.view?.renderer;
        if (!renderer || typeof renderer.renderIfContainerSizeChanged !== 'function') {
            return { rendered: false, reason: 'unavailable' };
        }
        try {
            applyStoredChromeInsets?.(`initial-paginator-settle.${reason}`);
            let result = await renderer.renderIfContainerSizeChanged(`initial-paginator-settle.${reason}`);
            if (this.#closed || this.view?.renderer !== renderer) {
                return { rendered: false, reason: 'reader-closed' };
            }
            if (forceRender && !result?.rendered && typeof renderer.render === 'function') {
                await renderer.render();
                result = { ...(result ?? {}), rendered: true, forcedRender: true };
            }
            this.hasSettledInitialPaginatorLayout = true;
            return result ?? { rendered: false, reason: 'unknown' };
        } catch (error) {
            console.error(error);
            this.hasSettledInitialPaginatorLayout = false;
            return { rendered: false, reason: 'error', message: error?.message ?? String(error) };
        }
    }
    #scheduleInitialPaginatorSettle(reason = 'unknown') {
        if (this.#closed) return;
        if (MANABI_DISABLE_INITIAL_PAGINATOR_SETTLE
            || this.hasSettledInitialPaginatorLayout
            || this.initialPaginatorSettleHandle) {
            return;
        }
        const renderer = this.view?.renderer;
        if (!renderer || typeof renderer.renderIfContainerSizeChanged !== 'function') {
            return;
        }
        this.initialPaginatorSettleHandle = requestAnimationFrame(async () => {
            this.initialPaginatorSettleHandle = null;
            if (this.#closed) return;
            await this.#settleInitialPaginatorLayout(reason);
        });
    }
    observeNativeNavigationIntent() {
        if (this.#closed || globalThis.reader !== this) return;
        const lifetime = this.#pageLifetime, generation = this.#lifecycleGeneration;
        const renderer = this.view?.renderer, runtime = this.bookReadingRuntime;
        const account = runtime?.state?.accountPresentation;
        const markGeneration = this.#markReadDiagnosticGeneration;
        const pending = this.#markAdvance.pending;
        const doc = this.#currentPageTrackingDocument();
        const frame = doc?.defaultView;
        let observe;
        try { observe = frame?.manabiObserveAutomaticScrollNavigation; } catch (_) {}
        // Frame lookup is caller code. Never let an old lookup revoke a new
        // Reader, account, document or page-Mark that it installed reentrantly.
        const ownsIntent = expectedPending => !this.#closed && globalThis.reader === this && this.#pageLifetime === lifetime
            && this.#lifecycleGeneration === generation && this.view?.renderer === renderer
            && this.bookReadingRuntime === runtime && runtime?.state?.accountPresentation === account
            && this.#markReadDiagnosticGeneration === markGeneration
            && this.#markAdvance.pending === expectedPending;
        if (!ownsIntent(pending) || this.#currentPageTrackingDocument() !== doc || !ownsIntent(pending)) return;
        this.#markAdvance.cancel(pending);
        // Optional timer disposal can also reenter. Preserve a successor Mark's
        // freshly captured receipt instead of revoking it through the old frame.
        if (!ownsIntent(null) || this.#currentPageTrackingDocument() !== doc || !ownsIntent(null)) return;
        try { if (typeof observe === 'function') Reflect.apply(observe, frame, []); } catch (_) {}
    }
    #advanceAfterMarkRead(owner) {
        if (!this.#isMarkReadOwnerCurrent(owner)
            || owner.diagnosticGeneration !== this.#markReadDiagnosticGeneration) return;
        if (owner.withdrawnAtRevision >= owner.minimumReadSnapshotSequence) return;
        const needsFeedback = this.#pageActionFeedback?.generation === owner.diagnosticGeneration;
        this.#markAdvance.start({
            schedule: setTimeout, clearTimer: clearTimeout,
            isCurrent: () => this.#isMarkReadOwnerCurrent(owner)
                && owner.diagnosticGeneration === this.#markReadDiagnosticGeneration
                && !this.#pageTurnInFlight
                && owner.navigationIsCurrent?.() === true
                && (!owner.bookEvent || this.bookReadingRuntime?.isEventCurrent(owner.bookEvent) === true),
            publication: () => this.#successfulBookReadPublication,
            coverage: publication => this.#isMarkReadOwnerCurrent(publication.owner)
                ? this.bookReadingRuntime.state.manualReadCoverage(
                    owner.minimumReadSnapshotSequence, publication.revision, owner.submittedVisibleStableSegmentIDs)
                : 'waiting',
            input: () => owner.renderer?.pendingSlideInput,
            sample: needsFeedback
                ? () => this.#ensureVisiblePageTrackingState('mark-read-advance', owner.document)
                : null,
            render: () => {
                this.#renderPageTrackingButtons('mark-read-advance');
                return this.lastRenderedPageTrackingSignature;
            },
            // WebKit runs frame callbacks before painting. Give the outgoing
            // page one paint with its read marker and Undo before the slide.
            waitForPaint: needsFeedback ? () => {
                // An early publication can already have started the marker's
                // fade. An unchanged read bit skips rendering, so finish that
                // fade here before taking the outgoing snapshot.
                document.body?.setAttribute?.('data-page-read-marker-transition', 'instant');
                return this.#waitForAnimationFrames(2);
            } : null,
            move: () => {
                // Settled metrics can change before relocate retires the
                // visible generation. Never advance from the next page.
                if (owner.pendingPage) {
                    const metrics = owner.renderer.settledSlideMetricsSnapshot;
                    if (owner.renderer.stagingDifferentSection || metrics?.index !== owner.pendingPage.index
                        || metrics.page !== owner.pendingPage.page) return;
                }
                return this.isRTL ? this.view?.goLeft?.() : this.view?.goRight?.();
            },
        });
    }
    #releaseSideNavChevronHoverSuppression(key) {
        const cleanup = this.#chevronHoverSuppressionCleanup[key];
        this.#chevronHoverSuppressionCleanup[key] = null;
        cleanup?.();
    }
    #resetSideNavChevronAnimation(icon, key) {
        if (this.#chevronFadeAnimationFrames[key] !== null) {
            cancelAnimationFrame(this.#chevronFadeAnimationFrames[key]);
            this.#chevronFadeAnimationFrames[key] = null;
        }
        this.#chevronFadeAnimationCleanup[key]?.();
        this.#chevronFadeAnimationCleanup[key] = null;
        this.#releaseSideNavChevronHoverSuppression(key);
        icon?.classList?.remove?.('chevron-swipe-fade');
        icon?.closest?.('.side-nav')?.classList?.remove?.('suppress-hover-chevron');
    }
    #showSideNavChevron(icon, key) {
        if (!icon) return;
        if (this.#chevronOpacityState[key] === 'visible'
            && icon.classList.contains('chevron-visible')
            && !icon.classList.contains('chevron-swipe-fade')
            && !icon.style.opacity
            && !icon.style.visibility) {
            return;
        }
        this.#resetSideNavChevronAnimation(icon, key);
        icon.style.removeProperty('opacity');
        icon.style.removeProperty('visibility');
        icon.classList.add('chevron-visible');
        this.#chevronOpacityState[key] = 'visible';
    }
    #hideSideNavChevron(icon, key) {
        if (!icon) return;
        if (this.#chevronOpacityState[key] === 'hidden'
            && !icon.classList.contains('chevron-visible')
            && !icon.classList.contains('chevron-swipe-fade')
            && !icon.style.opacity
            && !icon.style.visibility) {
            return;
        }
        this.#resetSideNavChevronAnimation(icon, key);
        icon.classList.remove('chevron-visible');
        icon.style.removeProperty('opacity');
        icon.style.removeProperty('visibility');
        this.#chevronOpacityState[key] = 'hidden';
    }
    #usesSlidePageTurns() {
        return this.view?.renderer?.getAttribute?.('page-turn') === 'slide';
    }
    #fadeSideNavChevronAfterFullOpacity(direction) {
        if (this.#usesSlidePageTurns()) {
            this.#resetSideNavChevrons();
            return;
        }
        const key = direction === 'left' ? 'l' : 'r';
        const icon = document.querySelector(`#btn-scroll-${direction} .icon`);
        if (!icon) {
            return;
        }
        const button = icon.closest?.('.side-nav') ?? null;
        let releaseHoverSuppression = null;
        const clearHoverSuppression = (event = null) => {
            if (event?.type === 'pointermove' && button) {
                const hoveredElement = Number.isFinite(event.clientX) && Number.isFinite(event.clientY)
                    ? document.elementFromPoint(event.clientX, event.clientY)
                    : null;
                const hoveredNavigation = hoveredElement?.closest?.('.side-nav, #nav-bar') ?? null;
                if (hoveredNavigation === button || hoveredNavigation?.id === 'nav-bar') {
                    return;
                }
            }
            releaseHoverSuppression?.();
        };
        this.#resetSideNavChevronAnimation(icon, key);
        button?.classList?.add?.('suppress-hover-chevron');
        icon.style.removeProperty('opacity');
        icon.style.removeProperty('visibility');
        icon.classList.add('chevron-visible');
        this.#chevronOpacityState[key] = 'visible';

        this.#chevronFadeAnimationFrames[key] = requestAnimationFrame(() => {
            this.#chevronFadeAnimationFrames[key] = null;
            if (!icon.isConnected) {
                return;
            }
            const finish = event => {
                if (event.target !== icon || event.animationName !== 'side-nav-chevron-swipe-fade') {
                    return;
                }
                icon.removeEventListener('animationend', finish);
                if (this.#chevronFadeAnimationCleanup[key] === cleanup) {
                    this.#chevronFadeAnimationCleanup[key] = null;
                }
                icon.classList.remove('chevron-swipe-fade');
                icon.classList.remove('chevron-visible');
                icon.style.removeProperty('opacity');
                icon.style.visibility = 'hidden';
                this.#chevronOpacityState[key] = 'hidden';
                if (button) {
                    let released = false;
                    const release = () => {
                        if (released) return;
                        released = true;
                        button.classList.remove('suppress-hover-chevron');
                        button.removeEventListener('pointerleave', clearHoverSuppression);
                        button.removeEventListener('mouseleave', clearHoverSuppression);
                        button.removeEventListener('blur', clearHoverSuppression);
                        document.removeEventListener('pointermove', clearHoverSuppression, true);
                        if (this.#chevronHoverSuppressionCleanup[key] === release) {
                            this.#chevronHoverSuppressionCleanup[key] = null;
                        }
                    };
                    releaseHoverSuppression = release;
                    this.#chevronHoverSuppressionCleanup[key] = release;
                    button.addEventListener('pointerleave', clearHoverSuppression);
                    button.addEventListener('mouseleave', clearHoverSuppression);
                    button.addEventListener('blur', clearHoverSuppression);
                    document.addEventListener('pointermove', clearHoverSuppression, true);
                }
            };
            const cleanup = () => icon.removeEventListener('animationend', finish);
            this.#chevronFadeAnimationCleanup[key] = cleanup;
            icon.addEventListener('animationend', finish);
            icon.classList.remove('chevron-visible');
            icon.classList.add('chevron-swipe-fade');
            this.#chevronOpacityState[key] = 'fading';
        });
    }
    #onMainDocumentTouchStart(event) {
        const clearSwipeState = () => {
            const shouldFlush = this.#mainDocumentSwipeState?.deferredEndcapStateReady === true;
            this.#mainDocumentSwipeState = null;
            if (shouldFlush && !this.#closed) {
                this.#postNativeSlideStateReady('book-endcap');
            }
        };
        if (window.manabiNativePageTurnOwnsDrag === true
            || this.#usesSlidePageTurns()) {
            clearSwipeState();
            return;
        }
        if (event.touches?.length !== 1) {
            clearSwipeState();
            return;
        }
        const touch = event.changedTouches?.[0];
        const target = event.target;
        if (!touch || !target || target.ownerDocument !== document) {
            clearSwipeState();
            return;
        }
        const isEndcapBackground = this.bookEndcap?.visible === true
            && target.closest?.('.manabi-book-endcap')
            && !target.closest?.('input, textarea, select, button, a, [role="button"], [contenteditable="true"]');
        const isExcludedTouchTarget = !isEndcapBackground && target.closest?.('#reader-stage, #side-bar, #page-tracking-container, #nav-hidden-overlay, .side-nav, input, textarea, select, button, a, [role="button"], [contenteditable="true"]');
        const isInteractiveNavTarget = target.closest?.('#progress-wrapper, #nav-primary-text, #nav-hidden-primary-text, #nav-bottom-row input, #nav-bottom-row button, .nav-relocate-button');
        if (isExcludedTouchTarget || isInteractiveNavTarget) {
            clearSwipeState();
            return;
        }
        this.#mainDocumentSwipeState = {
            startX: touch.screenX,
            startY: touch.screenY,
            startClientX: touch.clientX,
            startClientY: touch.clientY,
            startAtMs: Date.now(),
            triggered: false,
            chevronActive: false,
            startedOnEndcap: Boolean(isEndcapBackground),
            deferredEndcapStateReady: false,
        };
        // Margin touches do not reach the chapter's navigation listener.
        // Revoke both scheduled and still-committing Mark turns on contact.
        this.observeNativeNavigationIntent();
    }
    async #onMainDocumentTouchMove(event) {
        if (window.manabiNativePageTurnOwnsDrag === true
            || this.#usesSlidePageTurns()) {
            return;
        }
        const state = this.#mainDocumentSwipeState;
        if (!state || state.triggered) {
            return;
        }
        const touch = event.changedTouches?.[0];
        if (!touch) {
            return;
        }
        const dx = touch.screenX - state.startX;
        const dy = touch.screenY - state.startY;
        const minSwipe = 36;
        if (Math.abs(dx) <= Math.abs(dy) || Math.abs(dx) <= 8) {
            if (state.chevronActive) {
                this.view?.dispatchEvent?.(new CustomEvent('sideNavChevronOpacity', {
                    bubbles: true,
                    composed: true,
                    detail: { leftOpacity: '', rightOpacity: '', source: 'ebook-viewer', reason: 'mainDocumentSwipe.move-axis-or-min-dx' },
                }));
                state.chevronActive = false;
            }
            return;
        }
        event.preventDefault();
        const progress = Math.min(1, Math.abs(dx) / minSwipe);
        const swipedLeft = dx < 0;
        const logicalDirection = this.isRTL
            ? (swipedLeft ? 'backward' : 'forward')
            : (swipedLeft ? 'forward' : 'backward');
        const chevronSide = logicalDirection === 'forward'
            ? (this.isRTL ? 'left' : 'right')
            : (this.isRTL ? 'right' : 'left');
        this.view?.dispatchEvent?.(new CustomEvent('sideNavChevronOpacity', {
            bubbles: true,
            composed: true,
            detail: {
                leftOpacity: chevronSide === 'left' ? progress : 0,
                rightOpacity: chevronSide === 'right' ? progress : 0,
                source: 'ebook-viewer',
                reason: 'mainDocumentSwipe.progress',
                logicalDirection,
                chevronSide,
                swipedLeft,
                isRTL: this.isRTL,
            },
        }));
        state.chevronActive = progress > 0;
        if (Math.abs(dx) <= minSwipe) return;
        state.triggered = true;
        this.#fadeSideNavChevronAfterFullOpacity(chevronSide);
        await this.#runPageTurn({
            stage: 'pageTurn.mainDocumentSwipe',
            markInputSource: `pageTurn.mainDocumentSwipe.${logicalDirection}`,
            clearReadChromeReason: 'page-turn-swipe-intent',
            ignoreIfRendererNavigationInFlight: true,
            details: {
                dx,
                dy,
                progress,
                logicalDirection,
                chevronSide,
                swipedLeft,
                isRTL: this.isRTL,
            },
            move: async () => logicalDirection === 'forward'
                ? await this.view?.next?.(undefined, {
                    ignoreIfNavigationInFlight: true,
                })
                : await this.view?.prev?.(undefined, {
                    ignoreIfNavigationInFlight: true,
                }),
        });
    }
    #onMainDocumentTouchEnd(_event) {
        const state = this.#mainDocumentSwipeState;
        const shouldFlushDeferredEndcapStateReady = state?.deferredEndcapStateReady === true;
        if (window.manabiNativePageTurnOwnsDrag === true
            || this.#usesSlidePageTurns()) {
            this.#mainDocumentSwipeState = null;
            if (shouldFlushDeferredEndcapStateReady && !this.#closed) {
                this.#postNativeSlideStateReady('book-endcap');
            }
            return;
        }
        if (state?.chevronActive) {
            this.view?.dispatchEvent?.(new CustomEvent('sideNavChevronOpacity', {
                bubbles: true,
                composed: true,
                detail: { leftOpacity: '', rightOpacity: '', source: 'ebook-viewer', reason: 'mainDocumentSwipe.touchend' },
            }));
        }
        this.#mainDocumentSwipeState = null;
        if (shouldFlushDeferredEndcapStateReady && !this.#closed) {
            this.#postNativeSlideStateReady('book-endcap');
        }
    }
    async open(file, options = {}) {
        if (this.#closed) throw readerOpenSupersededError()
        this.#markAdvance.cancel();
        const lifecycleGeneration = ++this.#lifecycleGeneration
        this.#confirmedTurnAwaitingChapter = null;
        this.#markReadProducerReadiness?.close();
        this.#markReadProducerReadiness = null;
        this.#pendingNativeMarkReadStateRefresh = null;
        ++this.#markReadDiagnosticGeneration;
        this.#markReadBusyOwners.clear();
        this.#renderPageTrackingButtons('producer-observation-retired');
        const isCurrent = () => this.#isLifecycleCurrent(lifecycleGeneration)
        this.setLoadingIndicator(true, 'reader.open');
        installReaderPresentationState(options?.readerPresentationState ?? globalThis.__manabiReaderPresentationState, 'reader.open');

        this.hasCompletedLastPositionLoadAttempt = false
        this.hasLoadedLastPosition = false
        this.hasReachedLoadingDidDisplayBoundary = false
        this.#resetInitialDisplaySettledPromise();
        this.lastCFIPersistenceObservation = null;
        this.unstableCFIs.clear();
        this.#nativePackageSource = null
        this.#lastPublishedCurrentContentPageKey = null;
        this.nativeLookupPublishedFrameKey = null;
        this.nativeLookupPublishedBookReadingScopeKey = null;
        if (this.initialPaginatorSettleHandle) {
            cancelAnimationFrame(this.initialPaginatorSettleHandle);
            this.initialPaginatorSettleHandle = null;
        }
        this.hasSettledInitialPaginatorLayout = false;
        if (file?.kind === 'native') this.#nativePackageSource = file
        // Always defer TOC/nav parsing for native EPUBs so cold launch from
        // page 1 is never blocked by nav.xhtml / toc.ncx XML parsing.
        const deferNavigationParsing = file?.kind === 'native';
        const view = await getView(file, {
            isCurrent,
            deferNavigationParsing,
            nativeBootstrap: options?.nativeBootstrap ?? null,
            onViewCreated: candidate => {
                if (isCurrent()) this.view = candidate
            },
        })
        if (!isCurrent() || this.view !== view) {
            view.close?.()
            view.remove?.()
            throw readerOpenSupersededError()
        }
        this.bookReadingRuntime = installBookReadingRuntime({
            reader: this, view, document, window, documentStartedAtMs: readerDocumentStartedAtMs(),
            invalidateProjection: details => this.#invalidateBookReadProjection(details),
            applyProjection: (state, details) => this.#applyNativeBookReadProjection(state, details),
            onVisibility: (visible, pageTurnDirection) => {
                if (!visible && pageTurnDirection === 'backward') {
                    // The chapter location did not change, so there is no relocate
                    // to update the HUD or repaint the revealed chapter.
                    this.navHUD?.applyPageTurnNavigationVisibility(pageTurnDirection, {
                        source: 'book-endcap.backward',
                    });
                }
                this.#clearOptimisticMarkReadState('book-endcap');
                this.#renderPageTrackingButtons('book-endcap');
                void this.updateNavButtons();
                if (this.bookEndcap?.visible !== true
                    && this.#mainDocumentSwipeState?.startedOnEndcap === true
                    && this.#mainDocumentSwipeState?.triggered === true) {
                    this.#mainDocumentSwipeState.deferredEndcapStateReady = true;
                } else {
                    this.#postNativeSlideStateReady('book-endcap');
                }
            },
        });
        this.bookEndcap = this.bookReadingRuntime?.endcap ?? null;
        this.bookActionBridge = this.bookReadingRuntime?.bridge ?? null;
        this.#listen(window, 'manabi-article-producer-ready', () => {
            if (!isCurrent() || this.view !== view) return;
            const producerOwner = this.#captureProducerEvidence();
            if (!producerOwner) return;
            // Resample the actual shell; readiness reported before native frame
            // admission may have been discarded. This does not set a marker.
            globalThis.__manabiPostReaderDocStateEvent?.('producer-ready.current-state');
            if (this.bookReadingRuntime) {
                this.#bookPositionRefreshNeeded = true;
                // A replacement can also follow a peer lifetime transition.
                // Ask native for the current chapter pass before observing it.
                this.bookReadingRuntime.state.refresh();
                return;
            }
            // Session activation can retire the initial producer before its
            // first progress delivery. Observe the current location anew when
            // native publishes its replacement; never replay that old payload.
            // The normal restore, document, chapter and position guards apply.
            this.#postConfirmedPageTurnProgress(producerOwner);
        });
        this.#markReadProducerReadiness = observeReaderArticleProducerReadiness({
            target: window,
            isCurrent: () => isCurrent() && this.view === view && globalThis.reader === this,
            onChange: ready => {
                this.#renderPageTrackingButtons(ready ? 'producer-ready' : 'producer-unavailable');
                if (ready) this.#scheduleNativeMarkReadStateRefresh('producer-ready');
            },
        });
        this.#renderPageTrackingButtons('producer-observation-installed');
        const initialRestore = options?.initialRestore ?? null;
        globalThis.__manabiPostReaderDocStateEvent?.('reader.open.viewAssigned');
        // this.view.renderer.setAttribute('animated', true) // Flows top to bottom instead of like a book...
        if (typeof window.initialLayoutMode !== 'undefined') {
            this.view.renderer.setAttribute('flow', window.initialLayoutMode)
        }
        // Flow determines whether Slide is supported. Admit the preference
        // only after the renderer knows its initial layout mode.
        applyViewerPageTurnStyle(this.view, globalThis.__manabiEbookPageTurnStyle ?? 'slide');
        this.#listen(this.view.renderer, 'pageturnpreviewstart', () => {
            // Native hit rectangles describe the stationary committed sheet.
            // Retire them while it moves, then republish from the same sidecar
            // on cancellation or the newly committed sidecar on completion.
            this.#invalidateVisiblePageSegmentSnapshot('page-turn-swipe-intent');
        });
        this.#listen(this.view.renderer, 'pageturnpreviewend', () => {
            this.#flushReadAloudMarker();
            this.#lastSlidePreviewEndedAtMs = Date.now();
            globalThis.__manabiLastSlidePreviewEndedAtMs = this.#lastSlidePreviewEndedAtMs;
            if (this.#slideCoverSuppressedLoadingIndicator) {
                this.#slideCoverSuppressedLoadingIndicator = false;
                if (rendererNavigationInFlight(this.view?.renderer)) {
                    this.setLoadingIndicator(true, 'renderer.slideCoverReleasedWhileLoading');
                }
            }
            if (!rendererNavigationInFlight(this.view?.renderer)) {
                postNativeLookupPageTurnDisplayReady('slide-preview-ended');
            }
            this.#deferredNativeLookupHitTargetRefreshReason = null;
            this.refreshNativeLookupHitTargets('slide-preview-ended');
            if ((this.pageTrackingStates?.length ?? 0) === 0
                && !rendererNavigationInFlight(this.view?.renderer)) {
                this.#schedulePageTrackingSync('slide-preview-ended', null, 1);
            }
        });
        this.#listen(this.view.renderer, 'pageturnerror', e => {
            console.error('pageturnerror:', e.detail);
            manabiTimelineMark('pageTurn.slide.error', {
                message: e.detail?.message ?? String(e.detail ?? ''),
            });
            if (document.body?.classList?.contains?.('loading')
                && !rendererNavigationInFlight(this.view?.renderer)) {
                this.setLoadingIndicator(false, 'renderer.pageturnerror', { terminal: true });
            }
        });
        this.#installVisibleRendererGoToGuard();
        this.#listen(this.view.renderer, 'goTo', this.#onGoTo.bind(this))
        this.#listen(this.view.renderer, 'snapshotpeekend', this.handleRendererSnapshotPeekEnd.bind(this))
        this.#listen(this.view.renderer, 'goToFailed', e => {
            const detail = e?.detail ?? {};
            console.error('renderer.goToFailed:', detail.reason ?? detail.error);
            manabiTimelineMark('renderer.goToFailed', {
                index: detail.index ?? null,
                currentIndex: detail.currentIndex ?? null,
                willLoadNewIndex: detail.willLoadNewIndex === true,
                reason: detail.reason ?? null,
            });
            this.#slideCoverSuppressedLoadingIndicator = false;
            if (detail.reason !== 'rendererNavigationSuperseded') {
                this.setLoadingIndicator(false, 'renderer.goToFailed', { terminal: true });
            }
        })
        this.#listen(this.view.renderer, 'didDisplay', this.#onDidDisplay.bind(this))
        this.#listen(this.view, 'load', this.#onLoad.bind(this))
        this.#listen(this.view, 'pageturnpreviewload', ({ detail: { doc } }) => {
            this.#prepareDocumentLayout(doc, 'slide-preview', { skipWhitespaceNormalization: true });
        })
        this.#listen(this.view, 'document-committed', this.#onDocumentCommitted.bind(this))
        this.#listen(this.view, 'document-unload', this.#onDocumentUnload.bind(this))
        // Use the same receipt and scheduled-jump cancellation as the Go To
        // sheet. View still owns link cancellation and the document lifetime.
        view.navigateInternalLink = (href, documentIsCurrent) =>
            isCurrent() && this.view === view && this.goToHref(href, 'internal-link', documentIsCurrent)
        this.#listen(this.view, 'relocate', this.#onRelocate.bind(this))
        this.#listen(this.view, 'spreadchange', ({ detail }) => {
            if (detail !== this.view?.lastLocation || !Number.isFinite(detail?.fraction)) return;
            this.navHUD?.refreshSpreadProgress(detail);
            this.lastPercentValue = Math.round(detail.fraction * 100);
            this.#syncPercentJump();
        })

        const {
            book
        } = this.view
        this.bookDir = book.dir || 'ltr';
        this.isRTL = this.bookDir === 'rtl';
        document.body.dir = this.bookDir;
        document.body?.setAttribute?.('data-book-dir', this.bookDir);
        this.navHUD?.setIsRTL(this.isRTL);
        this.navHUD?.setPageTargets(book.pageList ?? []);
        this.view.renderer.setBookContentStyles?.(bookContentStylesPromise)
        this.#applyHideNavigationDueToScrollToBookContent(this.navHUD?.hideNavigationDueToScroll === true, 'reader.open');
        applyStoredChromeInsets('reader.open');
        //        this.view.renderer.next()

        $('#nav-bar').style.visibility = 'visible'
        this.buttons = {
            prev: document.getElementById('btn-prev-chapter'),
            next: document.getElementById('btn-next-chapter'),
        };
        // Hide all other nav buttons except spinners
        for (const btn of Object.values(this.buttons)) {
            btn && (btn.hidden = true);
        }

        // Flip chevron icons for RTL books
        if (this.isRTL) {
            const flipChevron = (btn, leftArrow) => {
                const path = btn.querySelector('path');
                if (path) {
                    path.setAttribute('d', leftArrow ?
                                      'M 15 6 L 9 12 L 15 18' // left chevron (◀)
                                      :
                                      'M 9 6 L 15 12 L 9 18'); // right chevron (▶)
                }
            };

            flipChevron(this.buttons.prev, false); // ▶
            flipChevron(this.buttons.next, true); // ◀

            // Swap label/icon order for chapter buttons in RTL
            // Ensure "Next Chapter" shows "< Next Chapter"
            const nextBtn = this.buttons.next;
            const nextLabel = nextBtn.querySelector('.button-label');
            const nextIcon = nextBtn.querySelector('svg');
            if (nextIcon && nextLabel && nextIcon !== nextLabel.previousSibling) {
                nextBtn.insertBefore(nextIcon, nextLabel);
            }

            // Ensure "Previous Chapter" shows "Previous Chapter >"
            const prevBtn = this.buttons.prev;
            const prevLabel = prevBtn.querySelector('.button-label');
            const prevIcon = prevBtn.querySelector('svg');
            if (prevIcon && prevLabel && prevLabel !== prevIcon.previousSibling) {
                prevBtn.insertBefore(prevLabel, prevIcon);
            }

            // Spinner placement logic for RTL
            // For prev: spinner after label (right side, where chevron is)
            // For next: spinner before label (left side, where chevron is)
            if (this.buttons.prev) {
                this.buttons.prev._spinnerAfterLabel = true;
            }
            if (this.buttons.next) {
                this.buttons.next._spinnerAfterLabel = false;
            }
        } else {
            // LTR: spinner replaces icon (before label for prev, after label for next)
            if (this.buttons.prev) {
                this.buttons.prev._spinnerAfterLabel = false;
            }
            if (this.buttons.next) {
                this.buttons.next._spinnerAfterLabel = false;
            }
        }
        Object.values(this.buttons).forEach(btn =>
                                            this.#listen(btn, 'click', this.#onNavButtonClick.bind(this))
                                            );
        // Side-nav scroll handlers
        bindSideNavPagination({
            document,
            env: globalThis,
            listen: (...args) => this.#listen(...args),
            isCompactNavigationSheetDisabled: isCompactNavigationSheetSidePaginationDisabled,
            usesSlidePageTurns: () => this.#usesSlidePageTurns(),
            isPageTurnPreviewActive: () => Boolean(this.view?.renderer?.pageTurnPreviewActive),
            fadeSideNavChevronAfterFullOpacity: (side) => this.#fadeSideNavChevronAfterFullOpacity(side),
            runPageTurn: (options) => this.#runPageTurn(options),
            goLeft: (options) => this.view.goLeft(options),
            goRight: (options) => this.view.goRight(options),
        });

        // Side-nav opacity wiring
        this.#listen(this.view, 'sideNavChevronOpacity', e => {
            if (this.#usesSlidePageTurns()) {
                this.#resetSideNavChevrons();
                return;
            }
            const l = document.querySelector('#btn-scroll-left .icon');
            const r = document.querySelector('#btn-scroll-right .icon');

            const applyChevronOpacity = (elem, value, key) => {
                if (!elem) {
                    return;
                }

                // Show chevron at full opacity
                if (Number(value) >= 1) {
                    this.#showSideNavChevron(elem, key);
                    return;
                }

                // Show chevron at partial opacity
                if (Number(value) > 0) {
                    const nextOpacity = String(Math.round(Number(value) * 100) / 100);
                    if (this.#chevronOpacityState[key] === nextOpacity
                        && elem.style.opacity === nextOpacity
                        && elem.style.visibility === 'visible'
                        && !elem.classList.contains('chevron-visible')
                        && !elem.classList.contains('chevron-swipe-fade')) {
                        return;
                    }
                    this.#resetSideNavChevronAnimation(elem, key);
                    elem.classList.remove('chevron-visible');
                    elem.style.opacity = nextOpacity;
                    elem.style.visibility = 'visible';
                    this.#chevronOpacityState[key] = nextOpacity;
                    return;
                }

                this.#hideSideNavChevron(elem, key);
            };

            if (e.detail.fadeOutAfterFullOpacity === true) {
                const chevronSide = e.detail.chevronSide === 'left' || e.detail.chevronSide === 'right'
                    ? e.detail.chevronSide
                    : (Number(e.detail.leftOpacity) > 0 ? 'left' : (Number(e.detail.rightOpacity) > 0 ? 'right' : null));
                if (chevronSide) {
                    this.#fadeSideNavChevronAfterFullOpacity(chevronSide);
                } else {
                    applyChevronOpacity(l, e.detail.leftOpacity, 'l');
                    applyChevronOpacity(r, e.detail.rightOpacity, 'r');
                }
                return;
            }

            applyChevronOpacity(l, e.detail.leftOpacity, 'l');
            applyChevronOpacity(r, e.detail.rightOpacity, 'r');
        });
        // Listen for resetSideNavChevrons custom event to reset chevrons
        this.#listen(document, 'resetSideNavChevrons', () => {
            this.#resetSideNavChevrons();
        });

        // Section ticks
        const sizes = book.sections.filter(s => s.linear !== 'no').map(s => s.size)
        const total = sizes.reduce((a, b) => a + b, 0)
        let sum = 0
        // Calculate all tick positions as fractions
        let ticks = [];
        for (const size of sizes.slice(0, -1)) {
            sum += size;
            ticks.push(sum / total);
        }
        if (sizes.length >= 50) {
            // Collapse ticks that are close to each other, never collapse more than those within that window.
            const THRESHOLD = 0.01;
            let collapsed = [];
            let group = [];
            for (let i = 0; i < ticks.length; ++i) {
                group.push(ticks[i]);
                // If next tick is far enough, close group
                if (i === ticks.length - 1 || Math.abs(ticks[i + 1] - ticks[i]) > THRESHOLD) {
                    // Collapse group if there's more than one tick in threshold
                    if (group.length > 1) {
                        // Pick the tick closest to the middle of the group
                        const avg = group.reduce((a, b) => a + b, 0) / group.length;
                        let closest = group[0];
                        let minDist = Math.abs(avg - closest);
                        for (const t of group) {
                            const dist = Math.abs(avg - t);
                            if (dist < minDist) {
                                minDist = dist;
                                closest = t;
                            }
                        }
                        collapsed.push(closest);
                    } else {
                        collapsed.push(group[0]);
                    }
                    group = [];
                }
            }
            ticks = collapsed;
        }
        // Render section ticks into the custom overlay container used by the January toolbar.
        const tickContainer = document.getElementById('progress-ticks');
        if (tickContainer) {
            tickContainer.innerHTML = '';
            for (const tick of ticks) {
                if (!Number.isFinite(tick)) continue;
                const pos = Math.max(0, Math.min(1, tick)) * 100;
                const mark = document.createElement('div');
                mark.className = 'tick';
                mark.style[this.isRTL ? 'right' : 'left'] = `${pos}%`;
                tickContainer.append(mark);
            }
        }

        // Percent jump input/button wiring
        const percentInput = $('#percent-jump-input');
        const percentButton = $('#percent-jump-button');
        this.#syncPercentJump();
        this.#listen(percentInput, 'input', () => {
            this.#percentJumpDraft = { value: percentInput.valueAsNumber };
            this.#syncPercentJump();
        });

        this.#listen(percentButton, 'click', async () => {
            const draft = this.#percentJumpDraft;
            if (this.#closed || !draft || percentButton.disabled || this.#percentJumpPending) return;
            this.#percentJumpPending = true;
            percentButton.disabled = true;
            try {
                const accepted = await this.goToPercent(draft.value, 'sidebar-percent-jump-button');
                // Keep refused requests retryable and never discard a newer edit.
                if (accepted && this.#percentJumpDraft === draft) this.#percentJumpDraft = null;
            } catch (error) {
                console.error(error);
            } finally {
                this.#percentJumpPending = false;
                if (!this.#closed) this.#syncPercentJump();
            }
        });

        this.#listen(document, 'keydown', this.#handleKeydown.bind(this))

        let pendingMainDocumentBlankNavigationTouch = null;
        let lastPostedMainDocumentBlankTouchTap = null;
        const shouldSuppressMainDocumentSyntheticMouseBlankTap = (event) => {
            if (event.type !== 'mousedown') {
                return false;
            }
            if (event.sourceCapabilities?.firesTouchEvents === true) {
                return true;
            }
            const lastTouchTap = lastPostedMainDocumentBlankTouchTap;
            lastPostedMainDocumentBlankTouchTap = null;
            if (!lastTouchTap) {
                return false;
            }
            const point = manabiEventScreenPoint(event);
            if (!point || point.x === null || point.y === null) {
                return true;
            }
            const dx = point.x - lastTouchTap.x;
            const dy = point.y - lastTouchTap.y;
            return (dx * dx + dy * dy) <= (manabiSyntheticTouchMouseDistanceThreshold * manabiSyntheticTouchMouseDistanceThreshold);
        };
        const postNoElementNavigationTouchStart = (event, source, touchstartAtMs = Date.now()) => {
            if (this.view?.renderer?.pageTurnPreviewActive === true
                || (Date.now() - this.#lastSlidePreviewEndedAtMs) < 350) {
                return;
            }
            if (shouldSuppressMainDocumentSyntheticMouseBlankTap(event)) {
                return;
            }
            const ebookNavigationHidden =
                globalThis.reader?.navHUD?.hideNavigationDueToScroll === true
                || document?.body?.__manabiNavigationHiddenDueToScroll === true
                || document?.body?.classList?.contains?.('nav-hidden-due-to-scroll') === true;
            if (event.type === 'touchend') {
                const point = manabiEventScreenPoint(event);
                lastPostedMainDocumentBlankTouchTap = point && point.x !== null && point.y !== null
                    ? {
                        x: point.x,
                        y: point.y,
                    }
                    : null;
            }
            postViewerTouchStart({
                touchedEntryWithElementId: null,
                wasAlreadySelected: false,
                touchstartAtMs,
                touchstartEventType: event.type,
                ebookNavigationHidden,
                source,
            });
        };
        const clearPendingMainDocumentBlankNavigationTouch = () => {
            pendingMainDocumentBlankNavigationTouch = null;
        };
        const touchPointForNavigationGesture = event => event.changedTouches?.[0] ?? event.touches?.[0] ?? event;
        const movedPastBlankNavigationTapThreshold = (event, pending) => {
            const point = touchPointForNavigationGesture(event);
            const dx = (point?.screenX ?? point?.clientX ?? pending.startX) - pending.startX;
            const dy = (point?.screenY ?? point?.clientY ?? pending.startY) - pending.startY;
            return (dx * dx + dy * dy) > (manabiBlankNavigationMoveThreshold * manabiBlankNavigationMoveThreshold);
        };
        const processTouchStart = function(event) {
            // Ignore touches inside foliate-js viewer iframe
            const target = event.target;
            if (target && target.ownerDocument !== document) {
                return
            }
            const excludedTarget = target?.closest?.('#side-bar, #page-tracking-container, #nav-bar, #nav-hidden-overlay, .side-nav, input, textarea, select, [contenteditable="true"]');
            if (excludedTarget) {
                clearPendingMainDocumentBlankNavigationTouch();
                return
            }

            if (event.type === 'touchstart') {
                const point = touchPointForNavigationGesture(event);
                pendingMainDocumentBlankNavigationTouch = point
                    ? {
                        startX: point.screenX ?? point.clientX,
                        startY: point.screenY ?? point.clientY,
                        startAtMs: Date.now(),
                    }
                    : null;
                return;
            }
            postNoElementNavigationTouchStart(event, 'main-document.blank')
        }
        const processMainDocumentBlankNavigationTouchMove = function(event) {
            const pending = pendingMainDocumentBlankNavigationTouch;
            if (!pending) {
                return;
            }
            if (movedPastBlankNavigationTapThreshold(event, pending)) {
                clearPendingMainDocumentBlankNavigationTouch();
            }
        }
        const processMainDocumentBlankNavigationTouchEnd = function(event) {
            const pending = pendingMainDocumentBlankNavigationTouch;
            clearPendingMainDocumentBlankNavigationTouch();
            if (!pending || event.type === 'touchcancel') {
                return;
            }
            if (movedPastBlankNavigationTapThreshold(event, pending)) {
                return;
            }
            postNoElementNavigationTouchStart(event, 'main-document.blank', pending.startAtMs)
        }
        let pendingChromeBlankNavigationTouch = null;
        const clearPendingChromeBlankNavigationTouch = () => {
            pendingChromeBlankNavigationTouch = null;
        };
        const beginChromeBlankNavigationTouch = function(event, source) {
            if (event.type === 'touchstart') {
                const point = touchPointForNavigationGesture(event);
                pendingChromeBlankNavigationTouch = point
                    ? {
                        startX: point.screenX ?? point.clientX,
                        startY: point.screenY ?? point.clientY,
                        startAtMs: Date.now(),
                        source,
                    }
                    : null;
                return;
            }
            postNoElementNavigationTouchStart(event, `${source}.mouse`);
        };
        const processChromeBlankNavigationTouchMove = function(event) {
            const pending = pendingChromeBlankNavigationTouch;
            if (!pending) {
                return;
            }
            if (movedPastBlankNavigationTapThreshold(event, pending)) {
                clearPendingChromeBlankNavigationTouch();
            }
        };
        const processChromeBlankNavigationTouchEnd = function(event) {
            const pending = pendingChromeBlankNavigationTouch;
            clearPendingChromeBlankNavigationTouch();
            if (!pending || event.type === 'touchcancel') {
                return;
            }
            if (movedPastBlankNavigationTapThreshold(event, pending)) {
                return;
            }
            postNoElementNavigationTouchStart(event, pending.source, pending.startAtMs);
        };
        const processNavChromeTouchStart = function(event) {
            const target = event.target;
            if (target && target.ownerDocument !== document) {
                return;
            }
            const navBar = target?.closest?.('#nav-bar');
            if (!navBar) {
                return;
            }
            const interactiveTarget = target?.closest?.('a, button, input, textarea, select, [role="button"], [contenteditable="true"], #progress-wrapper');
            if (interactiveTarget) {
                clearPendingChromeBlankNavigationTouch();
                return;
            }
            beginChromeBlankNavigationTouch(event, 'nav-bar.chrome');
        }
        const processPageTrackingChromeTouchStart = function(event) {
            const target = event.target;
            if (target && target.ownerDocument !== document) {
                return;
            }
            const pageTrackingContainer = target?.closest?.('#page-tracking-container');
            if (!pageTrackingContainer) {
                return;
            }
            const pageReadButton = target?.closest?.('.page-read-button');
            if (pageReadButton) {
                clearPendingChromeBlankNavigationTouch();
                return;
            }
            beginChromeBlankNavigationTouch(event, 'page-tracking.chrome');
        }
        this.#listen(document, 'touchstart', processNavChromeTouchStart, {
            passive: true
        })
        this.#listen(document, 'mousedown', processNavChromeTouchStart, {
            passive: true
        })
        this.#listen(document, 'touchstart', processPageTrackingChromeTouchStart, {
            passive: true
        })
        this.#listen(document, 'mousedown', processPageTrackingChromeTouchStart, {
            passive: true
        })
        this.#listen(document, 'touchmove', processChromeBlankNavigationTouchMove, {
            passive: true
        })
        this.#listen(document, 'touchend', processChromeBlankNavigationTouchEnd, {
            passive: true
        })
        this.#listen(document, 'touchcancel', processChromeBlankNavigationTouchEnd, {
            passive: true
        })
        this.#listen(document, 'touchstart', processTouchStart, {
            passive: true
        })
        this.#listen(document, 'touchmove', processMainDocumentBlankNavigationTouchMove, {
            passive: true
        })
        this.#listen(document, 'touchend', processMainDocumentBlankNavigationTouchEnd, {
            passive: true
        })
        this.#listen(document, 'touchcancel', processMainDocumentBlankNavigationTouchEnd, {
            passive: true
        })
        this.#listen(document, 'mousedown', processTouchStart, {
            passive: true
        })
        this.#listen(document, 'touchstart', this.#onMainDocumentTouchStart.bind(this), {
            passive: true,
        });
        this.#listen(document, 'touchmove', this.#onMainDocumentTouchMove.bind(this), {
            passive: false,
        });
        this.#listen(document, 'touchend', this.#onMainDocumentTouchEnd.bind(this), {
            passive: true,
        });
        this.#listen(document, 'touchcancel', this.#onMainDocumentTouchEnd.bind(this), {
            passive: true,
        });


        const title = book.metadata?.title ?? 'Untitled Book'
        document.title = title
        $('#side-bar-title').innerText = title
        this.navHUD?.setBookTitle?.(title)
        const author = book.metadata?.author
        let authorText = typeof author === 'string' ? author :
        author
        ?.map(author => typeof author === 'string' ? author : author.name)
        ?.join(', ') ??
        ''
        $('#side-bar-author').innerText = authorText
        window.webkit.messageHandlers.pageMetadataUpdated.postMessage({
            'title': title,
            'author': authorText,
            'url': window.top.location.href
        })
        this.#bookForSidebarCover = book
        this.#sidebarCoverLoadPromise = null
        if (this.#sidebarCoverObjectURL) {
            URL.revokeObjectURL(this.#sidebarCoverObjectURL)
            this.#sidebarCoverObjectURL = null
        }
        $('#side-bar-cover')?.removeAttribute?.('src')

        applyStoredChromeInsets('reader.open.beforeInitialDisplay');
        const perf = globalThis.__manabiLoadEBookPerf;
        const tDisplay = perf ? performance.now() : 0;
        await this.#displayInitialSection('reader.open', initialRestore);
        if (perf) perf.displayMs = Math.round(performance.now() - tDisplay);
        if (!isCurrent()) throw readerOpenSupersededError()
        this.#schedulePostInitialOpenWork(book, lifecycleGeneration);
    }

    #schedulePostInitialOpenWork(book, lifecycleGeneration) {
        clearTimeout(this.#postInitialOpenWorkHandle)
        const run = () => {
            if (this.#pendingPostInitialOpenWork !== run) return
            this.#pendingPostInitialOpenWork = null
            clearTimeout(this.#postInitialOpenWorkHandle)
            this.#postInitialOpenWorkHandle = null
            if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
            void this.#runPostInitialOpenWork(book, lifecycleGeneration).catch((error) => {
                if (error?.code !== 'reader-open-superseded') console.error(error);
            });
        };
        this.#pendingPostInitialOpenWork = run;
        if (this.hasReachedLoadingDidDisplayBoundary) {
            this.#postInitialOpenWorkHandle = setTimeout(run, 0);
            return;
        }
        // Wait for `didDisplay` to clear loading before parsing nav/TOC so it
        // never competes with initial iframe load or `paginator.js render()`.
        this.#postInitialOpenWorkHandle = setTimeout(run, 2500);
    }

    #flushPendingPostInitialOpenWork() {
        const run = this.#pendingPostInitialOpenWork;
        if (!run) return;
        clearTimeout(this.#postInitialOpenWorkHandle);
        this.#postInitialOpenWorkHandle = setTimeout(run, 0);
    }

    async #runPostInitialOpenWork(book, lifecycleGeneration) {
        if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
        if (book.ensureNavigationLoaded) {
            await book.ensureNavigationLoaded()
            if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
            this.view?.refreshNavigationProgress?.()
            this.navHUD?.setPageTargets(book.pageList ?? [])
            if (this.view?.lastLocation) {
                this.navHUD?.refreshSpreadProgress?.(this.view.lastLocation)
                this.navHUD?._postNativeOverlayState?.('navigation-loaded')
            }
            this.#syncSidebarChapter(true)
        }
        const toc = book.toc
        if (toc && !this.#tocView) {
            const { createTOCView } = await import('./ui/tree.js')
            if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
            if (!this.#tocView) {
                this.#tocView = createTOCView(toc, async (href) => {
                    if (!this.#isLifecycleCurrent(lifecycleGeneration)) return;
                    await this.goToHref(href, 'toc').catch(e => console.error(e))
                    if (!this.#isLifecycleCurrent(lifecycleGeneration)) return;
                    this.closeSideBar()
                }, (href, action) => {
                    if (!this.#isLifecycleCurrent(lifecycleGeneration)) return;
                    const resolvedLocation = this.#resolveTOCLocation(href);
                    const isOnEndcap = this.bookEndcap?.visible === true;
                    const currentLocation = this.bookReadingRuntime?.state?.context?.sectionLocation ?? null;
                    // Post synchronously inside the click turn so the isolated-world
                    // WebViewTrustedUserAction admission is consumed before any async
                    // chapter navigation can expire its 1.5s lifetime.
                    window.webkit?.messageHandlers?.ebookTOCChapterAction?.postMessage?.({
                        action,
                        href,
                        sectionLocation: resolvedLocation ?? null,
                        topWindowURL: window.location.href,
                        documentStartedAtMs: readerDocumentStartedAtMs(),
                    });
                    this.closeSideBar();
                    if (isOnEndcap || (resolvedLocation && resolvedLocation !== currentLocation)) {
                        this.goToHref(href, 'toc-chapter-action').catch(e => console.error(e));
                    }
                })
                $('#toc-view').append(this.#tocView.element)
                this.#syncTOCReadStatuses()
                this.#syncSidebarChapter(true)
            }
        }

        // load and show highlights embedded in the file by Calibre
        let bookmarks;
        try {
            bookmarks = await book.getCalibreBookmarks?.()
        } catch {
            return;
        }
        if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
        if (bookmarks) {
            const {
                fromCalibreHighlight
            } = await import('./epubcfi.js')
            if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
            for (const obj of bookmarks) {
                if (obj.type === 'highlight') {
                    const value = fromCalibreHighlight(obj)
                    const color = obj.style.which
                    const note = obj.notes
                    const annotation = {
                        value,
                        color,
                        note
                    }
                    const list = this.annotations.get(obj.spine_index)
                    if (list) list.push(annotation)
                        else this.annotations.set(obj.spine_index, [annotation])
                            this.annotationsByValue.set(value, annotation)
                            }
            }
            this.#listen(this.view, 'create-overlay', e => {
                const {
                    index
                } = e.detail
                const list = this.annotations.get(index)
                if (list)
                    for (const annotation of list)
                        this.view.addAnnotation(annotation)
                        })
            this.#listen(this.view, 'draw-annotation', e => {
                const {
                    draw,
                    annotation
                } = e.detail
                const {
                    color
                } = annotation
                draw(Overlayer.highlight, {
                    color
                })
                        })
            this.#listen(this.view, 'show-annotation', e => {
                const annotation = this.annotationsByValue.get(e.detail.value)
                if (annotation?.note) alert(annotation.note)
                    })
        }
    }

    async #displayInitialSection(reason = 'reader.open', initialRestore = null) {
        const lifecycleGeneration = this.#lifecycleGeneration;
        const initialDisplayGeneration = ++this.#initialDisplayGeneration;
        const isCurrentInitialDisplay = () => this.#isLifecycleCurrent(lifecycleGeneration)
            && this.#initialDisplayGeneration === initialDisplayGeneration;
        if (!isCurrentInitialDisplay()) return false;
        const initialRestoreRequestID = typeof initialRestore?.requestID === 'string' && initialRestore.requestID.length > 0
            ? initialRestore.requestID
            : null;
        const requestedLocatorFromBridge = typeof initialRestore?.requestedLocator === 'string'
            ? initialRestore.requestedLocator
            : null;
        const initialLocator = resolveBookRestoreLocator(this.view, initialRestore);
        const initialRestoreFraction = initialLocator.fraction;
        const hasInitialRestoreFraction = initialRestoreFraction != null && initialRestoreFraction >= 0;
        const syntheticInitialRestore = initialLocator.synthetic;
        const spineOnlyInitialRestoreSectionIndex = initialLocator.spineSectionIndex;
        const hasSpineOnlyInitialRestore = Number.isInteger(spineOnlyInitialRestoreSectionIndex);
        const initialRestoreCFI = initialLocator.cfi;
        const hasInitialRestoreCFI = initialRestoreCFI.length > 0;
        let initialRestoreUsesFraction = initialLocator.usesFraction;
        let restoreLocatorKind = initialLocator.kind;
        const publishInitialRestoreResult = (terminalState, details = {}) => {
            if (!isCurrentInitialDisplay()) return null;
            const location = details.location ?? this.view?.lastLocation ?? null;
            return manabiPublishInitialRestoreResult(manabiCreateInitialRestoreResult({
                requestID: initialRestoreRequestID,
                terminalState,
                requestedLocator: requestedLocatorFromBridge ?? initialLocator.kind,
                resolvedLocator: restoreLocatorKind,
                requestedFraction: hasInitialRestoreFraction ? initialRestoreFraction : null,
                requestedCFI: initialRestore?.cfi,
                location,
                navigationOk: details.navigationOk ?? null,
                error: details.error ?? null,
                reason,
                startedAt: details.startedAt ?? null,
                restorePrecision: details.restorePrecision ?? null,
                restoreDegraded: details.restoreDegraded ?? null,
                fractionTolerance: details.fractionTolerance ?? null,
            }));
        };
        if (!this.view?.renderer || this.initialDisplaySettled) {
            globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.return', {
                reason,
                path: !this.view?.renderer ? 'missing-renderer' : 'already-settled',
                hasRenderer: !!this.view?.renderer,
                initialDisplaySettled: this.initialDisplaySettled === true,
                hasInitialRestore: !!initialRestore,
            });
            if (initialRestore) {
                publishInitialRestoreResult(!this.view?.renderer ? 'failed' : 'skipped', {
                    error: !this.view?.renderer ? 'missing-renderer' : 'already-settled',
                    startedAt: performanceNowMs(),
                });
            }
            return true;
        }
        const startedAt = performanceNowMs();
        const hasInitialRestoreTarget = !!syntheticInitialRestore
            || hasSpineOnlyInitialRestore
            || hasInitialRestoreCFI
            || hasInitialRestoreFraction;
        const runInitialDisplayNavigation = async (intent, operation) => {
            if (!isCurrentInitialDisplay()) {
                return {
                    ok: false,
                    superseded: true,
                };
            }
            const navigationIntent = beginNavigationIntent(intent);
            try {
                const operationResult = operation();
                const operationPromise = Promise.resolve(operationResult);
                const displaySettledPromise = this.initialDisplaySettledPromise
                    ? this.initialDisplaySettledPromise.then((settled) => ({
                        settledBy: 'display',
                        result: settled,
                    }))
                    : null;
                operationPromise
                    .then((result) => {
                        if (!isCurrentInitialDisplay()) return result;
                        this.initialDisplayNavigationPending = false;
                        this.#settleInitialDisplayFromVisibleContent(`${reason}.initialDisplay.operationComplete`);
                        return {
                            settledBy: 'operation',
                            result,
                        };
                    })
                    .catch((error) => {
                        if (!isCurrentInitialDisplay()) return;
                        this.initialDisplayNavigationPending = false;
                        globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.navigation.asyncError', {
                            reason,
                            restoreLocatorKind,
                            source: intent?.source ?? null,
                            target: intent?.target ?? null,
                            error: error?.message || String(error),
                        });
                    });
                const restoreIntentWhenSettled = displaySettledPromise
                    ? Promise.race([
                        operationPromise.catch(() => null),
                        displaySettledPromise.catch(() => null),
                    ])
                    : operationPromise.catch(() => null);
                Promise.resolve(restoreIntentWhenSettled).finally(() => {
                    navigationIntent.release();
                });
                if (operationResult && typeof operationResult.then !== 'function') {
                    if (!isCurrentInitialDisplay()) {
                        navigationIntent.release();
                        return {
                            ok: false,
                            superseded: true,
                        };
                    }
                    this.initialDisplayNavigationPending = false;
                    this.#settleInitialDisplayFromVisibleContent(`${reason}.initialDisplay.operationComplete`);
                } else {
                    this.initialDisplayNavigationPending = true;
                }
                return {
                    ok: true,
                    result: operationResult,
                    pending: operationResult && typeof operationResult.then === 'function',
                };
            } catch (error) {
                navigationIntent.release();
                if (!isCurrentInitialDisplay()) {
                    return {
                        ok: false,
                        superseded: true,
                    };
                }
                globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.navigation.error', {
                    reason,
                    restoreLocatorKind,
                    source: intent?.source ?? null,
                    target: intent?.target ?? null,
                    error: error?.message || String(error),
                    requestedFraction: hasInitialRestoreFraction ? safeRound(initialRestoreFraction, 6) : null,
                });
                return {
                    ok: false,
                    error,
                };
            }
        };
        globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.start', {
            reason,
            restoreLocatorKind,
            hasInitialRestore: !!initialRestore,
            initialCFILength: typeof initialRestore?.cfi === 'string' ? initialRestore.cfi.length : 0,
            initialCFIPrefix: hasInitialRestoreCFI ? initialRestoreCFI.slice(0, 24) : null,
            requestedFraction: hasInitialRestoreFraction ? safeRound(initialRestoreFraction, 6) : null,
            syntheticSectionIndex: syntheticInitialRestore?.sectionIndex ?? null,
            syntheticLocalPage: syntheticInitialRestore?.localSectionIndex ?? null,
            spineSectionIndex: spineOnlyInitialRestoreSectionIndex ?? null,
            rawFractionType: typeof initialRestore?.fractionalCompletion,
            rawFractionValue: initialRestore?.fractionalCompletion ?? null,
            initialDisplaySettled: this.initialDisplaySettled === true,
            hasLoadedLastPosition: this.hasLoadedLastPosition === true,
        });
        try {
            let intent;
            let operation;
            if (syntheticInitialRestore) {
                intent = {
                    source: `${reason}.initialRestore`,
                    target: 'renderer.goTo',
                    sectionIndex: syntheticInitialRestore.sectionIndex,
                    localPage: syntheticInitialRestore.localSectionIndex,
                    rendererTotal: syntheticInitialRestore.rendererTotal,
                };
                operation = () => this.view.renderer.goTo?.({
                    index: syntheticInitialRestore.sectionIndex,
                    localPage: syntheticInitialRestore.localSectionIndex,
                });
            } else if (hasSpineOnlyInitialRestore) {
                if (initialRestoreUsesFraction) {
                    intent = {
                        source: `${reason}.initialRestoreSpineCFIFraction`,
                        target: 'view.goToFraction',
                        spineSectionIndex: spineOnlyInitialRestoreSectionIndex,
                        fraction: initialRestoreFraction,
                    };
                    operation = () => this.view.goToFraction(initialRestoreFraction, { requireNavigationReceipt: true });
                } else if (spineOnlyInitialRestoreSectionIndex < 0 && !hasInitialRestoreFraction) {
                    // Open a readable fallback without confirming the missing bookmark.
                    intent = { source: reason, target: 'renderer.firstSection' };
                    operation = async () => {
                        await openFirstSection(this.view);
                        return false;
                    };
                } else {
                    intent = {
                        source: `${reason}.initialRestoreSpineCFI`,
                        target: 'renderer.goTo',
                        sectionIndex: spineOnlyInitialRestoreSectionIndex,
                    };
                    operation = () => restoreSectionStart(this.view, spineOnlyInitialRestoreSectionIndex);
                }
            } else if (hasInitialRestoreCFI) {
                intent = {
                    source: `${reason}.initialRestoreCFI`,
                    target: 'view.goTo',
                    cfiLength: initialRestoreCFI.length,
                };
                operation = () => this.view.goTo(initialRestoreCFI, { requireNavigationReceipt: true });
            } else if (hasInitialRestoreFraction) {
                intent = {
                    source: `${reason}.initialRestoreFraction`,
                    target: 'view.goToFraction',
                    fraction: initialRestoreFraction,
                };
                operation = () => this.view.goToFraction(initialRestoreFraction, { requireNavigationReceipt: true });
            } else {
                intent = {
                    source: reason,
                    target: 'renderer.firstSection',
                };
                operation = () => openFirstSection(this.view);
            }
            globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.navigationIntent', {
                reason,
                restoreLocatorKind,
                source: intent?.source ?? null,
                target: intent?.target ?? null,
                sectionIndex: intent?.sectionIndex ?? null,
                spineSectionIndex: intent?.spineSectionIndex ?? null,
                localPage: intent?.localPage ?? null,
                cfiLength: intent?.cfiLength ?? null,
                requestedFraction: hasInitialRestoreFraction ? safeRound(initialRestoreFraction, 6) : null,
                rawFractionType: typeof initialRestore?.fractionalCompletion,
                rawFractionValue: initialRestore?.fractionalCompletion ?? null,
            });
            const locatorOperation = operation;
            if (hasInitialRestoreFraction && !initialRestoreUsesFraction) {
                operation = () => runLocatorWithFractionFallback({
                    navigateLocator: locatorOperation,
                    navigateFraction: () => this.view.goToFraction(initialRestoreFraction, { requireNavigationReceipt: true }),
                    isCurrent: isCurrentInitialDisplay,
                    onFallback: () => {
                        initialRestoreUsesFraction = true;
                        restoreLocatorKind = 'fraction';
                    },
                });
            }
            const navigationResult = await runInitialDisplayNavigation(intent, operation);
            if (hasInitialRestoreTarget) {
                // The previous document can still be visible while goTo resolves.
                // A precise locator is satisfied by its accepted navigation,
                // never by an unrelated visible page or its completion fraction.
                const receipt = await navigationResult?.result;
                if (!isCurrentInitialDisplay()) return false;
                navigationResult.ok = hasInitialRestoreCFI
                    ? receipt != null && receipt !== false
                    : receipt === true;
                navigationResult.pending = false;
            }
            if (!isCurrentInitialDisplay() || navigationResult?.superseded === true) {
                return false;
            }
            // With no saved locator, successfully dispatching the first-section navigation
            // makes the position authoritative immediately. Keeping the restore gate closed
            // here permanently defers initial lookup targets and tracking highlights because
            // there is no later native loadLastPosition call required to release it.
            if (!hasInitialRestoreTarget && !initialLocator.invalid && navigationResult?.ok === true) {
                this.completeLastPositionLoad('initial-display-no-restore-target');
                if (!isCurrentInitialDisplay()) return false;
            }
            let displaySettled = this.#settleInitialDisplayFromVisibleContent(`${reason}.initialDisplay.navigationComplete`);
            const location = this.view?.lastLocation ?? null;
            const settledSectionIndex = typeof location?.section?.current === 'number'
                ? location.section.current
                : (typeof location?.sectionIndex === 'number' ? location.sectionIndex : null);
            const settledFraction = typeof location?.fraction === 'number' ? location.fraction : null;
            const initialRestoreRequested = hasInitialRestoreTarget;
            const initialRestoreFractionTolerance = 0.003;
            const pendingNavigationHasVisibleContent = navigationResult?.pending === true
                ? displaySettled?.settled === true
                : true;
            const initialRestoreFractionSatisfied = initialRestoreUsesFraction
                ? navigationResult?.ok === true && fractionRestoreLocationSatisfied({
                    requestedFraction: initialRestoreFraction,
                    target: this.view.resolveNavigation({ fraction: initialRestoreFraction }),
                    location,
                    paginated: usesPaginatedRestoreGeometry(this.view),
                    tolerance: initialRestoreFractionTolerance,
                })
                : (navigationResult?.ok === true && pendingNavigationHasVisibleContent);
            const spineOnlyRestoreIsPreciseEnough =
                !hasSpineOnlyInitialRestore || initialRestoreUsesFraction
                || (spineOnlyInitialRestoreSectionIndex >= 0 && settledSectionIndex === spineOnlyInitialRestoreSectionIndex);
            const initialRestoreWillBeMarkedHandled =
                initialRestoreRequested
                && initialRestoreFractionSatisfied
                && pendingNavigationHasVisibleContent
                && spineOnlyRestoreIsPreciseEnough;
            const initialRestoreFractionDelta = hasInitialRestoreFraction && typeof settledFraction === 'number'
                ? Math.abs(settledFraction - initialRestoreFraction)
                : null;
            const initialRestoreUsedSyntheticFallback =
                !!syntheticInitialRestore && initialRestoreWillBeMarkedHandled;
            const initialRestoreDegraded =
                initialRestoreUsedSyntheticFallback
                && hasInitialRestoreFraction
                && typeof initialRestoreFractionDelta === 'number'
                && initialRestoreFractionDelta > initialRestoreFractionTolerance;
            const restorePrecision = initialRestoreWillBeMarkedHandled
                ? (initialRestoreUsedSyntheticFallback
                    ? 'synthetic-fraction-fallback'
                    : (initialRestoreUsesFraction ? 'fraction' : (hasInitialRestoreCFI ? 'cfi' : 'section')))
                : null;
            globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.settleCheck', {
                reason,
                restoreLocatorKind,
                initialRestoreRequested,
                hasInitialRestoreFraction,
                requestedFraction: hasInitialRestoreFraction ? safeRound(initialRestoreFraction, 6) : null,
                settledFraction: typeof settledFraction === 'number' ? safeRound(settledFraction, 6) : null,
                fractionDelta: initialRestoreFractionDelta != null ? safeRound(initialRestoreFractionDelta, 6) : null,
                fractionTolerance: safeRound(initialRestoreFractionTolerance, 6),
                navigationOk: navigationResult?.ok === true,
                initialRestoreFractionSatisfied,
                spineOnlyRestoreIsPreciseEnough,
                initialRestoreWillBeMarkedHandled,
                restorePrecision,
                restoreDegraded: initialRestoreDegraded,
                settledSectionIndex,
                settledReason: displaySettled?.reason ?? null,
            });
            globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.finish', {
                reason,
                restoreLocatorKind,
                requestedFraction: hasInitialRestoreFraction ? safeRound(initialRestoreFraction, 6) : null,
                settledSectionIndex,
                lastLocationFraction: typeof settledFraction === 'number' ? safeRound(settledFraction, 6) : null,
                lastLocationCurrent: location?.location?.current ?? null,
                lastLocationTotal: location?.location?.total ?? null,
                initialRestoreWillBeMarkedHandled,
                restorePrecision,
                restoreDegraded: initialRestoreDegraded,
                spineOnlyRestoreIsPreciseEnough,
                navigationOk: navigationResult?.ok === true,
            });
            const terminalRestoreResult = publishInitialRestoreResult(
                initialRestoreWillBeMarkedHandled
                    ? 'satisfied'
                    : (initialRestoreRequested || initialLocator.invalid ? 'failed' : 'noTarget'),
                {
                    location,
                    navigationOk: navigationResult?.ok === true,
                    startedAt,
                    restorePrecision,
                    restoreDegraded: initialRestoreDegraded,
                    fractionTolerance: initialRestoreFractionTolerance,
                }
            );
            if (!isCurrentInitialDisplay()) return false;
            if (initialRestoreWillBeMarkedHandled) {
                this.initialDisplayNavigationPending = false;
                this.completeLastPositionLoad('initial-display-restore-satisfied');
                clearInitialRestoreRenderReadyGate('initialDisplay.restoreSatisfied');
                markReaderRenderReady('initialDisplay.restoreSatisfied');
                recordHandledRestore(location, {
                    usedFraction: initialRestoreUsesFraction,
                    requestedFraction: initialRestoreFraction,
                    cfi: typeof initialRestore?.cfi === 'string' ? initialRestore.cfi : '',
                    fractionalCompletion: terminalRestoreResult.handledFractionalCompletion,
                    sectionIndex: syntheticInitialRestore?.sectionIndex ?? settledSectionIndex,
                    localSectionIndex: syntheticInitialRestore?.localSectionIndex ?? null,
                    rendererTotal: syntheticInitialRestore?.rendererTotal ?? null,
                    fractionalAnchorSuppressed: !!syntheticInitialRestore,
                    handledAtMs: Date.now(),
                });
                globalThis.__manabiRestoreDebugLog?.('ebook.initialDisplay.handledSet', {
                    reason,
                    restoreLocatorKind,
                    requestedSectionIndex: syntheticInitialRestore?.sectionIndex ?? null,
                    requestedLocalPage: syntheticInitialRestore?.localSectionIndex ?? null,
                    cfiLength: typeof initialRestore?.cfi === 'string' ? initialRestore.cfi.length : 0,
                    settledSectionIndex,
                    lastLocationFraction: typeof settledFraction === 'number' ? safeRound(settledFraction, 6) : null,
                    lastLocationCurrent: location?.location?.current ?? null,
                    lastLocationTotal: location?.location?.total ?? null,
                });
            }
            return true;
        } catch (error) {
            if (!isCurrentInitialDisplay()) return false;
            publishInitialRestoreResult(hasInitialRestoreTarget || initialLocator.invalid ? 'failed' : 'noTarget', {
                error: error?.message || String(error),
                navigationOk: false,
                startedAt,
            });
            return false;
        }
    }

    async displayInitialSection(reason = 'external', initialRestore = null) {
        return this.#displayInitialSection(reason, initialRestore);
    }

    async updateNavButtons({ relocateSequence = null } = {}) {
        const lifecycleGeneration = this.#lifecycleGeneration;
        const r = this.view?.renderer ?? null;
        const navigationSequence = this.#navButtonOperationSequence;
        const isCurrentUpdate = () =>
            this.#isRendererLifecycleCurrent(lifecycleGeneration, r)
            // A chapter operation that started during any renderer await owns
            // its controls, even if it finished before this refresh resumed.
            && navigationSequence === this.#navButtonOperationSequence
            && this.#navButtonOperations.size === 0
            && (
                !Number.isInteger(relocateSequence)
                || relocateSequence === this.#relocateSequence
            );
        if (!r || !isCurrentUpdate()) return false;
        // The exact renderer promise or its bounded fallback owns chapter-
        // navigation completion. An older relocation continuation must not
        // finish a newer button operation that began while it was suspended.
        if (this.#navButtonOperations.size > 0) {
            return false;
        }
        const pageMetrics = typeof r.pageMetrics === "function" ? await r.pageMetrics() : null;
        if (!isCurrentUpdate()) return false;
        // Use new section start/end helpers if available
        const atSectionStart = pageMetrics
            ? pageMetrics.page <= 1
            : (typeof r.isAtSectionStart === "function" ? await r.isAtSectionStart() : false);
        if (!isCurrentUpdate()) return false;
        const atSectionEnd = pageMetrics
            ? pageMetrics.page >= pageMetrics.pages - 2
            : (typeof r.isAtSectionEnd === "function" ? await r.isAtSectionEnd() : false);
        if (!isCurrentUpdate()) return false;
        // Use public helpers to detect prev/next section
        const hasPrevSection = typeof r.getHasPrevSection === "function" ? await r.getHasPrevSection() : true;
        if (!isCurrentUpdate()) return false;
        const hasNextSection = typeof r.getHasNextSection === "function" ? await r.getHasNextSection() : true;
        if (!isCurrentUpdate()) return false;
        const sectionIndex = typeof this.navHUD?.lastRelocateDetail?.sectionIndex === 'number'
            ? this.navHUD.lastRelocateDetail.sectionIndex
            : (typeof this.navHUD?.lastRelocateDetail?.index === 'number'
                ? this.navHUD.lastRelocateDetail.index
                : (typeof r.currentIndex === 'number' ? r.currentIndex : null));
        const sectionHref = typeof sectionIndex === 'number'
            ? (typeof this.view?.renderer?.tocItem?.href === 'string'
                ? this.view.renderer.tocItem.href
                : (typeof this.view?.book?.sections?.[sectionIndex]?.id === 'string'
                    ? this.view.book.sections[sectionIndex].id
                    : ''))
            : (typeof this.view?.renderer?.tocItem?.href === 'string'
                ? this.view.renderer.tocItem.href
                : '');
        const isMetadataSection = isLikelyMetadataSectionHref(sectionHref);
        const pageCountFromCache = typeof sectionIndex === 'number' && this.navHUD?.sectionPageCounts instanceof Map
            ? this.navHUD.sectionPageCounts.get(sectionIndex)
            : null;
        const pageCount = typeof pageCountFromCache === 'number' && pageCountFromCache > 0
            ? pageCountFromCache
            : (typeof this.navHUD?.rendererPageSnapshot?.total === 'number' && this.navHUD.rendererPageSnapshot.total > 0
                ? this.navHUD.rendererPageSnapshot.total
                : (typeof this.navHUD?.lastRelocateDetail?.pageCount === 'number'
                    ? this.navHUD.lastRelocateDetail.pageCount
                    : null));
        this.completionAction = null;
        this.#invalidateCompletionAction();
        const endcapVisible = this.bookEndcap?.visible === true;
        const forwardIsDisabled = this.bookEndcap
            ? endcapVisible : (atSectionEnd && !hasNextSection);
        const backwardIsDisabled = !endcapVisible && atSectionStart && !hasPrevSection;

        this.#show(this.buttons.prev, atSectionStart && hasPrevSection);

        if (atSectionEnd && hasNextSection) {
            this.#show(this.buttons.next, true);
        } else {
            this.#show(this.buttons.next, false);
        }
        this.navHUD?._toggleCompletionStack?.(false);

        // RTL/LTR logic for disabling/hiding side chevrons
        const btnScrollLeft = document.getElementById('btn-scroll-left');
        const btnScrollRight = document.getElementById('btn-scroll-right');
        if (btnScrollLeft && btnScrollRight) {
            const compactSheetSidePaginationDisabled = isCompactNavigationSheetSidePaginationDisabled();
            if (this.isRTL) {
                // In RTL, left chevron = go forward, right chevron = go backward
                // Disable left at end, right at start
                btnScrollLeft.disabled = compactSheetSidePaginationDisabled || forwardIsDisabled;
                btnScrollRight.disabled = compactSheetSidePaginationDisabled || backwardIsDisabled;
            } else {
                // LTR, left chevron = backward, right chevron = forward
                // Disable left at start, right at end
                btnScrollLeft.disabled = compactSheetSidePaginationDisabled || backwardIsDisabled;
                btnScrollRight.disabled = compactSheetSidePaginationDisabled || forwardIsDisabled;
            }
        }

        this.navHUD?.setNavContext({
            atSectionStart,
            atSectionEnd,
            hasPrevSection,
            hasNextSection,
            showingFinish: false,
            showingRestart: false,
            sections: this.view?.book?.sections ?? [],
        });
        if (this.navHUD?.hideNavigationDueToScroll) {
            this.navHUD.setHideNavigationDueToScroll(true, 'reader.updateNavButtons.reapply', {
                atSectionStart,
                atSectionEnd,
                hasPrevSection,
                hasNextSection,
            });
        }
        this.#schedulePageTrackingSync('nav-buttons', null, 1);
        return true;
    }
    async #physicalPagePositionSnapshot() {
        const renderer = this.view?.renderer;
        if (!renderer) {
            return null;
        }
        const metrics = typeof renderer.pageMetrics === 'function'
            ? await renderer.pageMetrics().catch(() => null)
            : null;
        return {
            index: getPrimaryRendererContentIndex(renderer),
            sectionIndex: Number.isFinite(this.view?.lastLocation?.sectionIndex)
                ? this.view.lastLocation.sectionIndex
                : null,
            page: Number.isFinite(metrics?.page) ? metrics.page : null,
            start: Number.isFinite(metrics?.start) ? metrics.start : null,
        };
    }
    #physicalPagePositionChanged(before, after) {
        if (!before || !after) {
            return null;
        }
        const comparablePairs = [
            [before.index, after.index],
            [before.sectionIndex, after.sectionIndex],
            [before.page, after.page],
        ].filter(([first, second]) => (
            Number.isFinite(first) && Number.isFinite(second)
        ));
        if (comparablePairs.some(([first, second]) => first !== second)) {
            return true;
        }
        if (Number.isFinite(before.start) && Number.isFinite(after.start)) {
            return Math.abs(after.start - before.start) >= 1;
        }
        return comparablePairs.length > 0 ? false : null;
    }
    async #handleKeydownDetailed(event, navigationDetails = {}, serializedCompletion = null) {
        const detailedResult = ({ movementDisposition, ...details }) => ({
            moved: movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.moved,
            authoritativeNoMove:
                movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
            movementNotOwned:
                movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
            movementUncertain:
                movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.unknown,
            movementDisposition,
            ...details,
        });
        let serializedCompletionPublished = false;
        const publishSerializedCompletion = (result) => {
            if (
                serializedCompletionPublished
                || typeof serializedCompletion !== 'function'
            ) {
                return result;
            }
            serializedCompletionPublished = true;
            try {
                serializedCompletion(result);
            } catch (error) {
                manabiTimelineMark('pageTurn.keydown.completionError', {
                    message: error?.message || String(error),
                });
            }
            return result;
        };

        const k = event.key;
        const renderer = this.view?.renderer;
        if (!renderer) {
            return publishSerializedCompletion(detailedResult({
                movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
                failureReason: 'missingRenderer',
            }));
        }
        const isRTL = this.isRTL;
        const method = k === 'ArrowLeft' || k === 'h'
            ? 'goLeft'
            : (k === 'ArrowRight' || k === 'l' ? 'goRight' : null);
        if (!method) {
            return publishSerializedCompletion(detailedResult({
                movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
                failureReason: 'unsupportedDirection',
            }));
        }

        const ignoreIfPageTurnInFlight = navigationDetails.ignoreIfPageTurnInFlight === true;
        const deferVisiblePageResetUntilMovement =
            navigationDetails.deferVisiblePageResetUntilMovement === true;
        const rendererBusyResult = (phase) => detailedResult({
            movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
            failureReason: 'rendererNavigationInFlight',
            rendererOwnershipPhase: phase,
        });
        const turnResult = await this.#runPageTurn({
            stage: 'pageTurn.keydown',
            markInputSource: `pageTurn.keydown.${k}`,
            deferVisiblePageResetUntilMovement,
            ignoreIfPageTurnInFlight,
            ignoreIfRendererNavigationInFlight: true,
            complete: publishSerializedCompletion,
            details: {
                key: k,
                method,
                isRTL,
                ...navigationDetails,
            },
            // Renderer ownership is checked on both sides of the asynchronous
            // metrics read. Once the second check succeeds, target invalidation
            // and renderer invocation run synchronously in the same task.
            prepare: async () => {
                if (rendererNavigationInFlight(renderer)) {
                    return {
                        skipMove: true,
                        result: rendererBusyResult('before-position-snapshot'),
                    };
                }
                const positionBeforeTurn = await this.#physicalPagePositionSnapshot();
                if (rendererNavigationInFlight(renderer)) {
                    return {
                        skipMove: true,
                        result: rendererBusyResult('after-position-snapshot'),
                    };
                }
                return {
                    positionBeforeTurn,
                    displaySettledSequenceBeforeTurn: this.displaySettledSequence,
                };
            },
            move: async ({
                positionBeforeTurn,
                displaySettledSequenceBeforeTurn,
            } = {}) => {
                const turnOptions = {
                    ignoreIfPageTurnInFlight,
                    ignoreIfNavigationInFlight: true,
                    allowBookEndcap: navigationDetails.allowBookEndcap !== false,
                };
                const moveResult = method === 'goLeft'
                    ? await this.view.goLeft(turnOptions)
                    : await this.view.goRight(turnOptions);
                const receiptDisposition = pageTurnMovementDisposition(moveResult);
                if (receiptDisposition !== PAGE_TURN_MOVEMENT_DISPOSITION.unknown) {
                    return detailedResult({
                        movementDisposition: receiptDisposition,
                        moveResult,
                        positionBeforeTurn,
                        positionAfterTurn: null,
                        settledPositionAfterTurn: null,
                        displaySettledSequenceBeforeTurn,
                        failureReason: receiptDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.notOwned
                            ? (moveResult?.reason || 'pageTurnNotOwned')
                            : null,
                    });
                }

                const positionAfterTurn = await this.#physicalPagePositionSnapshot();
                const immediatePositionChanged = this.#physicalPagePositionChanged(
                    positionBeforeTurn,
                    positionAfterTurn
                );
                if (immediatePositionChanged === true) {
                    return detailedResult({
                        movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.moved,
                        moveResult,
                        positionBeforeTurn,
                        positionAfterTurn,
                        settledPositionAfterTurn: positionAfterTurn,
                        displaySettledSequenceBeforeTurn,
                    });
                }

                // Unknown renderer receipts may settle one frame after their
                // promise. Observe once, but unchanged metrics remain ambiguous;
                // they are not proof of a terminal edge.
                await this.#waitForAnimationFrames(1);
                const settledPositionAfterTurn = await this.#physicalPagePositionSnapshot();
                const movementDisposition = observedPageTurnMovementDisposition({
                    moveResult,
                    immediatePositionChanged,
                    settledPositionChanged: this.#physicalPagePositionChanged(
                        positionBeforeTurn,
                        settledPositionAfterTurn
                    ),
                });
                return detailedResult({
                    movementDisposition,
                    moveResult,
                    positionBeforeTurn,
                    positionAfterTurn,
                    settledPositionAfterTurn,
                    displaySettledSequenceBeforeTurn,
                    failureReason: movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.unknown
                        ? 'pageTurnMovementUncertain'
                        : null,
                });
            },
        });
        if (turnResult?.ignored === true) {
            return publishSerializedCompletion(detailedResult({
                movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
                failureReason: turnResult.reason || 'pageTurnIgnored',
                pageTurnRunResult: turnResult,
            }));
        }
        return publishSerializedCompletion(turnResult ?? detailedResult({
            movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.unknown,
            failureReason: 'missingTurnResult',
        }));
    }
    async #handleKeydown(event, navigationDetails = {}) {
        if (event.defaultPrevented || event.isComposing) return false;
        if ($('#side-bar').classList.contains('show')) {
            if (event.key === 'Escape') {
                event.preventDefault();
                this.closeSideBar();
            } else if (!event.target?.matches?.('input, textarea, select') && !event.target?.isContentEditable
                && !event.metaKey && !event.altKey && !event.ctrlKey
                && ['ArrowLeft', 'ArrowRight', 'h', 'l'].includes(event.key)) {
                event.preventDefault();
            }
            return false;
        }
        const result = await this.#handleKeydownDetailed(event, navigationDetails);
        return result?.moved === true;
    }
    async #handlePhysicalArrowKeyDetailed(
        direction,
        navigationDetails = {},
        serializedCompletion = null
    ) {
        const key = direction === 'left'
            ? 'ArrowLeft'
            : direction === 'right'
                ? 'ArrowRight'
                : null;
        if (!key) {
            return {
                moved: false,
                authoritativeNoMove: true,
                movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
                failureReason: 'unsupportedDirection',
            };
        }
        return await this.#handleKeydownDetailed(
            { key },
            navigationDetails,
            serializedCompletion
        );
    }
    async handlePhysicalArrowKey(direction, navigationDetails = {}) {
        if ($('#side-bar').classList.contains('show')) return false;
        const result = await this.#handlePhysicalArrowKeyDetailed(
            direction,
            navigationDetails
        );
        return result?.moved === true;
    }
    #lookupContentWindows(preferredContentIndex = null) {
        const renderer = this.view?.renderer;
        const contents = activeRendererContentsForLookup(renderer);
        const exactContents = Number.isFinite(preferredContentIndex)
            ? contents.filter((content) => content?.index === preferredContentIndex)
            : [];
        return (exactContents.length > 0 ? exactContents : contents)
            .map((content) =>
                content?.doc?.defaultView
                || content?.document?.defaultView
                || null
            )
            .filter((view) => view && !isCacheWarmerDocument(view.document));
    }
    async #turnLookupNavigationPage(direction) {
        const renderer = this.view?.renderer;
        if (!renderer || !this.view) {
            return {
                moved: false,
                authoritativeNoMove: true,
                movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
                failureReason: 'missingRenderer',
            };
        }
        const normalizedDirection = direction === 'previous' ? 'previous' : 'next';
        const movesLeft = normalizedDirection === 'next' ? this.isRTL : !this.isRTL;
        const physicalDirection = movesLeft ? 'left' : 'right';
        const detailedTurnResult = await this.#handlePhysicalArrowKeyDetailed(
            physicalDirection,
            {
                deferVisiblePageResetUntilMovement: true,
                ignoreIfPageTurnInFlight: true,
                lookupRelocateSequence: this.#relocateSequence,
                allowBookEndcap: false,
            },
            (result) => {
                if (result?.moved === true) {
                    this.#applyLogicalPageTurnNavigationVisibility(
                        normalizedDirection === 'next' ? 'forward' : 'backward',
                        'lookup-navigation.page'
                    );
                    return;
                }
                if (
                    pageTurnMovementDisposition(result)
                        === PAGE_TURN_MOVEMENT_DISPOSITION.noMove
                    && result?.restoredUncommittedTargets !== true
                ) {
                    postNativeLookupPageTurnDisplayReady(
                        'lookup-navigation.terminal-edge'
                    );
                }
            }
        );
        const moved = detailedTurnResult?.moved === true;
        const movementDisposition = pageTurnMovementDisposition(detailedTurnResult);
        return {
            moved,
            movementDisposition,
            authoritativeNoMove:
                movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.noMove,
            movementNotOwned:
                movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.notOwned,
            movementUncertain:
                movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.unknown,
            mode: 'physicalArrowKey',
            physicalDirection,
            failureReason: moved
                ? null
                : (detailedTurnResult?.failureReason
                    || (movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.unknown
                        ? 'pageTurnMovementUncertain'
                        : 'pageTurnNotHandled')),
            positionBeforeTurn: detailedTurnResult?.positionBeforeTurn ?? null,
            positionAfterTurn: detailedTurnResult?.positionAfterTurn ?? null,
            settledPositionAfterTurn: detailedTurnResult?.settledPositionAfterTurn ?? null,
            displaySettledSequenceBeforeTurn:
                detailedTurnResult?.displaySettledSequenceBeforeTurn ?? null,
            restoredUncommittedTargets:
                detailedTurnResult?.restoredUncommittedTargets === true,
        };
    }
    async performLookupNavigationPageTurn(request = {}) {
        const kind = request.kind === 'sentence' || request.kind === 'section'
            ? request.kind
            : 'word';
        const direction = request.direction === 'previous' ? 'previous' : 'next';
        const navigationToken = typeof request.navigationToken === 'string' && request.navigationToken.length > 0
            ? request.navigationToken
            : null;
        postNativeLookupPageTurnAttemptStarted('lookup-navigation', navigationToken);
        let turnResult;
        try {
            turnResult = await this.#turnLookupNavigationPage(direction);
        } catch (error) {
            turnResult = {
                moved: false,
                movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.unknown,
                movementUncertain: true,
                failureReason: 'pageTurnError',
                error: error?.message || String(error),
            };
        }
        const moved = turnResult?.moved === true;
        const movementDisposition = pageTurnMovementDisposition(turnResult);
        if (!moved) {
            return {
                opened: false,
                pageTurnAttempted: true,
                pageTurnRequested: false,
                moved: false,
                movementDisposition,
                failureReason: turnResult?.failureReason
                    || (movementDisposition === PAGE_TURN_MOVEMENT_DISPOSITION.unknown
                        ? 'pageTurnMovementUncertain'
                        : 'pageTurnDidNotMove'),
                kind,
                direction,
                navigationToken,
                turnResult,
            };
        }
        return {
            opened: false,
            pageTurnAttempted: true,
            pageTurnRequested: true,
            moved: true,
            movementDisposition: PAGE_TURN_MOVEMENT_DISPOSITION.moved,
            failureReason: null,
            kind,
            direction,
            navigationToken,
            turnResult,
        };
    }
    #installVisibleRendererGoToGuard() {
        const renderer = this.view?.renderer;
        if (!renderer || renderer.__manabiVisibleGoToGuardInstalled) return;
        const originalGoTo = renderer.goTo;
        if (typeof originalGoTo !== 'function') return;
        const reader = this;
        renderer.goTo = function guardedVisibleRendererGoTo(target, ...args) {
            // The mounted last chapter is hidden. Keep the endcap until the
            // renderer confirms a destination, even if it is that same page.
            if (reader.bookEndcap?.visible) {
                args[0] = { ...args[0], requireNavigationReceipt: true };
                return originalGoTo.call(this, target, ...args);
            }
            const targetIndex = typeof target?.index === 'number' ? Math.max(0, Math.round(target.index)) : null;
            const currentIndex = getPrimaryRendererContentIndex(renderer);
            const currentPage = reader.navHUD?.rendererTextPage ?? null;
            const totalPages = reader.navHUD?.rendererPageSnapshot?.total ?? null;
            const targetAnchor = typeof target?.anchor === 'number' && Number.isFinite(target.anchor)
                ? Math.max(0, Math.min(1, target.anchor))
                : null;
            const targetPage = typeof targetAnchor === 'number'
                && typeof totalPages === 'number'
                && totalPages > 1
                ? Math.max(1, Math.min(totalPages, Math.round(targetAnchor * (totalPages - 1)) + 1))
                : null;
            const sameIndex = typeof targetIndex === 'number'
                && typeof currentIndex === 'number'
                && targetIndex === currentIndex;
            const isScrolled = renderer.scrolled === true
                || (renderer.scrolled == null && reader.navHUD?.rendererPageSnapshot?.scrolled === true);
            // A synthetic restore carries localPage rather than anchor.
            // Let the renderer reposition it and return an owned receipt.
            // Never short-circuit while a navigation is in flight (returning to
            // the visible page must supersede it) or in continuous scrolled mode.
            const sameVisiblePage = sameIndex
                && !renderer.navigationInFlight
                && !isScrolled
                && !Number.isFinite(target?.localPage)
                // A fragment or CFI resolver needs the mounted document before
                // we can know which page it targets.
                && (target?.anchor == null || (targetPage != null && targetPage === currentPage));
            if (sameVisiblePage && target?.bookAction !== true
                && args[0]?.requireNavigationReceipt !== true) {
                return Promise.resolve();
            }
            return originalGoTo.call(this, target, ...args);
        };
        renderer.__manabiVisibleGoToGuardInstalled = true;
    }
    #resetInitialDisplaySettledPromise() {
        this.initialDisplaySettled = false;
        this.initialDisplaySettledPromise = new Promise((resolve) => {
            this.initialDisplaySettledResolve = resolve;
        });
    }
    #resolveInitialDisplaySettled(reason = 'unspecified') {
        if (this.initialDisplaySettled) return;
        this.initialDisplaySettled = true;
        const resolve = this.initialDisplaySettledResolve;
        this.initialDisplaySettledResolve = null;
        resolve?.({
            reason,
            bodyLoading: !!document.body?.classList?.contains?.('loading'),
            hasReaderContent: !!document.querySelector?.('foliate-view'),
        });
    }
    async waitForInitialDisplaySettled(reason = 'unspecified', {
        timeoutMs = null,
    } = {}) {
        if (this.initialDisplaySettled) {
            return {
                settled: true,
                reason: 'already-settled',
            };
        }
        if (!this.initialDisplaySettledPromise) {
            this.#resetInitialDisplaySettledPromise();
        }
        let timeoutHandle = null;
        try {
            const result = await (
                Number.isFinite(timeoutMs) && timeoutMs > 0
                    ? Promise.race([
                        this.initialDisplaySettledPromise,
                        new Promise((_, reject) => {
                            timeoutHandle = setTimeout(() => {
                                reject(new Error(`Timed out waiting for ${reason} after ${timeoutMs}ms`));
                            }, timeoutMs);
                        }),
                    ])
                    : this.initialDisplaySettledPromise
            );
            return {
                settled: true,
                ...result,
            };
        } finally {
            if (timeoutHandle !== null) {
                clearTimeout(timeoutHandle);
            }
        }
    }
    #settleInitialDisplayFromVisibleContent(reason = 'unspecified', { allowAfterInitialSettle = false } = {}) {
        if (!allowAfterInitialSettle && this.initialDisplaySettled) {
            return {
                settled: true,
                reason: 'already-settled',
            };
        }
        return this.#settleDisplayFromVisibleContent(reason);
    }
    #settleDisplayFromVisibleContent(reason) {
        const renderer = this.view?.renderer ?? null;
        const activeContents = activeRendererContentsForLookup(renderer);
        let observedSegmentCount = 0;
        let visibleSegmentCount = 0;
        let terminalImageFailure = null;
        for (const content of activeContents) {
            const doc = content?.doc || content?.document || null;
            if (!isDocumentLike(doc)) { continue; }
            const visibleRange = this.#visibleRangeForDocument(doc);
            const visibleSegmentsResult = this.#renderableContentProbeResult(
                doc,
                visibleRange,
                `initialDisplay.visible-content:${reason}`
            );
            const visibleContentState = visibleRenderableContentStateForDocument(doc, visibleSegmentsResult, this);
            observedSegmentCount += visibleContentState.observedSegmentCount;
            visibleSegmentCount += visibleContentState.visibleSegmentCount;
            if (visibleContentState.hasVisibleJapaneseText || visibleContentState.hasVisibleMedia) {
                removeSVGImageFailureRecovery(doc);
            }
            if (visibleContentState.hasTerminalVisibleSVGFailure === true
                && visibleContentState.failedVisibleSVGImages.length > 0) {
                terminalImageFailure ??= { doc, failure: visibleContentState.failedVisibleSVGImages[0] };
            } else if (visibleContentState.hasTerminalVisibleHTMLImageFailure === true
                && visibleContentState.failedVisibleHTMLImages.length > 0) {
                terminalImageFailure ??= { doc, failure: visibleContentState.failedVisibleHTMLImages[0] };
            }
            if (visibleContentState.hasRenderableContent === true) {
                const clearReason = `initialDisplay.visible-content:${reason}`;
                // Visible geometry is not proof that WebKit has painted the final
                // paginated result. Keep the loading cover until #onDidDisplay has
                // completed its post-settle frame boundary; otherwise long style and
                // column-layout passes are exposed as a blank page.
                manabiTimelineMark('initialDisplay.visibleContent.loadingRetained', {
                    reason,
                    bodyLoading: document.body?.classList?.contains?.('loading') === true,
                    bodyLoadingVisual: document.body?.classList?.contains?.('loading-visual') === true,
                    visibleSegmentCount,
                    observedSegmentCount,
                });
                markReaderRenderReady(clearReason);
                globalThis.__manabiPostReaderDocStateEvent?.(clearReason);
                this.#resolveInitialDisplaySettled(clearReason);
                this.#resolveDisplaySettledWaiters(clearReason);
                try {
                    globalThis.__manabiFinishEPUBLoadWatchdogs?.(clearReason);
                } catch (_error) {}
                return {
                    settled: true,
                    reason: clearReason,
                    visibleSegmentCount,
                    observedSegmentCount,
                    hasVisibleSingleMedia: visibleContentState.hasVisibleSingleMedia === true,
                };
            }
        }
        if (terminalImageFailure && showSVGImageFailureRecovery(
            terminalImageFailure.doc, terminalImageFailure.failure, this
        )) {
            return {
                settled: false,
                reason: 'image-failure-recovery-added',
                visibleSegmentCount,
                observedSegmentCount,
            };
        }
        return {
            settled: false,
            reason: 'no-visible-text',
            visibleSegmentCount,
            observedSegmentCount,
        };
    }
    settleInitialDisplayFromVisibleContent(reason = 'unspecified') {
        return this.#settleInitialDisplayFromVisibleContent(reason);
    }
    #resolveDisplaySettledWaiters(reason = 'unspecified') {
        this.displaySettledSequence += 1;
        const waiters = this.displaySettledWaiters.splice(0);
        if (!waiters.length) return;
        const result = {
            reason,
            sequence: this.displaySettledSequence,
            bodyLoading: !!document.body?.classList?.contains?.('loading'),
            hasReaderContent: !!document.querySelector?.('foliate-view'),
            renderReady: document.documentElement?.dataset?.mnbReaderRenderReady === '1',
        };
        waiters.forEach((waiter) => {
            if (typeof waiter === 'function') {
                waiter(result);
            } else {
                waiter?.resolve?.(result);
            }
        });
    }
    async clearLoadingForRelocatedVisibleContent(reason = 'unspecified', visibleSegmentsResult = null) {
        if (!document.body?.classList?.contains?.('loading')) {
            return { cleared: false, reason: 'not-loading' };
        }
        const content = getPrimaryRendererContent(this.view?.renderer);
        const doc = content?.doc ?? content?.document ?? null;
        if (!isDocumentLike(doc)) {
            return { cleared: false, reason: 'missing-document' };
        }
        if (!visibleSegmentsResult) {
            const visibleRange = this.#visibleRangeForDocument(doc);
            visibleSegmentsResult = this.#visiblePageSegmentResult(
                doc,
                visibleRange,
                `relocate.visible-content:${reason}`,
                {
                    postIfCached: true,
                    includeClientRects: true,
                    postLookupTargets: true,
                    prepareLookupIndex: true,
                    hydrateStatuses: true,
                }
            );
        }
        const visibleContentState = visibleRenderableContentStateForDocument(doc, visibleSegmentsResult, this);
        if (visibleContentState.hasRenderableContent !== true) {
            return {
                cleared: false,
                reason: 'no-visible-text',
                visibleSegmentCount: visibleContentState.visibleSegmentCount,
                observedSegmentCount: visibleContentState.observedSegmentCount,
                hasVisibleSingleMedia: visibleContentState.hasVisibleSingleMedia === true,
            };
        }
        const collectionGeneration = this.visiblePageCollectionGeneration;
        await this.#waitForAnimationFrames(1);
        const currentContent = getPrimaryRendererContent(this.view?.renderer);
        const currentDoc = currentContent?.doc ?? currentContent?.document ?? null;
        if (currentDoc !== doc || collectionGeneration !== this.visiblePageCollectionGeneration) {
            return { cleared: false, reason: 'stale-visible-content' };
        }
        if (!document.body?.classList?.contains?.('loading')) {
            return { cleared: false, reason: 'already-cleared' };
        }
        const clearReason = `relocate.visible-content:${reason}`;
        this.setLoadingIndicator(false, clearReason, { paintCommitted: true });
        markReaderRenderReady(clearReason);
        globalThis.__manabiPostReaderDocStateEvent?.(clearReason);
        this.#resolveInitialDisplaySettled(clearReason);
        this.#resolveDisplaySettledWaiters(clearReason);
        try {
            globalThis.__manabiFinishEPUBLoadWatchdogs?.(clearReason);
        } catch (_error) {}
        return {
            cleared: true,
            reason: clearReason,
            visibleSegmentCount: visibleContentState.visibleSegmentCount,
            observedSegmentCount: visibleContentState.observedSegmentCount,
            hasVisibleSingleMedia: visibleContentState.hasVisibleSingleMedia === true,
        };
    }
    async waitForNextDisplaySettled(reason = 'unspecified', {
        timeoutMs = null,
    } = {}) {
        let timeoutHandle = null;
        let waiter = null;
        try {
            const result = await new Promise((resolve, reject) => {
                waiter = { resolve, reject };
                this.displaySettledWaiters.push(waiter);
                if (Number.isFinite(timeoutMs) && timeoutMs > 0) {
                    timeoutHandle = setTimeout(() => {
                        this.displaySettledWaiters = this.displaySettledWaiters.filter((item) => item !== waiter);
                        reject(new Error(`Timed out waiting for ${reason} after ${timeoutMs}ms`));
                    }, timeoutMs);
                }
            });
            return result;
        } finally {
            clearTimeout(timeoutHandle);
        }
    }
    #onGoTo(event = {}) {
        if (this.#closed) return;
        const goToDetail = event?.detail ?? event ?? {};
        const willLoadNewIndex = goToDetail.willLoadNewIndex === true;
        if (!willLoadNewIndex) {
            this.sameIndexGoToDidDisplaySkips = Math.max(1, this.sameIndexGoToDidDisplaySkips || 0);
            return;
        }
        // Retire an outstanding display before the replacement iframe commits.
        // Document identity alone remains unchanged during that navigation gap.
        this.#didDisplaySequence += 1;
        // The outgoing chapter still owns the screen during iframe setup.
        // Withdraw tap subjects now and let the document/page change retire
        // its appearance, even if producer setup resamples it in between.
        this.#invalidateVisiblePageSegmentSnapshot('renderer.goTo');
        requestLookupCloseForPageMotion('renderer.goTo', {
            willLoadNewIndex: true,
        });
        if (this.view?.renderer?.pageTurnPreviewCovering !== true) {
            this.#slideCoverSuppressedLoadingIndicator = false;
            this.setLoadingIndicator(true, 'renderer.goTo');
        } else {
            this.#slideCoverSuppressedLoadingIndicator = true;
        }
    }
    async #onDidDisplay(event = {}) {
        this.#slideCoverSuppressedLoadingIndicator = false;
        let resolveCoverSettle = null;
        let coverSettleTimeout = null;
        let coverSettleDeferred = false;
        const coverSettlePromise = typeof event?.detail?.waitUntil === 'function'
            ? new Promise(resolve => { resolveCoverSettle = resolve; })
            : null;
        if (coverSettlePromise) {
            event.detail.waitUntil(coverSettlePromise);
        }
        const finishCoverSettle = () => {
            if (coverSettleTimeout !== null) {
                clearTimeout(coverSettleTimeout);
                coverSettleTimeout = null;
            }
            if (resolveCoverSettle) {
                const done = resolveCoverSettle;
                resolveCoverSettle = null;
                done();
            }
        };
        const armDeferredCoverSettle = () => {
            if (!coverSettlePromise || !resolveCoverSettle) return;
            coverSettleDeferred = true;
            if (coverSettleTimeout === null) {
                coverSettleTimeout = setTimeout(() => {
                    coverSettleTimeout = null;
                    finishCoverSettle();
                }, MANABI_DISPLAY_SETTLE_COVER_TIMEOUT_MS);
            }
        };
        if (this.#closed) { finishCoverSettle(); return; }
        try {
        const lifecycleGeneration = this.#lifecycleGeneration;
        const renderer = this.view?.renderer ?? null;
        // Font/layout refreshes retire geometry, not the physical display. Its
        // receipt belongs to this document and renderer until a newer display.
        const primaryContent = getPrimaryRendererContent(renderer);
        const displayDocument = primaryContent?.doc ?? primaryContent?.document ?? null;
        const didDisplaySequence = ++this.#didDisplaySequence;
        const isCurrentDidDisplay = () => {
            const currentContent = getPrimaryRendererContent(renderer);
            const currentDocument = currentContent?.doc ?? currentContent?.document ?? null;
            return this.#isRendererLifecycleCurrent(lifecycleGeneration, renderer)
                && this.#didDisplaySequence === didDisplaySequence
                && currentDocument === displayDocument;
        };
        const shouldSkipSameIndexDidDisplay =
            (this.sameIndexGoToDidDisplaySkips || 0) > 0
            && !document.body?.classList?.contains?.('loading');
        if (shouldSkipSameIndexDidDisplay) {
            this.sameIndexGoToDidDisplaySkips = Math.max(0, (this.sameIndexGoToDidDisplaySkips || 0) - 1);
            this.#resolveInitialDisplaySettled('didDisplay.skipSameIndex');
            finishCoverSettle();
            return;
        }
        const tDidDisplayStart = (globalThis.__manabiColdTrace === true && globalThis.__manabiLoadEBookPerf)
            ? performanceNowMs()
            : 0;
        let initialSettleResult = null;
        let postFrameSettleResult = null;
        let waitedPostSettleFrame = false;
        try {
            applyStoredChromeInsets('reader.didDisplay');
            initialSettleResult = await this.#settleInitialPaginatorLayout('did-display.pre-clear', {
                allowWhileLoading: true,
            });
            const tAfterInitialSettle = tDidDisplayStart ? performanceNowMs() : 0;
            if (tDidDisplayStart && globalThis.__manabiLoadEBookPerf) {
                globalThis.__manabiLoadEBookPerf.ddSettleMs = Math.round(tAfterInitialSettle - tDidDisplayStart);
                globalThis.__manabiLoadEBookPerf.ddSettleRendered = initialSettleResult?.rendered === true;
                globalThis.__manabiLoadEBookPerf.ddSettleReason = initialSettleResult?.reason ?? 'none';
            }
            if (!isCurrentDidDisplay()) return;
            const shouldRunPostFrameSettle =
                MANABI_ENABLE_DID_DISPLAY_POST_FRAME_SETTLE
                && (
                initialSettleResult?.rendered === true
                || initialSettleResult?.reason === 'error'
                );
            if (shouldRunPostFrameSettle) {
                await this.#waitForAnimationFrames(2);
                if (!isCurrentDidDisplay()) return;
                postFrameSettleResult = await this.#settleInitialPaginatorLayout('did-display.pre-clear.post-frame', {
                    allowWhileLoading: true,
                    force: true,
                });
                if (!isCurrentDidDisplay()) return;
            } else {
                postFrameSettleResult = {
                    rendered: false,
                    reason: MANABI_ENABLE_DID_DISPLAY_POST_FRAME_SETTLE
                        ? 'initial-settle-stable'
                        : 'post-frame-settle-disabled',
                };
            }
            if (coverSettlePromise) {
                await this.#waitForAnimationFrames(1);
                waitedPostSettleFrame = true;
            }
            if (tDidDisplayStart && globalThis.__manabiLoadEBookPerf) {
                globalThis.__manabiLoadEBookPerf.ddAfterRaf1Ms = Math.round(performanceNowMs() - tDidDisplayStart);
            }
        } catch (error) {
            postFrameSettleResult = {
                rendered: false,
                reason: 'did-display-error',
                message: error?.message ?? String(error),
            };
            console.error(error);
        }
        if (!isCurrentDidDisplay()) return;
        let didDisplayVisibleContentState = null;
        let didDisplayNativeLookupTargetCount = null;
        let sampledGeometryGeneration = null;
        const sampleCurrentDisplay = () => {
            sampledGeometryGeneration = this.visiblePageCollectionGeneration;
            didDisplayVisibleContentState = null;
            didDisplayNativeLookupTargetCount = null;
            try {
                if (!isDocumentLike(displayDocument)) return;
                const visibleRange = this.#visibleRangeForDocument(displayDocument);
                const visibleSegmentsResult = this.#visiblePageSegmentResult(
                    displayDocument,
                    visibleRange,
                    'didDisplay.pre-render-ready',
                    {
                        collectionMode: 'initialRenderableProbe',
                        postIfCached: false,
                        includeClientRects: false,
                        postLookupTargets: false,
                        prepareLookupIndex: false,
                        hydrateStatuses: false,
                    }
                );
                didDisplayNativeLookupTargetCount = visibleSegmentsResult?.nativeLookupTargetCount ?? null;
                didDisplayVisibleContentState = visibleRenderableContentStateForDocument(displayDocument, visibleSegmentsResult, this);
            } catch {
            }
        };
        sampleCurrentDisplay();
        if (!isCurrentDidDisplay()) return;
        const hasPendingVisibleImage = didDisplayVisibleContentState?.hasPendingVisibleImage === true;
        const hasPendingVisibleSVGImage = didDisplayVisibleContentState?.hasPendingVisibleSVGImage === true;
        let attachedVisibleMediaObserver = false;
        const settleAfterImage = (reason) => {
            let recoveryPaintFrameScheduled = false;
            const settleAtFrame = () => {
                if (!isCurrentDidDisplay() || !this.loadingPaintPending) {
                    finishCoverSettle();
                    return;
                }
                // Book-opening completion persists across chapters. Only content
                // painted by this display can release its loading cover.
                const settled = this.#settleDisplayFromVisibleContent(reason);
                if (!isCurrentDidDisplay()) {
                    finishCoverSettle();
                    return;
                }
                if (settled?.reason === 'image-failure-recovery-added' && !recoveryPaintFrameScheduled) {
                    recoveryPaintFrameScheduled = true;
                    displayDocument?.defaultView?.requestAnimationFrame?.(settleAtFrame);
                    return;
                }
                if (settled?.settled === true && document.body?.classList?.contains?.('loading')) {
                    this.setLoadingIndicator(false, reason, { paintCommitted: true });
                    markReaderRenderReady(reason);
                }
                finishCoverSettle();
                this.#postNativeSlideStateReady('didDisplay.visible-image-settled');
            };
            displayDocument?.defaultView?.requestAnimationFrame?.(settleAtFrame);
        };
        if (hasPendingVisibleImage) {
            for (const image of displayDocument?.querySelectorAll?.('img') || []) {
                if (image.complete && (
                    image.naturalWidth > 0 || hasHTMLImageSource(image)
                )) continue;
                attachedVisibleMediaObserver = true;
                const onImageSettled = () => {
                    image.removeEventListener('load', onImageSettled);
                    image.removeEventListener('error', onImageSettled);
                    settleAfterImage('didDisplay.visible-image-settled');
                };
                image.addEventListener('load', onImageSettled, { once: true });
                image.addEventListener('error', onImageSettled, { once: true });
            }
        } else if (didDisplayVisibleContentState?.hasTerminalVisibleHTMLImageFailure === true
            && didDisplayVisibleContentState.hasVisibleRecovery !== true) {
            armDeferredCoverSettle();
            settleAfterImage('didDisplay.visible-image-settled');
        }
        if (hasPendingVisibleSVGImage) {
            for (const image of didDisplayVisibleContentState.visibleSVGImagesToObserve || []) {
                attachedVisibleMediaObserver = true;
                let expectedResourceKey = visibleSVGImageResourceKey(image);
                const readiness = displayDocument.defaultView?.__manabiSVGImageReadiness;
                let completionScheduled = false;
                const revealOwnedSVGResource = (state = null) => {
                    if (completionScheduled) return true;
                    if (!isCurrentDidDisplay()) return false;
                    const currentResourceKey = visibleSVGImageResourceKey(image);
                    if (!currentResourceKey || (expectedResourceKey && currentResourceKey !== expectedResourceKey)) {
                        return false;
                    }
                    if (state && state.href === currentResourceKey && state.status === 'error') {
                        settleAfterImage('didDisplay.visible-svg-image-error');
                        return false;
                    }
                    if (state && (state.href !== currentResourceKey || state.status !== 'loaded')) return false;
                    completionScheduled = true;
                    decodedVisibleSVGImageSources.set(image, currentResourceKey);
                    settleAfterImage('didDisplay.visible-svg-image-settled');
                    return true;
                };
                const didDisplayRecoveryKey = svgImageFailureDisplayKey(this, displayDocument);
                const hrefObserver = new MutationObserver(() => {
                    if (!isCurrentDidDisplay()) {
                        hrefObserver.disconnect();
                        return;
                    }
                    const nextResourceKey = visibleSVGImageResourceKey(image);
                    if (nextResourceKey === expectedResourceKey) return;
                    const previousResourceKey = expectedResourceKey;
                    expectedResourceKey = nextResourceKey;
                    completionScheduled = false;
                    decodedVisibleSVGImageSources.delete(image);
                    removeOwnedSVGImageFailureRecovery(
                        displayDocument, this, image, previousResourceKey, didDisplayRecoveryKey
                    );
                });
                hrefObserver.observe(image, { attributes: true });
                displayDocument.defaultView?.addEventListener?.('pagehide', () => hrefObserver.disconnect(), { once: true });
                const capturedState = readiness?.stateFor?.(image);
                const currentResourceKey = visibleSVGImageResourceKey(image);
                if (capturedState?.href === currentResourceKey && capturedState.status === 'error') {
                    if (typeof readiness?.observe === 'function') {
                        const removeReadinessObserver = readiness.observe(image, revealOwnedSVGResource);
                        displayDocument.defaultView?.addEventListener?.('pagehide', removeReadinessObserver, { once: true });
                    } else {
                        revealOwnedSVGResource(capturedState);
                    }
                    continue;
                }
                if (typeof image.decode === 'function') {
                    if (!expectedResourceKey && typeof readiness?.observe === 'function') {
                        const removeReadinessObserver = readiness.observe(image, revealOwnedSVGResource);
                        displayDocument.defaultView?.addEventListener?.('pagehide', removeReadinessObserver, { once: true });
                    } else {
                        const decodeResourceKey = expectedResourceKey;
                        try {
                            Promise.resolve(image.decode()).then(
                                () => revealOwnedSVGResource({ href: decodeResourceKey, status: 'loaded' }),
                                () => {
                                    const currentState = readiness?.stateFor?.(image);
                                    if (currentState?.href === visibleSVGImageResourceKey(image)
                                        && currentState.status === 'error') {
                                        revealOwnedSVGResource(currentState);
                                    } else if (typeof readiness?.observe === 'function') {
                                        const removeReadinessObserver = readiness.observe(image, revealOwnedSVGResource);
                                        displayDocument.defaultView?.addEventListener?.('pagehide', removeReadinessObserver, { once: true });
                                    }
                                }
                            );
                        } catch (_error) {
                            const currentState = readiness?.stateFor?.(image);
                            if (currentState?.href === visibleSVGImageResourceKey(image)
                                && currentState.status === 'error') {
                                revealOwnedSVGResource(currentState);
                            } else if (typeof readiness?.observe === 'function') {
                                const removeReadinessObserver = readiness.observe(image, revealOwnedSVGResource);
                                displayDocument.defaultView?.addEventListener?.('pagehide', removeReadinessObserver, { once: true });
                            }
                        }
                    }
                    continue;
                }
                if (capturedState?.href === currentResourceKey && capturedState.status === 'loaded') {
                    revealOwnedSVGResource(capturedState);
                    continue;
                }
                if (typeof readiness?.observe === 'function') {
                    const removeReadinessObserver = readiness.observe(image, revealOwnedSVGResource);
                    displayDocument.defaultView?.addEventListener?.('pagehide', removeReadinessObserver, { once: true });
                    continue;
                }
                const cleanupDisplayedResourceListeners = () => {
                    image.removeEventListener('load', handleDisplayedResource);
                    image.removeEventListener('error', handleDisplayedResource);
                };
                const handleDisplayedResource = (event) => {
                    if (event.isTrusted !== true) return;
                    const href = visibleSVGImageResourceKey(image);
                    if (!href || (expectedResourceKey && href !== expectedResourceKey)) return;
                    const settled = revealOwnedSVGResource({ href, status: event.type === 'load' ? 'loaded' : 'error' });
                    if (settled) {
                        cleanupDisplayedResourceListeners();
                    }
                };
                image.addEventListener('load', handleDisplayedResource);
                image.addEventListener('error', handleDisplayedResource);
                displayDocument.defaultView?.addEventListener?.('pagehide', cleanupDisplayedResourceListeners, { once: true });
            }
        }
        const hasPendingVisibleMedia = (hasPendingVisibleImage || hasPendingVisibleSVGImage) && attachedVisibleMediaObserver;
        if (hasPendingVisibleMedia) {
            armDeferredCoverSettle();
        }
        // Keep the loading cover up through the first paint opportunity after the
        // final paginator settle. Large books can spend another frame (or several
        // blocked frames) applying the column geometry; clearing synchronously here
        // exposes that work as a blank page even though the pre-paint geometry probe
        // already found content.
        if (didDisplayVisibleContentState?.hasRenderableContent === true) {
            const loadingPaintWaitStartedAt = performanceNowMs();
            const markLoadingPaintBoundary = (phase) => {
                const loadingIndicator = document.getElementById('loading-indicator');
                const renderer = this.view?.renderer ?? null;
                manabiTimelineMark('didDisplay.loadingPaintBoundary', {
                    phase,
                    elapsedMs: safeRound(performanceNowMs() - loadingPaintWaitStartedAt, 3),
                    bodyLoading: document.body?.classList?.contains?.('loading') === true,
                    bodyLoadingVisual: document.body?.classList?.contains?.('loading-visual') === true,
                    loadingIndicatorHidden: loadingIndicator?.hasAttribute?.('hidden') ?? null,
                    rendererVisibility: renderer?.style?.visibility || null,
                    rendererDisplay: renderer?.style?.display || null,
                    documentVisibilityState: document.visibilityState ?? null,
                    hasRenderableContent: didDisplayVisibleContentState?.hasRenderableContent === true,
                    visibleSegmentCount: didDisplayVisibleContentState?.visibleSegmentCount ?? null,
                    observedSegmentCount: didDisplayVisibleContentState?.observedSegmentCount ?? null,
                    initialSettleRendered: initialSettleResult?.rendered ?? null,
                    initialSettleReason: initialSettleResult?.reason ?? null,
                    postFrameSettleRendered: postFrameSettleResult?.rendered ?? null,
                    postFrameSettleReason: postFrameSettleResult?.reason ?? null,
                });
            };
            markLoadingPaintBoundary('before-frame-wait');
            if (tDidDisplayStart && globalThis.__manabiLoadEBookPerf) {
                globalThis.__manabiLoadEBookPerf.ddAfterSampleMs = Math.round(performanceNowMs() - tDidDisplayStart);
            }
            if (!waitedPostSettleFrame) {
                await this.#waitForAnimationFrames(1);
            }
            if (!isCurrentDidDisplay()) return;
            // The final paginator settle has completed and the renderability probe
            // already found visible content. One animation-frame boundary is the
            // first opportunity for that final geometry to paint; a second frame
            // repeats the same full-document layout on large vertical sections.
            if (sampledGeometryGeneration !== this.visiblePageCollectionGeneration) {
                sampleCurrentDisplay();
            }
            if (!isCurrentDidDisplay()) return;
            markLoadingPaintBoundary('after-frame-1-before-clear');
            if (didDisplayVisibleContentState?.hasRenderableContent === true) {
                let didDisplayPerf = null;
                if (tDidDisplayStart && globalThis.__manabiLoadEBookPerf && !globalThis.__manabiLoadEBookPerf.ddPerfPosted) {
                    const p = globalThis.__manabiLoadEBookPerf;
                    p.ddPerfPosted = true;
                    p.ddClearMs = Math.round(performanceNowMs() - tDidDisplayStart);
                    p.ddSinceLoadStartMs = Math.round(performanceNowMs() - (p.tStart || tDidDisplayStart));
                    const postRenderMs = typeof p.paginator?.renderDoneAt === 'number'
                        ? Math.round(tDidDisplayStart - p.paginator.renderDoneAt)
                        : -1;
                    const preIframeMs = p.paginator?.preIframeMs ?? -1;
                    const renderSub = p.paginator?.renderSub;
                    const geomPropsStr = (renderSub?.geomChg === 1 && renderSub?.geomProps)
                        ? `,geomProps=${renderSub.geomProps},pre=${renderSub.preSz ?? -1},exp=${renderSub.expSz ?? -1}`
                        : '';
                    const renderSubStr = renderSub
                        ? `[prep=${renderSub.prepMs ?? -1},kern=${renderSub.kernMs ?? -1},img=${renderSub.imgMs ?? -1},close=${renderSub.closeMs ?? -1},raf=${renderSub.rafMs ?? -1},meas=${renderSub.measMs ?? -1},geom=${renderSub.geomMs ?? -1},preHit=${renderSub.preHit ?? -1},geomChg=${renderSub.geomChg ?? -1}${geomPropsStr},onExp=${renderSub.onExpMs ?? -1}]`
                        : '';
                    const pagStr = p.paginator
                        ? ` pag=(pre=${preIframeMs}ms iframe=${p.paginator.iframeLoadMs ?? -1}ms sidecar=${p.paginator.sidecarMs ?? -1}ms[f=${p.paginator.sidecarFetchMs ?? -1},p=${p.paginator.sidecarParseMs ?? -1}${p.paginator.sidecarDeferred ? ',def' : ''}] after=${p.paginator.afterLoadMs ?? -1}ms dir=${p.paginator.dirMs ?? -1}ms font=${p.paginator.fontMs ?? -1}ms before=${p.paginator.beforeRenderMs ?? -1}ms render=${p.paginator.renderMs ?? -1}ms${renderSubStr} post=${postRenderMs}ms)`
                        : '';
                    didDisplayPerf = `settle=${p.ddSettleMs ?? -1}ms(${p.ddSettleRendered ? 'ren' : p.ddSettleReason ?? '?'}) raf1=${p.ddAfterRaf1Ms ?? -1}ms sample=${p.ddAfterSampleMs ?? -1}ms clear=${p.ddClearMs ?? -1}ms sinceLoad=${p.ddSinceLoadStartMs ?? -1}ms${pagStr}`;
                }
                this.setLoadingIndicator(false, 'didDisplay', { paintCommitted: true, didDisplayPerf });
                markReaderRenderReady('didDisplay.loading-cleared');
                markLoadingPaintBoundary('after-clear');
            }
        }
        if (!isCurrentDidDisplay()) return;
        this.hasReachedLoadingDidDisplayBoundary = true;
        this.#flushPendingPostInitialOpenWork();
        try {
            const doc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
            if (isDocumentLike(doc) && !(Number.isFinite(didDisplayNativeLookupTargetCount) && didDisplayNativeLookupTargetCount > 0)) {
                this.#scheduleNativeLookupHitTargetRefreshSettle('didDisplay.render-ready', doc);
            } else {
                globalThis.__manabiFinishInitialForegroundCriticalSection?.('didDisplay.render-ready');
            }
        } catch (error) {
            console.error(error);
            globalThis.__manabiFinishInitialForegroundCriticalSection?.('didDisplay.render-ready.error');
        }
        const hasRenderableContent = didDisplayVisibleContentState?.hasRenderableContent === true;
        if (hasRenderableContent) {
            globalThis.__manabiPostReaderDocStateEvent?.('didDisplay.loadingCleared');
            if (!isCurrentDidDisplay()) return;
        }
        if (hasRenderableContent) {
            this.#resolveInitialDisplaySettled('didDisplay.loading-cleared');
            this.#resolveDisplaySettledWaiters('didDisplay.loading-cleared');
            if (!hasPendingVisibleMedia) {
                finishCoverSettle();
            }
        } else {
            this.#resolveDisplaySettledWaiters('didDisplay.no-visible-text');
            const hasTerminalMediaFailure =
                didDisplayVisibleContentState?.hasTerminalVisibleHTMLImageFailure === true
                || didDisplayVisibleContentState?.hasTerminalVisibleSVGFailure === true;
            if (!hasPendingVisibleMedia && hasTerminalMediaFailure) {
                this.setLoadingIndicator(false, 'didDisplay.terminalMediaFailure', { terminal: true });
                markReaderRenderReady('didDisplay.terminalMediaFailure');
                this.#resolveInitialDisplaySettled('didDisplay.terminalMediaFailure');
                globalThis.__manabiFinishInitialForegroundCriticalSection?.('didDisplay.terminalMediaFailure');
                finishCoverSettle();
                this.#postNativeSlideStateReady('didDisplay.terminalMediaFailure');
            } else if (!hasPendingVisibleMedia && !hasTerminalMediaFailure) {
                armDeferredCoverSettle();
                void this.#waitForAnimationFrames(2).then(() => {
                    if (!isCurrentDidDisplay()) {
                        finishCoverSettle();
                        return;
                    }
                    sampleCurrentDisplay();
                    if (!isCurrentDidDisplay()) {
                        finishCoverSettle();
                        return;
                    }
                    if (
                        didDisplayVisibleContentState?.hasPendingVisibleImage !== true
                        && didDisplayVisibleContentState?.hasPendingVisibleSVGImage !== true
                    ) {
                        const terminalFallback =
                            didDisplayVisibleContentState?.hasTerminalVisibleHTMLImageFailure === true
                            || didDisplayVisibleContentState?.hasTerminalVisibleSVGFailure === true;
                        const fallbackReason = terminalFallback
                            ? 'didDisplay.settledTerminalMediaFailure'
                            : 'didDisplay.settledEmptySectionFallback';
                        this.setLoadingIndicator(
                            false,
                            fallbackReason,
                            terminalFallback ? { terminal: true } : { paintCommitted: true }
                        );
                        markReaderRenderReady(fallbackReason);
                        this.#resolveInitialDisplaySettled(fallbackReason);
                        globalThis.__manabiFinishInitialForegroundCriticalSection?.(fallbackReason);
                    }
                    finishCoverSettle();
                    this.#postNativeSlideStateReady('didDisplay.settledEmptySectionFallback');
                });
            }
        }
        if (!isCurrentDidDisplay()) return;
        if (hasRenderableContent) {
            try {
                globalThis.__manabiFinishEPUBLoadWatchdogs?.('didDisplay.loading-cleared');
            } catch (_error) {}
            if (!isCurrentDidDisplay()) return;
        }
        if (globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay === true) {
            this.navHUD?.setHideNavigationDueToScroll?.(true, 'mark-read.didDisplay.preserve-hidden', {
                stage: 'before-raf',
            });
            if (!isCurrentDidDisplay()) return;
            globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay = false;
            globalThis.__manabiIgnoreNextIncomingRevealNavigationCount = 0;
        }
        if (this.navHUD?.hideNavigationDueToScroll) {
            this.navHUD.setHideNavigationDueToScroll(true, 'reader.didDisplay.reapply', {
                stage: 'before-raf',
            });
            if (!isCurrentDidDisplay()) return;
        }
        this.#applyHideNavigationDueToScrollToBookContent(this.navHUD?.hideNavigationDueToScroll === true, 'reader.didDisplay');
        this.#scheduleInitialPaginatorSettle('did-display');
        this.#postNativeSlideStateReady('didDisplay');
        } finally {
            if (!coverSettleDeferred) {
                finishCoverSettle();
            }
        }
    }
    #prepareDocumentLayout(doc, reason, { skipWhitespaceNormalization = false } = {}) {
        applyLayoutSettingsToEbookDocument(doc);
        applyReaderPresentationStateToDocument(doc, globalThis.__manabiReaderPresentationState, reason);
        applyNavigationHiddenStateToEbookDocument(doc, reason);
        if (!isCacheWarmerDocument(doc)) {
            classifySingleMediaDocumentForInitialLayout(doc);
        }
        // Foliate fires document load before the paginator has rendered/columnized the
        // content. Running visible-segment sampling here forces layout, finds no
        // candidates, and cannot safely clear loading. The didDisplay path performs
        // the real visible-content pass after render.
        // Same-section slide previews clone the already-styled live chapter.
        // Never invoke broadcast helpers that also iterate getContents() and
        // touch the live document while preview.observer is watching it.
        if (reason === 'slide-preview') {
            try {
                const sourceFontStyle = document.getElementById('mnb-custom-fonts-inline');
                if (sourceFontStyle && doc) {
                    forwardCustomReaderFontStyleToDocuments(sourceFontStyle, [doc], reason);
                }
            } catch {}
            return;
        }
        try {
            window.manabiForwardReaderFontToEbookDocuments?.(reason, doc);
        } catch {
        }
        try {
            window.manabiApplyReaderThemeToEbookDocuments?.(reason, doc);
        } catch (_error) {}
        try {
            window.manabiApplyReaderFontSizeToEbookDocuments?.(reason, doc);
        } catch {
        }
        if (!isCacheWarmerDocument(doc) && !skipWhitespaceNormalization) {
            normalizeManabiSegmentWhitespace(doc);
        }
    }
    #onLoad({
        detail: {
            doc,
            location = null,
            index = null,
        }
    }) {
        if (this.#closed) return
        const scope = this.#beginDocumentScope({ doc, location, index })
        if (!scope) return
        applyStoredChromeInsets('reader.documentLoad');
        this.#prepareDocumentLayout(doc, 'document-load');
        if (doc?.fonts?.ready?.then) {
            doc.fonts.ready.then(() => {
                this.#refreshCommittedDocumentAfterFonts(scope, 'document.fonts-ready');
            }).catch(() => {
            });
        }
        this.#listenInDocumentScope(scope, doc, 'manabi-external-segment-sidecar-ready', () => {
            if (!this.#isDocumentScopeCurrent(scope, { requireCommitted: true, requirePrimary: true })) return;
            // Metadata enriched this page. Preserve the generation held by
            // Read Aloud and pending Mark Read commands waiting on the same data.
            this.#clearDocumentSegmentCache(doc);
            this.visiblePageSegmentSnapshot = null;
            this.lastPageTrackingStateSignature = null;
            this.lastPageTrackingStateSnapshot = null;
            this.pageTrackingStatesGeneration = -1;
            this.#scheduleNativeLookupHitTargetRefreshSettle('external-sidecar-ready', doc);
            if (!MANABI_ENABLE_EBOOK_PAGE_TRACKING_BUTTONS || this.hasCompletedLastPositionLoadAttempt) {
                this.#schedulePageTrackingSync('external-sidecar-ready', doc, 2);
            }
        });
        this.#listenInDocumentScope(scope, doc, 'keydown', this.#handleKeydown.bind(this))
        if (
            doc
            && doc.__manabiMay20BlankTapLoggingOwner !== scope
            && !(MANABI_TEMP_DISABLE_EBOOK_NATIVE_LOOKUP_HIT_TARGETS && isEbookContentDocument(doc))
        ) {
            doc.__manabiMay20BlankTapLoggingOwner = scope;
            let pendingBlankPointerTap = null;
            let lastBlankTouchEnd = null;
            let lastPostedBlankTouchTap = null;
            const touchPointForBlankPointer = event => event.changedTouches?.[0] ?? event.touches?.[0] ?? event;
            const blankPointerPoint = event => {
                const point = touchPointForBlankPointer(event);
                if (!point) return null;
                return {
                    x: point.screenX ?? point.clientX ?? null,
                    y: point.screenY ?? point.clientY ?? null,
                };
            };
            const clearPendingBlankPointerTap = () => {
                pendingBlankPointerTap = null;
            };
            const shouldSuppressSyntheticMouseBlankTap = (event) => {
                const lastTouchTap = lastPostedBlankTouchTap || lastBlankTouchEnd;
                if (event.type !== 'mousedown') {
                    return false;
                }
                if (event.sourceCapabilities?.firesTouchEvents === true) {
                    lastPostedBlankTouchTap = null;
                    lastBlankTouchEnd = null;
                    return true;
                }
                if (!lastTouchTap) {
                    return false;
                }
                lastPostedBlankTouchTap = null;
                lastBlankTouchEnd = null;
                const point = blankPointerPoint(event);
                if (!point || point.x === null || point.y === null) {
                    return true;
                }
                const dx = point.x - lastTouchTap.x;
                const dy = point.y - lastTouchTap.y;
                const shouldSuppress =
                    (dx * dx + dy * dy) <= (manabiSyntheticTouchMouseDistanceThreshold * manabiSyntheticTouchMouseDistanceThreshold);
                return shouldSuppress;
            };
            const blankPointerMovedPastTapThreshold = (event, pending) => {
                const point = touchPointForBlankPointer(event);
                const dx = (point?.screenX ?? point?.clientX ?? pending.startX) - pending.startX;
                const dy = (point?.screenY ?? point?.clientY ?? pending.startY) - pending.startY;
                return (dx * dx + dy * dy) > (manabiBlankNavigationMoveThreshold * manabiBlankNavigationMoveThreshold);
            };
            const closestSegmentForElement = element => {
                if (!element) return null;
                const targetElement = element?.nodeType === 1 ? element : element?.parentElement;
                return targetElement?.closest?.('m-m, .m-m') ?? null;
            };
            const segmentTargetForBlankPointerEvent = (event) => {
                const directSegment = closestSegmentForElement(event.target);
                if (directSegment) return directSegment;
                for (const pathElement of event.composedPath?.() || []) {
                    const pathSegment = closestSegmentForElement(pathElement);
                    if (pathSegment) return pathSegment;
                }
                return null;
            };
            const postContentDocumentBlankPointerTap = (event, source, touchstartAtMs = Date.now()) => {
                if (this.view?.renderer?.pageTurnPreviewActive === true
                    || (Date.now() - this.#lastSlidePreviewEndedAtMs) < 350
                    || (Date.now() - (doc.__manabiBlankTouchEndHandledAtMs || 0)) < 150) {
                    return;
                }
                const target = event.target;
                const targetElement = target?.nodeType === 1 ? target : target?.parentElement;
                const excludedTarget = targetElement?.closest?.('a, button, input, textarea, select, [role="button"], [contenteditable="true"], m-m, m-s, m-t, .m-m, .m-sentence, ruby, rt');
                const point = touchPointForBlankPointer(event);
                const segmentTarget = segmentTargetForBlankPointerEvent(event);
                if (segmentTarget) {
                    return;
                }
                if (shouldSuppressSyntheticMouseBlankTap(event)) {
                    return;
                }
                if (excludedTarget) {
                    return;
                }
                const eventKey = [
                    source,
                    event.type,
                    touchstartAtMs,
                    Math.round(point?.screenX ?? point?.clientX ?? -1),
                    Math.round(point?.screenY ?? point?.clientY ?? -1),
                ].join(':');
                if (doc.__manabiLastBlankPointerPostKey !== eventKey) {
                    doc.__manabiLastBlankPointerPostKey = eventKey;
                    if (event.type === 'touchend') {
                        doc.__manabiBlankTouchEndHandledAtMs = Date.now();
                    }
                    const ebookNavigationHidden =
                        globalThis.reader?.navHUD?.hideNavigationDueToScroll === true
                        || doc?.body?.__manabiNavigationHiddenDueToScroll === true
                        || doc?.body?.classList?.contains?.('nav-hidden-due-to-scroll') === true;
                    if (event.type === 'touchend' && point) {
                        const blankX = point.screenX ?? point.clientX ?? null;
                        const blankY = point.screenY ?? point.clientY ?? null;
                        lastPostedBlankTouchTap = blankX !== null && blankY !== null
                            ? { x: blankX, y: blankY }
                            : null;
                        globalThis.__manabiPendingContentDocumentBlankNavigationEcho = lastPostedBlankTouchTap
                            ? { ...lastPostedBlankTouchTap, source, touchstartAtMs }
                            : null;
                    } else {
                        globalThis.__manabiPendingContentDocumentBlankNavigationEcho = null;
                    }
                    postViewerTouchStart({
                        touchedEntryWithElementId: null,
                        wasAlreadySelected: false,
                        touchstartAtMs,
                        touchstartEventType: event.type,
                        ebookNavigationHidden,
                        source,
                    });
                }
            };
            const handleBlankPointerTouchStart = (event) => {
                const target = event.target;
                const targetElement = target?.nodeType === 1 ? target : target?.parentElement;
                const excludedTarget = targetElement?.closest?.('a, button, input, textarea, select, [role="button"], [contenteditable="true"], m-m, m-s, m-t, .m-m, .m-sentence, ruby, rt');
                const startSegment = segmentTargetForBlankPointerEvent(event);
                if (excludedTarget && !startSegment) {
                    clearPendingBlankPointerTap();
                    return;
                }
                const point = touchPointForBlankPointer(event);
                pendingBlankPointerTap = point
                    ? {
                        startX: point.screenX ?? point.clientX,
                        startY: point.screenY ?? point.clientY,
                        startAtMs: Date.now(),
                    }
                    : null;
            };
            const handleBlankPointerTouchMove = (event) => {
                const pending = pendingBlankPointerTap;
                if (!pending) return;
                if (blankPointerMovedPastTapThreshold(event, pending)) {
                    clearPendingBlankPointerTap();
                }
            };
            const handleBlankPointerTouchEnd = (event) => {
                const pending = pendingBlankPointerTap;
                clearPendingBlankPointerTap();
                if (!pending || event.type === 'touchcancel') {
                    return;
                }
                if (blankPointerMovedPastTapThreshold(event, pending)) {
                    return;
                }
                const point = blankPointerPoint(event);
                const endX = point?.screenX ?? point?.clientX ?? null;
                const endY = point?.screenY ?? point?.clientY ?? null;
                lastBlankTouchEnd = endX !== null && endY !== null
                    ? { x: endX, y: endY }
                    : null;
                postContentDocumentBlankPointerTap(event, 'content-document.blank', pending.startAtMs);
            };
            const handleBlankPointerMouseDown = (event) => {
                postContentDocumentBlankPointerTap(event, 'content-document.blank.mouse');
            };
            this.#listenInDocumentScope(scope, doc, 'touchstart', handleBlankPointerTouchStart, { passive: true, capture: true });
            this.#listenInDocumentScope(scope, doc, 'touchmove', handleBlankPointerTouchMove, { passive: true, capture: true });
            this.#listenInDocumentScope(scope, doc, 'touchend', handleBlankPointerTouchEnd, { passive: true, capture: true });
            this.#listenInDocumentScope(scope, doc, 'touchcancel', handleBlankPointerTouchEnd, { passive: true, capture: true });
            this.#listenInDocumentScope(scope, doc, 'mousedown', handleBlankPointerMouseDown, { passive: true, capture: true });
        }
        const restorePositionTrackingCleanup = installRestorePositionSaveUserInputTracking(
            doc,
            'reader-document'
        );
        if (typeof restorePositionTrackingCleanup === 'function') {
            scope.cleanups.add(restorePositionTrackingCleanup);
        }
    }
    #onDocumentCommitted({ detail = {} } = {}) {
        const scope = detail.doc ? this.#documentScopes.get(detail.doc) : null;
        if (!scope) return;
        this.#commitDocumentScope(scope, 'document-committed');
    }
    #onDocumentUnload({ detail = {} } = {}) {
        this.#releaseDocumentScope(
            detail.doc,
            detail.reason ?? 'document-unload'
        );
    }

    #resetSideNavChevrons() {
        // Remove visible class & reset opacity immediately
        const leftIcon = document.querySelector('#btn-scroll-left .icon');
        const rightIcon = document.querySelector('#btn-scroll-right .icon');
        [
            { icon: leftIcon, key: 'l' },
            { icon: rightIcon, key: 'r' },
        ].forEach(({ icon, key }) => {
            if (!icon) {
                return;
            }
            this.#resetSideNavChevronAnimation(icon, key);
            icon.classList.remove('chevron-visible');
            icon.classList.remove('chevron-swipe-fade');
            icon.style.opacity = '';
            icon.style.visibility = '';
            this.#chevronOpacityState[key] = 'hidden';
        });
    }

    #refreshBookPositionObservation() {
        if (!this.#bookPositionRefreshNeeded || this.#closed
            || globalThis.reader !== this || this.hasLoadedLastPosition !== true
            || globalThis.__manabiRestoreInProgress === true) return;
        const producerOwner = this.#captureProducerEvidence();
        const content = getPrimaryRendererContent(this.view?.renderer);
        const doc = content?.doc ?? content?.document ?? null;
        const bookEvent = this.bookReadingRuntime?.captureEvent(doc) ?? null;
        if (!producerOwner || !bookEvent) return;
        this.#bookPositionRefreshNeeded = false;
        // Capture a new observation, never a withheld relocation. Restore's
        // user-input guard still prevents all saved-position writes.
        // Readiness must not replace a user turn in either debounce slot.
        this.#dispatchConfirmedPageTurnProgress({ bookEvent, producerOwner, observationOnly: true });
    }
    #resumeConfirmedTurnAfterChapterAdmission() {
        const pending = this.#confirmedTurnAwaitingChapter;
        if (!pending) return;
        const runtime = this.bookReadingRuntime;
        const content = getPrimaryRendererContent(this.view?.renderer);
        const doc = content?.doc ?? content?.document ?? null;
        if (!this.#isRendererLifecycleCurrent(pending.lifecycleGeneration, pending.renderer)
            || globalThis.reader !== this || doc !== pending.document
            || (pending.origin.relocationID && (runtime !== pending.origin.runtime
                || this.view?.lastLocation?.relocationID !== pending.origin.relocationID))
            || runtime?.state.locationRevision !== pending.locationRevision
            || runtime?.state.accountPresentation !== pending.origin.accountPresentation
            || !readerArticleProducerOwnerIsCurrent(pending.producerOwner)
            || this.hasLoadedLastPosition !== true
            || globalThis.__manabiRestoreInProgress === true
            || globalThis.__manabiRequireUserInputBeforePositionSave === true) {
            this.#confirmedTurnAwaitingChapter = null;
            return;
        }
        const bookEvent = runtime.captureEvent(doc);
        if (!bookEvent) return;
        this.#confirmedTurnAwaitingChapter = null;
        const scope = bookEvent.scope, origin = pending.origin.scope;
        if (scope.articleProgressID !== origin.articleProgressID
            || scope.articleEpochID !== origin.articleEpochID
            || (scope.chapterKey === origin.chapterKey
                && scope.chapterEpochID !== origin.chapterEpochID)) return;
        // The continuation owns only the exact selection and original authority.
        // Read current location now; never grant or replay a withheld payload.
        if (pending.origin.relocationID) {
            this.#dispatchConfirmedPageTurnProgress({
                bookEvent, producerOwner: pending.producerOwner, confirmedJump: true,
            });
        } else {
            this.#publishConfirmedPageTurnProgress({ bookEvent, producerOwner: pending.producerOwner });
        }
    }
    #postConfirmedPageTurnProgress = (
        producerOwner = this.#captureProducerEvidence(), turnOrigin = null
    ) => {
        globalThis.__manabiRestoreDebugLog?.('ebook.confirmedProgress.turn', {
            hasBookScope: !!turnOrigin?.scope, ownerCurrent: readerArticleProducerOwnerIsCurrent(producerOwner),
            locationRevision: this.bookReadingRuntime?.state.locationRevision ?? null,
        });
        if (turnOrigin && (!this.#isRendererLifecycleCurrent(
                turnOrigin.lifecycleGeneration, turnOrigin.renderer)
            || this.bookReadingRuntime?.state.accountPresentation !== turnOrigin.accountPresentation
            || !readerArticleProducerOwnerIsCurrent(producerOwner))) return;
        const content = getPrimaryRendererContent(this.view?.renderer);
        const doc = content?.doc ?? content?.document ?? null;
        const bookEvent = this.bookReadingRuntime?.captureEvent(doc) ?? null;
        if (!bookEvent && this.bookReadingRuntime && turnOrigin
            && readerArticleProducerOwnerIsCurrent(producerOwner)
            && this.hasLoadedLastPosition === true
            && globalThis.__manabiRestoreInProgress !== true
            && globalThis.__manabiRequireUserInputBeforePositionSave !== true) {
            this.#confirmedTurnAwaitingChapter = {
                producerOwner, origin: turnOrigin,
                lifecycleGeneration: this.#lifecycleGeneration,
                renderer: this.view?.renderer, document: doc,
                locationRevision: this.bookReadingRuntime.state.locationRevision,
            };
            return;
        }
        this.#publishConfirmedPageTurnProgress({ bookEvent, producerOwner });
    }
    #publishConfirmedPageTurnProgress = debounce(message => {
        this.#dispatchConfirmedPageTurnProgress(message);
    }, 0)
    #dispatchConfirmedPageTurnProgress = ({ bookEvent, producerOwner, observationOnly = false, confirmedJump = false }) => {
        if (this.bookReadingRuntime && !this.bookReadingRuntime.isEventCurrent(bookEvent)) {
            globalThis.__manabiRestoreDebugLog?.('ebook.confirmedProgress.rejected', {
                reason: 'book-event', hasBookScope: !!bookEvent?.scope,
                capturedRevision: bookEvent?.locationRevision ?? null,
                currentRevision: this.bookReadingRuntime.state.locationRevision,
            });
            return;
        }
        const location = this.view?.lastLocation ?? null;
        const sectionIndex = typeof location?.sectionIndex === 'number'
            ? location.sectionIndex
            : (typeof location?.index === 'number' ? location.index : null);
        const content = getPrimaryRendererContent(this.view?.renderer);
        const doc = content?.doc ?? content?.document ?? null;
        const currentDocumentURL = doc?.location?.href ?? null;
        const currentSectionIndex = typeof content?.index === 'number'
            ? content.index
            : (typeof this.view?.renderer?.currentIndex === 'number'
                ? this.view.renderer.currentIndex
                : null);
        const sectionBaseCFI = this.view?.book?.sections?.[sectionIndex]?.cfi ?? null;
        const rendererPage = this.navHUD?.rendererTextPage;
        const localSectionIndex = rendererPage != null ? rendererPage - 1 : null;
        const rendererTotal = typeof this.navHUD?.rendererPageSnapshot?.total === 'number'
            ? this.navHUD.rendererPageSnapshot.total
            : null;
        const decision = confirmedPageTurnProgressDecision({
            closed: this.#closed,
            hasLoadedLastPosition: this.hasLoadedLastPosition === true,
            restoreInProgress: globalThis.__manabiRestoreInProgress === true,
            requiresUserInput: !observationOnly
                && globalThis.__manabiRequireUserInputBeforePositionSave === true,
            location: location && (observationOnly || confirmedJump)
                ? { ...location, reason: observationOnly ? 'current-location-observation' : 'navigation' }
                : location,
            currentDocumentURL,
            currentSectionIndex,
            sectionBaseCFI,
            rendererLocalName: this.view?.renderer?.localName ?? null,
            localSectionIndex,
            rendererTotal,
            priorObservation: this.lastCFIPersistenceObservation,
            cfiAlreadyUnstable: this.unstableCFIs.has(location?.cfi),
        });
        if (!decision.shouldPost) {
            globalThis.__manabiRestoreDebugLog?.('ebook.confirmedProgress.rejected', {
                reason: decision.reason,
                hasProducerOwner: !!producerOwner,
                hasBookScope: !!bookEvent?.scope,
                locationRevision: bookEvent?.locationRevision ?? null,
            });
            return;
        }
        // A readiness observation must not replace a pending durable page-turn
        // delivery in that path's debounce slot.
        const postProgress = observationOnly
            ? this.#dispatchUpdateReadingProgressMessage
            : this.#postUpdateReadingProgressMessage;
        postProgress({
            bookEvent,
            producerOwner,
            observationOnly,
            fraction: decision.fraction,
            cfi: decision.persistedLocator,
            reason: decision.progressReason,
            relocationID: location?.relocationID,
            forwardPageTurn: !observationOnly && isForwardEbookPageTurn(location),
            currentPageNumber:
                typeof this.navHUD?.rendererPageSnapshot?.current === 'number'
                    ? this.navHUD.rendererPageSnapshot.current
                    : null,
            totalPages:
                typeof this.navHUD?.rendererPageSnapshot?.total === 'number'
                    ? this.navHUD.rendererPageSnapshot.total
                    : null,
            sectionIndex: decision.sectionIndex,
            expectedDocumentURL: decision.currentDocumentURL,
            expectedSectionIndex: decision.sectionIndex,
            expectedLocationCFI: decision.cfi,
            expectedLocationFraction: decision.fraction,
        });
        if (!observationOnly) {
            if (decision.markCFIUnstable) this.unstableCFIs.add(decision.cfi);
            this.lastCFIPersistenceObservation = decision.nextObservation;
        }
    }

    #deferredPageProgress = null;
    // Discrete turns and sync jumps can be followed by immediate dismissal.
    // Preserve the scroll debounce, but retire its older message on a turn.
    #postUpdateReadingProgressMessage = message => {
        if (message.reason === 'scroll' && !message.relocationID?.startsWith?.('kosync-')) {
            this.#debouncedReadingProgress(message);
            return;
        }
        this.#debouncedReadingProgress.cancel();
        this.#deliverReadingProgress(message);
    }
    #debouncedReadingProgress = debounce(message => this.#deliverReadingProgress(message), 400)
    #deliverReadingProgress = message => {
        // A neighbor snapshot can straddle the save timer. Read visibility
        // only on the restored page, using the original event and owner.
        const renderer = this.view?.renderer;
        if (!this.#closed && renderer?.snapshotPeekActive === true) {
            this.#deferredPageProgress = { renderer, sequence: this.#relocateSequence, message };
            return;
        }
        this.#deferredPageProgress = null;
        this.#dispatchUpdateReadingProgressMessage(message);
    }
    #dispatchUpdateReadingProgressMessage = ({
        forwardPageTurn = false,
        fraction,
        cfi,
        reason,
        relocationID,
        currentPageNumber,
        totalPages,
        sectionIndex,
        expectedDocumentURL = null,
        expectedSectionIndex = null,
        expectedLocationCFI = null,
        expectedLocationFraction = null,
        bookEvent = null,
        producerOwner = null,
        observationOnly = false,
    }) => {
        if (
            this.#closed
            || this.hasLoadedLastPosition !== true
            || globalThis.__manabiRestoreInProgress === true
            || (!observationOnly && (globalThis.__manabiSuppressNextRestoreRelocateSave === true
                || globalThis.__manabiRequireUserInputBeforePositionSave === true))
        ) {
            globalThis.__manabiRestoreDebugLog?.('ebook.updateReadingProgress.rejected', {
                stage: 'restore-save-admission',
                closed: this.#closed,
                hasLoadedLastPosition: this.hasLoadedLastPosition === true,
                restoreInProgress: globalThis.__manabiRestoreInProgress === true,
                suppressNextSave: globalThis.__manabiSuppressNextRestoreRelocateSave === true,
                requiresUserInput: globalThis.__manabiRequireUserInputBeforePositionSave === true,
            });
            return;
        }
        let mainDocumentURL = (window.location != window.parent.location) ? document.referrer : document.location.href
        const content = getPrimaryRendererContent(this.view?.renderer);
        const doc = content?.doc || content?.document || null;
        const currentDocumentURL = doc?.location?.href ?? null;
        const currentSectionIndex = typeof content?.index === 'number'
            ? content.index
            : (typeof this.view?.renderer?.currentIndex === 'number'
                ? this.view.renderer.currentIndex
                : null);
        const documentMismatch = typeof expectedDocumentURL === 'string'
            && expectedDocumentURL.length > 0
            && currentDocumentURL !== expectedDocumentURL;
        const sectionMismatch = typeof expectedSectionIndex === 'number'
            && typeof currentSectionIndex === 'number'
            && currentSectionIndex !== expectedSectionIndex;
        const currentLocation = this.view?.lastLocation ?? null;
        const locationCFIMismatch = typeof expectedLocationCFI === 'string'
            && currentLocation?.cfi !== expectedLocationCFI;
        const locationFractionMismatch = Number.isFinite(expectedLocationFraction)
            && currentLocation?.fraction !== expectedLocationFraction;
        if (
            documentMismatch
            || sectionMismatch
            || locationCFIMismatch
            || locationFractionMismatch
        ) {
            globalThis.__manabiRestoreDebugLog?.('ebook.updateReadingProgress.rejected', {
                stage: 'location', documentMismatch, sectionMismatch,
                locationCFIMismatch, locationFractionMismatch,
            });
            return;
        }
        if (this.view?.renderer?.snapshotPeekActive === true) {
            if (observationOnly) {
                this.#bookPositionRefreshNeeded = true;
            }
            return;
        }
        const visibleRange = isDocumentLike(doc) ? this.#visibleRangeForDocument(doc) : null;
        const visibleSnapshot = this.visiblePageSegmentSnapshot;
        const visibleSegmentsResult = isDocumentLike(doc)
            && visibleSnapshot
            && visibleSnapshot.generation === this.visiblePageCollectionGeneration
            && visibleSnapshot.doc === doc
            && visibleSnapshot.visibleRange === visibleRange
            ? visibleSnapshot.result
            : null;
        const visibleJapaneseTextState = getVisibleJapaneseTextStateForRenderer(
            this.view?.renderer,
            visibleRange,
            visibleSegmentsResult
        );
        globalThis.__manabiRestoreDebugLog?.('ebook.updateReadingProgress.post', {
            reason,
            fraction: Number.isFinite(fraction) ? safeRound(fraction, 6) : null,
            cfiLength: typeof cfi === 'string' ? cfi.length : 0,
            currentPageNumber,
            totalPages,
            sectionIndex,
            hasVisibleJapaneseText: visibleJapaneseTextState.hasVisibleJapaneseText,
            visibleSegmentCount: visibleJapaneseTextState.visibleSegmentCount,
            observedSegmentCount: visibleJapaneseTextState.observedSegmentCount,
            hasLoadedLastPosition: this.hasLoadedLastPosition === true,
            restoreInProgress: globalThis.__manabiRestoreInProgress === true,
            suppressNextSave: globalThis.__manabiSuppressNextRestoreRelocateSave === true,
            requireUserInputBeforeSave: globalThis.__manabiRequireUserInputBeforePositionSave === true,
            expectedDocumentURL,
            expectedSectionIndex,
            currentDocumentURL,
            currentSectionIndex,
        });
        if (this.bookEndcap?.visible) {
            globalThis.__manabiRestoreDebugLog?.('ebook.updateReadingProgress.rejected', { stage: 'endcap' });
            return;
        }
        if (this.bookReadingRuntime && !this.bookReadingRuntime.isEventCurrent(bookEvent)) {
            globalThis.__manabiRestoreDebugLog?.('ebook.updateReadingProgress.rejected', {
                stage: 'book-event', hasBookScope: !!bookEvent?.scope,
                capturedRevision: bookEvent?.locationRevision ?? null,
                currentRevision: this.bookReadingRuntime.state.locationRevision,
            });
            return;
        }
        const progressMessage = carryReaderArticleProducerOwner({
            ebookLocationObservationOnly: observationOnly,
            // Carry the originating relocation through the debounce. A new user turn
            // may already be visible when native persistence finishes.
            koSyncRelocation: typeof relocationID === 'string' && relocationID.startsWith('kosync-'),
            koSyncCommitID: typeof relocationID === 'string' && relocationID.startsWith('kosync-')
                ? relocationID.slice('kosync-'.length) : null,
            bookResetRelocation: typeof relocationID === 'string' && relocationID.startsWith('book-reset-'),
            forwardPageTurn,
            bookReadingScope: bookEvent?.scope ?? null,
            pageURL: currentDocumentURL,
            fractionalCompletion: fraction,
            cfi: cfi,
            reason: reason,
            mainDocumentURL: mainDocumentURL,
            documentStartedAtMs: readerDocumentStartedAtMs(),
            currentPageNumber: currentPageNumber,
            totalPages: totalPages,
            sectionIndex: sectionIndex,
            hasVisibleJapaneseText:
                visibleJapaneseTextState.hasVisibleJapaneseText,
            visibleSegmentCount: visibleJapaneseTextState.visibleSegmentCount,
            observedSegmentCount: visibleJapaneseTextState.observedSegmentCount,
        }, producerOwner);
        if (!progressMessage) {
            globalThis.__manabiRestoreDebugLog?.('ebook.updateReadingProgress.rejected', {
                stage: 'producer-owner', hasProducerOwner: !!producerOwner,
            });
            return;
        }
        globalThis.__manabiRestoreDebugLog?.('ebook.updateReadingProgress.dispatch', {
            observationOnly, reason, hasProducerOwner: !!producerOwner, hasBookScope: !!bookEvent?.scope,
            locationRevision: bookEvent?.locationRevision ?? null, sectionIndex,
        });
        window.webkit.messageHandlers.updateReadingProgress.postMessage(progressMessage)
    }

    #paintNativePageTurn(doc, sourceHidden, reason, hydratePage) {
        // UI chrome is already at its destination. Stage learning paint
        // independently so hydration cannot expose the final colors early.
        const body = doc?.body ?? null;
        const docWin = doc?.defaultView ?? null;
        const nextHiddenValue = this.#liveNavigationHiddenState();
        const previousBodyHidden = typeof body?.__manabiPendingEbookNavigationTransition?.fromHidden === 'boolean'
            ? body.__manabiPendingEbookNavigationTransition.fromHidden
            : sourceHidden;
        const effectiveFromHidden = typeof this.#pendingNativeChainedSourceNavHidden === 'boolean'
            ? this.#pendingNativeChainedSourceNavHidden
            : previousBodyHidden;
        const inheritedPeekTransition = this.#snapshotPeekSavedTransitionSuppressed;
        if (typeof inheritedPeekTransition === 'boolean') {
            this.#snapshotPeekSavedTransitionSuppressed = null;
        }
        if (body) {
            body.__manabiPendingEbookNavigationTransition = null;
            body.__manabiPreviousNavigationHiddenDueToScroll = nextHiddenValue;
            body.__manabiNavigationHiddenDueToScroll = nextHiddenValue;
        }
        const staged = this.stageNativeSlideHighlights(doc, effectiveFromHidden, nextHiddenValue);
        const clearedPendingSlideHighlights = !staged && this.#pendingSlideHighlights != null
            ? this.clearPendingSlideHighlights(doc, nextHiddenValue)
            : false;
        const needsNavPaintTransitionSuppression = previousBodyHidden !== nextHiddenValue
            || effectiveFromHidden !== nextHiddenValue
            || clearedPendingSlideHighlights
            || typeof inheritedPeekTransition === 'boolean'
            || document.documentElement?.classList?.contains?.('mnb-snapshot-peek-no-transition') === true;
        let previousTransitionSuppressed = typeof inheritedPeekTransition === 'boolean'
            ? inheritedPeekTransition
            : (clearedPendingSlideHighlights ? false : null);
        if (!staged && needsNavPaintTransitionSuppression) {
            const preRefresh = docWin?.manabi_refreshEbookTrackingPaintNavigationState?.(nextHiddenValue, {
                source: `native-slide-commit.${reason ?? 'unknown'}`,
                suppressTransition: true,
                cancelTransitionStage: true,
            });
            if (previousTransitionSuppressed === null && typeof preRefresh?.previousTransitionSuppressed === 'boolean') {
                previousTransitionSuppressed = preRefresh.previousTransitionSuppressed;
            }
        }
        const relocatedVisibleSegmentsResult = hydratePage();
        const didChangeReadMarkerAttr = isDocumentLike(doc)
            ? this.#syncNativeSlideRelocateReadMarker(doc, relocatedVisibleSegmentsResult, reason, { flushLayout: true })
            : false;
        if (!staged && needsNavPaintTransitionSuppression) {
            docWin?.manabi_refreshEbookTrackingPaintNavigationState?.(nextHiddenValue, {
                source: `native-slide-commit.post-hydrate.${reason ?? 'unknown'}`,
                suppressTransition: true,
            });
        }
        return this.#waitForAnimationFrames((needsNavPaintTransitionSuppression || didChangeReadMarkerAttr) ? 2 : 1).then(() => {
            if (!staged) {
                this.#restoreNativeSlideTransitionSuppression(
                    doc, previousTransitionSuppressed, `native-slide-commit.restore-flag.${reason ?? 'unknown'}`
                );
            }
            if (!this.#closed && this.view?.renderer?.snapshotPeekActive !== true
                && doc === getPrimaryRendererContent(this.view?.renderer)?.doc) {
                document.documentElement?.classList?.remove?.('mnb-snapshot-peek-no-transition');
            }
            if (!this.#closed) {
                this.#postNativeSlideStateReady(`relocate.hydrated:${reason ?? 'unknown'}`);
            }
        });
    }

    #schedulePageTurnPaint(relocateVisibleTargetGeneration, reason, hydratePage) {
        const scheduleVisibleTargetCollection =
            typeof scheduleAfterNextFrame === 'function'
                ? scheduleAfterNextFrame
                : (typeof scheduleNextFrame === 'function'
                    ? scheduleNextFrame
                    : (callback) => callback());
        scheduleVisibleTargetCollection(() => {
            if (relocateVisibleTargetGeneration !== this.visiblePageCollectionGeneration) {
                return;
            }
            const doc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
            const body = doc?.body ?? null;
            const pendingNavigationTransition = body?.__manabiPendingEbookNavigationTransition ?? null;
            hydratePage();
            pendingNavigationTransition?.commit?.();
            this.#postNativeSlideStateReady(`relocate.hydrated:${reason ?? 'unknown'}`);
        });
    }

    #syncNativeSlideRelocateReadMarker(doc, visibleSegmentsResult, reason, { flushLayout = false } = {}) {
        const previousReadMarkerAttr = document.body?.getAttribute?.('data-page-read-marker-read') === 'true';
        void this.#ensureVisiblePageTrackingState(
            `relocate:native-slide-commit.${reason ?? 'unknown'}`,
            doc
        ).catch(() => {});
        if (this.pageTrackingStatesGeneration !== this.visiblePageCollectionGeneration && document.body?.setAttribute) {
            const fallbackPageIsRead = !this.completionAction && this.bookEndcap?.visible !== true
                ? this.#isPeekVisibleSegmentsMarkedRead(doc, visibleSegmentsResult)
                : false;
            if (fallbackPageIsRead) {
                this.#syncPageReadMarkerGeometry(doc);
            }
            if (previousReadMarkerAttr !== fallbackPageIsRead) {
                document.body.setAttribute('data-page-read-marker-transition', 'instant');
                document.body.setAttribute('data-page-read-marker-read', fallbackPageIsRead ? 'true' : 'false');
                if (flushLayout) void document.body.offsetHeight;
            }
        }
        return (document.body?.getAttribute?.('data-page-read-marker-read') === 'true') !== previousReadMarkerAttr;
    }

    #paintNativeRelocation(relocatedDocument, relocatedVisibleSegmentsResult, liveHidden, reason) {
        const docWin = relocatedDocument.defaultView ?? null;
        this.#syncNativeSlideRelocateReadMarker(relocatedDocument, relocatedVisibleSegmentsResult, reason);
        const snapRefresh = docWin?.manabi_refreshEbookTrackingPaintNavigationState?.(liveHidden, {
            source: `native-slide-commit.non-page.${reason ?? 'unknown'}`,
            suppressTransition: true,
        });
        const previousTransitionSuppressed = typeof snapRefresh?.previousTransitionSuppressed === 'boolean'
            ? snapRefresh.previousTransitionSuppressed
            : null;
        const restoreSuppression = () => this.#restoreNativeSlideTransitionSuppression(
            relocatedDocument, previousTransitionSuppressed, `native-slide-commit.non-page.restore-flag.${reason ?? 'unknown'}`
        );
        if ((snapRefresh?.mutatedCount ?? 0) > 0 && typeof previousTransitionSuppressed === 'boolean') {
            return this.#waitForAnimationFrames(2).then(restoreSuppression);
        }
        restoreSuppression();
    }

    async #onRelocate({
        detail
    }) {
        if (this.#closed || this.view?.renderer?.snapshotPeekActive === true) return;
        const koSyncRelocation = typeof detail?.relocationID === 'string'
            && detail.relocationID.startsWith('kosync-');
        // Only the renderer's actual destination may release the restore guard.
        if (koSyncRelocation) markRestorePositionSaveUserInput('kosync-pull');
        this.#syncSidebarChapter();
        this.#confirmedTurnAwaitingChapter = null;
        const origin = koSyncRelocation && this.#koSyncOrigin?.relocationID === detail.relocationID
            ? this.#koSyncOrigin : null;
        const producerOwner = origin ? origin.producerOwner : this.#captureProducerEvidence();
        this.bookReadingRuntime?.updateLocation(true);
        const eventContent = getPrimaryRendererContent(this.view?.renderer);
        const bookEvent = this.bookReadingRuntime?.captureEvent(eventContent?.doc ?? eventContent?.document) ?? null;
        if (this.bookReadingRuntime && !bookEvent && !this.bookEndcap?.visible) {
            this.#bookPositionRefreshNeeded = true;
            // A cross-chapter pull can arrive before native publishes the new scope.
            // Keep the initiating authority and destination through that admission.
            if (origin && origin.runtime === this.bookReadingRuntime) {
                this.#postConfirmedPageTurnProgress(producerOwner, origin);
            }
        }
        globalThis.__manabiRestoreDebugLog?.('ebook.relocate.progressAdmission', {
            reason: detail?.reason ?? null,
            hasProducerOwner: !!producerOwner, hasBookScope: !!bookEvent?.scope,
            locationRevision: this.bookReadingRuntime?.state.locationRevision ?? null,
            hasLoadedLastPosition: this.hasLoadedLastPosition === true,
            restoreInProgress: globalThis.__manabiRestoreInProgress === true,
            suppressNextSave: globalThis.__manabiSuppressNextRestoreRelocateSave === true,
            requiresUserInput: globalThis.__manabiRequireUserInputBeforePositionSave === true,
        });
        this.#deferredPageProgress = null;
        const relocateSequence = ++this.#relocateSequence;
        const lifecycleGeneration = this.#lifecycleGeneration;
        // A peek can start at any await after relocation withdraws the
        // old control. Leave sampling to peek completion if it interrupts
        // this relocation, but never enqueue work for a superseded one.
        const canContinueRelocate = () => this.#isLifecycleCurrent(lifecycleGeneration)
            && relocateSequence === this.#relocateSequence
            && !this.#deferPageTrackingDuringPeek();
        const {
            fraction,
            location,
            cfi,
            reason
        } = detail
        const previousVisiblePageSegmentSnapshot = this.visiblePageSegmentSnapshot
            ?? this.lastInvalidatedVisiblePageSegmentSnapshot
            ?? null;
        this.#invalidateVisiblePageSegmentSnapshot('renderer.relocate');
        requestLookupCloseForPageMotion('renderer.relocate', {
            reason: reason ?? null,
            fraction: safeRound(fraction),
            currentLocation: location?.current ?? null,
            totalLocation: location?.total ?? null,
        });
        this.#publishCurrentContentPage(
            `relocate:${reason ?? 'unknown'}`
        );
        // Update subscription preview-page state synchronously BEFORE hydrating
        // visible tracking statuses so turning off page 1 never paints page 2
        // with stale preview-page highlights from page 1.
        const earlySlideMetrics = this.view?.renderer?.settledSlideMetricsSnapshot ?? null;
        const earlyRendererPage = Number.isFinite(earlySlideMetrics?.page)
            ? Math.round(earlySlideMetrics.page)
            : (Number.isFinite(this.view?.renderer?.page) ? Math.round(this.view.renderer.page) : null);
        if (earlyRendererPage != null && earlyRendererPage >= 1) {
            this.#updateEbookSubscriptionPreviewPageState({
                localSectionIndex: earlyRendererPage - 1,
            });
        }
        // Capture ownership before the first lookup pass, while the native
        // commit is still active. Its paint pass can resume after an await.
        const isNativeSlideCommit = this.view?.renderer?.nativeSlideCommitActive === true;
        let relocatedVisibleSegmentsResult = null;
        const collectRelocatedVisibleTargets = ({
            collectionMode = null,
            postLookupTargets = true,
            hydrateStatuses = true,
            hydrateSynchronously = null,
            prepareLookupIndex = true,
            includeClientRects = reason !== 'page',
            markerReason = 'visible-targets',
        } = {}) => {
            const isPageRelocate = reason === 'page';
            const pageTurnHydrationOptions = {
                synchronous: hydrateSynchronously === null ? !isPageRelocate : hydrateSynchronously === true,
                adjacentSegmentCount: isNativeSlideCommit ? 0 : undefined,
                allowPartialTrackedWords: isPageRelocate,
                // The relocated visible page is hydrated in the transition's
                // previous state before commit. Retaining older pages only
                // grows the animated paint set and makes offscreen highlights
                // composite on every later navigation change.
                retainHiddenEbookStatusClasses: false,
            };
            if (relocatedVisibleSegmentsResult) {
                if (relocatedVisibleSegmentsResult && hydrateStatuses) {
                    try {
                        const doc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
                        if (isDocumentLike(doc)) {
                            if (postLookupTargets) {
                                const postedTargetCount = this.#postVisiblePageLookupTargets(
                                    doc,
                                    relocatedVisibleSegmentsResult,
                                    `relocate.${markerReason}:${reason ?? 'unknown'}`,
                                    true
                                );
                                if (postedTargetCount !== null) {
                                    relocatedVisibleSegmentsResult.nativeLookupTargetCount = postedTargetCount;
                                }
                            }
                            this.#hydrateVisiblePageTracking(
                                doc,
                                relocatedVisibleSegmentsResult,
                                `relocate.${markerReason}:${reason ?? 'unknown'}`,
                                true,
                                pageTurnHydrationOptions
                            );
                        }
                    } catch (error) {
                        console.error(error);
                    }
                }
                return relocatedVisibleSegmentsResult;
            }
            try {
                const doc = getPrimaryRendererContent(this.view?.renderer)?.doc ?? null;
                if (!isDocumentLike(doc)) {
                    return null;
                }
                const visibleRange = detail?.range?.commonAncestorContainer?.ownerDocument === doc
                    || detail?.range?.startContainer?.ownerDocument === doc
                    || detail?.range?.endContainer?.ownerDocument === doc
                    ? detail.range
                    : visibleRangeForNavigationHUDDocument(this.navHUD, doc);
                const pageTurnDirection = typeof detail?.pageTurnDirection === 'string'
                    ? detail.pageTurnDirection.toLowerCase()
                    : null;
                const sentinelSeedSegmentNodes = reason === 'page'
                    ? pageTurnSentinelSegmentSeedNodes(doc, detail?.visibleSentinelIDs, 8)
                    : null;
                const useOrderedDocumentWindow =
                    reason === 'page'
                    && (!sentinelSeedSegmentNodes || sentinelSeedSegmentNodes.length === 0);
                const seedSegmentNodes = sentinelSeedSegmentNodes?.length > 0 ? sentinelSeedSegmentNodes : null;
                const seedSegmentSource = sentinelSeedSegmentNodes?.length > 0
                    ? `page-turn-sentinel:${detail?.visibleSentinelIDs?.length ?? 0}`
                    : null;
                if (reason === 'page') {
                    manabiTimelineMark('relocate.visible-targets.seedDecision', {
                        reason,
                        pageTurnDirection,
                        visibleRangeSource: detail?.visibleRangeSource ?? null,
                        visibleSentinelIDCount: Array.isArray(detail?.visibleSentinelIDs) ? detail.visibleSentinelIDs.length : 0,
                        sentinelSeedCount: sentinelSeedSegmentNodes?.length ?? 0,
                        selectedSeedCount: seedSegmentNodes?.length ?? 0,
                        selectedSeedSource: seedSegmentSource,
                        useOrderedDocumentWindow,
                        previousSnapshotAvailable: previousVisiblePageSegmentSnapshot?.doc === doc,
                        previousVisibleSegmentCount: previousVisiblePageSegmentSnapshot?.result?.visibleSegments?.length ?? null,
                        previousSource: previousVisiblePageSegmentSnapshot?.result?.segmentCandidateSource ?? null,
                        rangeUsable: visibleRange?.commonAncestorContainer?.ownerDocument === doc
                            || visibleRange?.startContainer?.ownerDocument === doc
                            || visibleRange?.endContainer?.ownerDocument === doc,
                    });
                }
                relocatedVisibleSegmentsResult = this.visiblePageSegmentResult(
                    doc,
                    visibleRange,
                    `relocate.${markerReason}:${reason ?? 'unknown'}`,
                    {
                        collectionMode: collectionMode ?? (
                            reason === 'page' && hydrateStatuses
                                ? 'pageTurnStatusHydration'
                                : (reason === 'page' ? 'pageTurnLookupTargets' : null)
                        ),
                        postIfCached: false,
                        includeClientRects,
                        postLookupTargets,
                        prepareLookupIndex,
                        hydrateStatuses,
                        hydrateStatusesSynchronously: pageTurnHydrationOptions.synchronous,
                        hydrateAdjacentStatusSegmentCount: pageTurnHydrationOptions.adjacentSegmentCount,
                        hydrateAllowPartialTrackedWords: pageTurnHydrationOptions.allowPartialTrackedWords,
                        hydrateRetainHiddenEbookStatusClasses: pageTurnHydrationOptions.retainHiddenEbookStatusClasses,
                        seedSegmentNodes: useOrderedDocumentWindow ? null : seedSegmentNodes,
                        seedSegmentSource: useOrderedDocumentWindow ? null : seedSegmentSource,
                        useOrderedDocumentWindow,
                        includeLookupSurfaceText: reason !== 'page',
                    }
                );
                return relocatedVisibleSegmentsResult;
            } catch (error) {
                console.error(error);
                return null;
            }
        };
        const shouldDeferVisibleTargetCollection =
            reason === 'page'
            && document.body?.classList?.contains?.('loading') !== true;
        const relocateVisibleTargetGeneration = this.visiblePageCollectionGeneration;
        const isInitialLoadingRelocate = document.body?.classList?.contains?.('loading') === true;
        if (isInitialLoadingRelocate) {
            // Initial rendering only needs enough identity/geometry to prove that
            // content exists. Lookup-index preparation and tracking-status DOM
            // writes invalidate the just-columnized document and force another
            // full layout before the loading cover can paint. didDisplay schedules
            // that enrichment after the paint boundary.
            collectRelocatedVisibleTargets({
                collectionMode: 'initialRenderableProbe',
                postLookupTargets: false,
                hydrateStatuses: false,
                prepareLookupIndex: false,
                includeClientRects: false,
                markerReason: 'visible-content-initial',
            });
            // Foliate can deliver this relocate after didDisplay. In that order,
            // invalidation above cancels didDisplay's pending enrichment pass.
            // Re-arm the same deferred edge so loading/restore completion still
            // produces lookup targets and status paint after the first reveal.
            this.#scheduleNativeLookupHitTargetRefreshSettle('relocate.initial-render-ready');
        } else if (shouldDeferVisibleTargetCollection) {
            postNativeLookupPageTurnDisplayReady(`relocate:${reason ?? 'unknown'}`);
            manabiTimelineMark('relocate.visible-targets.immediateLookupOnly', {
                reason: reason ?? null,
                generation: relocateVisibleTargetGeneration,
                pageTurnDirection: detail?.pageTurnDirection ?? null,
            });
            collectRelocatedVisibleTargets({
                postLookupTargets: true,
                hydrateStatuses: false,
                markerReason: 'visible-targets-immediate',
            });
        } else {
            collectRelocatedVisibleTargets();
        }
        const sourceHidden = isNativeSlideCommit ? this.#liveNavigationHiddenState() : null;
        const finishPaint = isNativeSlideCommit ? this.#slidePaint.begin() : null;
        let scheduledPaint;
        try {
            await this.navHUD?.handleRelocate(detail);
            if (!canContinueRelocate()) return;
            const relocatedContent = getPrimaryRendererContent(this.view?.renderer);
            const relocatedDocument = relocatedContent?.doc ?? relocatedContent?.document ?? null;
            if (isDocumentLike(relocatedDocument)) {
                const relocatedState = visibleRenderableContentStateForDocument(
                    relocatedDocument, relocatedVisibleSegmentsResult, this
                );
                if (relocatedState.hasVisibleJapaneseText || relocatedState.hasVisibleMedia) {
                    removeSVGImageFailureRecovery(relocatedDocument);
                } else if (relocatedState.hasTerminalVisibleSVGFailure
                    && relocatedState.failedVisibleSVGImages.length > 0) {
                    showSVGImageFailureRecovery(
                        relocatedDocument, relocatedState.failedVisibleSVGImages[0], this
                    );
                } else if (relocatedState.hasTerminalVisibleHTMLImageFailure
                    && relocatedState.failedVisibleHTMLImages.length > 0) {
                    showSVGImageFailureRecovery(
                        relocatedDocument, relocatedState.failedVisibleHTMLImages[0], this
                    );
                } else {
                    // A real relocation owns a new visible-page decision. Do not let
                    // a prior page's failed-image status follow the same iframe.
                    removeSVGImageFailureRecovery(relocatedDocument);
                }
            }
            if (shouldDeferVisibleTargetCollection) {
                // Lookup normally posts before the HUD update. Only retry if
                // the initial pass didn't have a document to publish.
                const hydratePage = () => collectRelocatedVisibleTargets({
                    postLookupTargets: !Number.isFinite(relocatedVisibleSegmentsResult?.nativeLookupTargetCount),
                    hydrateStatuses: true,
                    hydrateSynchronously: true,
                });
                if (isNativeSlideCommit) {
                    scheduledPaint = this.#paintNativePageTurn(relocatedDocument, sourceHidden, reason, hydratePage);
                } else {
                    this.#schedulePageTurnPaint(relocateVisibleTargetGeneration, reason, hydratePage);
                }
            } else if (isDocumentLike(relocatedDocument) && relocatedDocument.body) {
                const liveHidden = this.#liveNavigationHiddenState();
                relocatedDocument.body.__manabiPendingEbookNavigationTransition = null;
                relocatedDocument.body.__manabiPreviousNavigationHiddenDueToScroll = liveHidden;
                if (isNativeSlideCommit) {
                    scheduledPaint = this.#paintNativeRelocation(
                        relocatedDocument, relocatedVisibleSegmentsResult, liveHidden, reason
                    );
                }
            }
        } finally {
            finishPaint?.(scheduledPaint);
        }
        await this.clearLoadingForRelocatedVisibleContent?.(reason ?? 'relocate', relocatedVisibleSegmentsResult);
        if (!canContinueRelocate()) return;
        const primaryLabelDiagnostics = this.navHUD?.lastPrimaryLabelDiagnostics ?? null;
        const effectiveFractionDiagnostics = getAuthoritativeReaderFractionDiagnostics({
            navHUD: this.navHUD,
            detail,
            fallbackFraction: fraction,
        });
        const effectiveFraction = effectiveFractionDiagnostics.fraction;
        const progressFraction = ebookProgressFractionForRelocate({
            relocateFraction: fraction,
            authoritativeFraction: effectiveFraction,
        });
        const progressFractionSource = typeof fraction === 'number' && Number.isFinite(fraction)
            ? 'relocate-detail'
            : effectiveFractionDiagnostics.source;
        const currentPercent = typeof primaryLabelDiagnostics?.currentPercent === 'number'
            ? primaryLabelDiagnostics.currentPercent
            : null;
        const sectionIndex =
            typeof detail?.sectionIndex === 'number'
                ? detail.sectionIndex
                : (typeof detail?.index === 'number'
                    ? detail.index
                    : (typeof this.view?.renderer?.currentIndex === 'number'
                        ? this.view.renderer.currentIndex
                        : (typeof getPrimaryRendererContentIndex(this.view?.renderer) === 'number'
                            ? getPrimaryRendererContentIndex(this.view?.renderer)
                        : (typeof this.navHUD?.lastSectionIndexSeen === 'number'
                            ? this.navHUD.lastSectionIndexSeen
                            : null))));
        const sectionBaseCFI = typeof sectionIndex === 'number'
            ? (this.view?.book?.sections?.[sectionIndex]?.cfi ?? null)
            : null;
        const section = typeof sectionIndex === 'number'
            ? (this.view?.book?.sections?.[sectionIndex] ?? null)
            : null;
        if (!canContinueRelocate()) return;
        let livePageMetrics = null;
        try {
            livePageMetrics = typeof this.view?.renderer?.pageMetrics === 'function'
                ? await this.view.renderer.pageMetrics()
                : null;
        } catch (_error) {
            livePageMetrics = null;
        }
        if (!canContinueRelocate()) return;
        const liveTextPageTotal = typeof livePageMetrics?.pages === 'number'
            ? Math.max(1, Math.round(livePageMetrics.pages) - 2)
            : null;
        const liveTextPageCurrent = typeof livePageMetrics?.page === 'number' && typeof liveTextPageTotal === 'number'
            ? Math.max(1, Math.min(liveTextPageTotal, Math.round(livePageMetrics.page)))
            : null;
        const snapshotPage = this.navHUD?.rendererTextPage;
        const snapshotLocalSectionIndex = snapshotPage != null ? snapshotPage - 1 : null;
        const snapshotRendererTotal = typeof this.navHUD?.rendererPageSnapshot?.total === 'number'
            ? this.navHUD.rendererPageSnapshot.total
            : null;
        const localSectionIndex = liveTextPageCurrent != null
            ? liveTextPageCurrent - 1
            : snapshotLocalSectionIndex;
        const rendererTotal = liveTextPageTotal ?? snapshotRendererTotal;
        const cfiLooksSectionBase = typeof cfi === 'string'
            && !!cfi
            && typeof sectionBaseCFI === 'string'
            && cfi === sectionBaseCFI;
        const hasPageScopedObservation = typeof sectionIndex === 'number'
            && typeof localSectionIndex === 'number';
        const priorCFIObservation = this.lastCFIPersistenceObservation;
        let cfiIsUnstableAcrossPages = typeof cfi === 'string'
            && !!cfi
            && this.unstableCFIs.has(cfi);
        if (!cfiIsUnstableAcrossPages
            && typeof cfi === 'string'
            && !!cfi
            && hasPageScopedObservation
            && priorCFIObservation?.cfi === cfi
            && (priorCFIObservation.sectionIndex !== sectionIndex
                || priorCFIObservation.localSectionIndex !== localSectionIndex)) {
            this.unstableCFIs.add(cfi);
            cfiIsUnstableAcrossPages = true;
        }
        this.lastCFIPersistenceObservation = typeof cfi === 'string' && !!cfi && hasPageScopedObservation
            ? {
                cfi,
                sectionIndex,
                localSectionIndex,
                rendererTotal: typeof rendererTotal === 'number' ? rendererTotal : null,
            }
            : null;
        const syntheticRestoreLocator = makeSyntheticRestoreLocator({
            sectionIndex,
            localSectionIndex,
            rendererTotal,
        });
        const didUpdateSubscriptionPreviewPage = this.#updateEbookSubscriptionPreviewPageState({
            sectionIndex,
            localSectionIndex,
            rendererTotal,
            reason,
        });
        if (didUpdateSubscriptionPreviewPage && canContinueRelocate()) {
            void Promise.resolve(
                globalThis.manabiRefreshVisibleTrackingStatuses?.('subscription-preview-page-changed')
            ).catch(() => {});
        }
        const shouldPreferSyntheticRestoreLocator = !!syntheticRestoreLocator
            && this.view?.renderer?.localName === 'foliate-paginator'
            && (
                cfiLooksSectionBase
                || cfiIsUnstableAcrossPages
                || typeof cfi !== 'string'
                || cfi.length === 0
            );
        const persistedLocator = shouldPreferSyntheticRestoreLocator
            ? syntheticRestoreLocator
            : cfi;
        const progressBridgePayload = {
            reason: reason ?? null,
            effectiveFraction: Number.isFinite(effectiveFraction) ? safeRound(effectiveFraction, 6) : null,
            effectiveFractionSource: effectiveFractionDiagnostics.source,
            progressFraction: Number.isFinite(progressFraction) ? safeRound(progressFraction, 6) : null,
            progressFractionSource,
            effectivePrimaryLabelFraction: typeof effectiveFractionDiagnostics.primaryLabelFraction === 'number'
                ? safeRound(effectiveFractionDiagnostics.primaryLabelFraction, 6)
                : null,
            effectiveScrubberFraction: typeof effectiveFractionDiagnostics.scrubberFraction === 'number'
                ? safeRound(effectiveFractionDiagnostics.scrubberFraction, 6)
                : null,
            effectiveFallbackFraction: typeof effectiveFractionDiagnostics.fallbackFraction === 'number'
                ? safeRound(effectiveFractionDiagnostics.fallbackFraction, 6)
                : null,
            rawFraction: typeof fraction === 'number' ? safeRound(fraction, 6) : null,
            displayPercent: roundedDisplayPercent(Number.isFinite(effectiveFraction) ? effectiveFraction : fraction),
            currentPercent,
            primaryLabelSource: primaryLabelDiagnostics?.source ?? null,
            primaryLabelText: primaryLabelDiagnostics?.label ?? null,
            primaryLabelFraction: typeof primaryLabelDiagnostics?.fraction === 'number'
                ? safeRound(primaryLabelDiagnostics.fraction, 6)
                : null,
            primaryLabelSectionIndex: typeof primaryLabelDiagnostics?.sectionIndex === 'number'
                ? primaryLabelDiagnostics.sectionIndex
                : null,
            primaryLabelSectionIndexSource: primaryLabelDiagnostics?.sectionIndexSource ?? null,
            primaryLabelResolvedHref: primaryLabelDiagnostics?.resolvedSectionHref ?? null,
            detailLocationCurrent: typeof detail?.location?.current === 'number'
                ? detail.location.current
                : null,
            detailLocationTotal: typeof detail?.location?.total === 'number'
                ? detail.location.total
                : null,
            detailPageNumber: typeof detail?.pageNumber === 'number' ? detail.pageNumber : null,
            detailPageCount: typeof detail?.pageCount === 'number' ? detail.pageCount : null,
            navRendererPageCurrent: typeof this.navHUD?.rendererPageSnapshot?.current === 'number'
                ? this.navHUD.rendererPageSnapshot.current
                : null,
            navRendererPageTotal: typeof this.navHUD?.rendererPageSnapshot?.total === 'number'
                ? this.navHUD.rendererPageSnapshot.total
                : null,
            liveMetricPage: typeof livePageMetrics?.page === 'number' ? livePageMetrics.page : null,
            liveMetricPages: typeof livePageMetrics?.pages === 'number' ? livePageMetrics.pages : null,
            liveMetricSize: typeof livePageMetrics?.size === 'number' ? safeRound(livePageMetrics.size, 2) : null,
            liveMetricViewSize: typeof livePageMetrics?.viewSize === 'number' ? safeRound(livePageMetrics.viewSize, 2) : null,
            liveMetricStart: typeof livePageMetrics?.start === 'number' ? safeRound(livePageMetrics.start, 2) : null,
            liveMetricSource: livePageMetrics?.metricsSource ?? livePageMetrics?.source ?? null,
            sectionIndex,
            sectionHref: typeof section?.id === 'string' ? section.id : null,
            sectionLinear: section?.linear ?? null,
            sectionSize: typeof section?.size === 'number' ? section.size : null,
            localSectionIndex,
            rendererTotal,
            rawCFILength: typeof cfi === 'string' ? cfi.length : 0,
            sectionBaseCFILength: typeof sectionBaseCFI === 'string' ? sectionBaseCFI.length : 0,
            cfiLooksSectionBase,
            cfiIsUnstableAcrossPages,
            syntheticRestoreLocator,
            shouldPreferSyntheticRestoreLocator,
            persistedLocatorKind: shouldPreferSyntheticRestoreLocator
                ? 'synthetic'
                : (typeof cfi === 'string' && cfi ? 'cfi' : 'empty'),
            persistedLocatorLength: typeof persistedLocator === 'string' ? persistedLocator.length : 0,
            hasLoadedLastPosition: this.hasLoadedLastPosition,
            restoreInProgress: globalThis.__manabiRestoreInProgress === true,
            suppressNextRestoreRelocateSave: globalThis.__manabiSuppressNextRestoreRelocateSave === true,
            requiresUserInputBeforePositionSave: globalThis.__manabiRequireUserInputBeforePositionSave === true,
            restoreRequestedFraction: Number.isFinite(globalThis.__manabiRequestedRestoreFraction)
                ? safeRound(globalThis.__manabiRequestedRestoreFraction, 6)
                : null,
            restoreRequestedDisplayPercent: roundedDisplayPercent(globalThis.__manabiRequestedRestoreFraction),
        };
        manabiTimelineMark('viewer.progress.inputs', progressBridgePayload);

        if (this.hasLoadedLastPosition && !globalThis.__manabiRestoreInProgress) {
            const normalizedRelocateReason = typeof reason === 'string' ? reason.trim().toLowerCase() : '';
            const shouldSuppressRestoreSettleSave =
                globalThis.__manabiSuppressNextRestoreRelocateSave === true
                && normalizedRelocateReason === 'page';
            if (shouldSuppressRestoreSettleSave) {
                globalThis.__manabiSuppressNextRestoreRelocateSave = false;
            }
            const requiresUserInputBeforePositionSave =
                globalThis.__manabiRequireUserInputBeforePositionSave === true;
            const shouldPersistRelocatePosition =
                (koSyncRelocation || normalizedRelocateReason !== 'anchor')
                && !shouldSuppressRestoreSettleSave
                && !requiresUserInputBeforePositionSave
                // An unadmitted relocate must not overwrite the confirmed
                // turn's freshly admitted delivery in the durable debounce.
                && (!this.bookReadingRuntime || bookEvent !== null);
            if (shouldPersistRelocatePosition) {
                this.#postUpdateReadingProgressMessage({
                    bookEvent,
                    producerOwner,
                    fraction: Number.isFinite(progressFraction) ? progressFraction : fraction,
                    cfi: persistedLocator,
                    reason,
                    relocationID: detail.relocationID,
                    forwardPageTurn: isForwardEbookPageTurn(detail),
                    currentPageNumber: typeof this.navHUD?.rendererPageSnapshot?.current === 'number'
                        ? this.navHUD.rendererPageSnapshot.current
                        : null,
                    totalPages: typeof rendererTotal === 'number' ? rendererTotal : null,
                    sectionIndex,
                    expectedDocumentURL: (() => {
                        const content = getPrimaryRendererContent(this.view?.renderer);
                        return content?.doc?.location?.href ?? content?.document?.location?.href ?? null;
                    })(),
                    expectedSectionIndex: sectionIndex,
                })
            }
        }

        await this.updateNavButtons({ relocateSequence });
        if (!canContinueRelocate()) return;

        if (Number.isFinite(effectiveFraction)) {
            this.lastPercentValue = Math.round(effectiveFraction * 100);
            this.#syncPercentJump();
        }
        this.#postNativeSlideStateReady(`relocate:${reason ?? 'unknown'}`);
    }

    async #onNavButtonClick(e) {
        const btn = e.currentTarget;
        const type = btn.dataset.buttonType;
        const renderer = this.view?.renderer;
        if (!renderer || this.#closed) return;

        markRestorePositionSaveUserInput(`nav-button.${type ?? 'unknown'}`);
        // The chapter controls are shared across Reader instances. Restore any
        // prior exact owner before snapshotting the UI for the next operation.
        finishOwnedElementOperation(btn);
        const icon = btn.querySelector('svg');
        const label = btn.querySelector('.button-label');
        const originalIcon = icon?.cloneNode(true) ?? null;
        const previousLabelVisibility = label?.style?.visibility ?? '';
        let spinner = null;
        if (label) label.style.visibility = 'hidden';
        if (icon) {
            spinner = document.createElement('div');
            spinner.className = 'ispinner nav-spinner';
            spinner.innerHTML = '<div class="ispinner-blade"></div>'.repeat(8);

            if (btn._spinnerAfterLabel) {
                icon.remove();
                const labels = btn.querySelectorAll('.button-label');
                let targetLabel = null;
                for (const candidate of labels) {
                    if (candidate.offsetParent !== null && getComputedStyle(candidate).display !== 'none') {
                        targetLabel = candidate;
                    }
                }
                if (targetLabel) {
                    targetLabel.after(spinner);
                } else {
                    btn.appendChild(spinner);
                }
            } else {
                icon.replaceWith(spinner);
            }
        }

        let fallbackTimer = null;
        let operation = null;
        const refreshAfterFinish = () => {
            const didFinish = operation?.finish?.() === true;
            if (didFinish) {
                void this.updateNavButtons().catch(error => console.error(error));
            }
            return didFinish;
        };
        operation = beginOwnedElementOperation(btn, () => {
            clearTimeout(fallbackTimer);
            fallbackTimer = null;
            this.#navButtonOperations.delete(operation);
            if (spinner?.isConnected) {
                if (originalIcon) {
                    spinner.replaceWith(originalIcon);
                } else {
                    spinner.remove();
                }
            }
            if (label) label.style.visibility = previousLabelVisibility;
        });
        this.#navButtonOperationSequence += 1;
        this.#navButtonOperations.add(operation);
        fallbackTimer = setTimeout(refreshAfterFinish, navSpinnerMaximumMs);

        try {
            switch (type) {
            case 'prev':
                await renderer.prevSection();
                break;
            case 'next':
                await renderer.nextSection();
                break;
            default:
                break;
            }
        } catch (error) {
            console.error(error);
        } finally {
            refreshAfterFinish();
        }
    }
}

//const open = async (file) => {
//    document.body.removeChild($('#drop-target'))
//    const reader = new Reader()
//    globalThis.reader = reader
//    await reader.open(file)
//}

//const params = new URLSearchParams(location.search)
//const url = params.get('url')
//if (url) fetch(url)
//    .then(res => res.blob())
//    .then(blob => open(new File([blob], new URL(url).pathname)))
//    .catch(e => console.error(e))
//else dropTarget.style.visibility = 'visible'


function applyViewerPageTurnStyle(view, style) {
    view?.renderer?.setPageTurnStyle?.(style);
    // Fixed layout/cache warmers can decline Slide. Only expand paper for a
    // renderer that actually enabled it, including after a new book is opened.
    const slideEnabled = view?.renderer?.getAttribute('page-turn') === 'slide';
    const nativeSlideEnabled = slideEnabled && Boolean(globalThis.webkit?.messageHandlers?.ebookSlideController);
    view?.toggleAttribute('data-slide-pages', slideEnabled);
    view?.toggleAttribute('data-native-slide', nativeSlideEnabled);
    document.body?.toggleAttribute?.('data-slide-pages', slideEnabled);
    document.body?.toggleAttribute?.('data-native-slide', nativeSlideEnabled);
    if (slideEnabled) {
        document.dispatchEvent(new Event('resetSideNavChevrons'));
        globalThis.reader?.notifyNativeSlideStateReady?.('pageTurnStyleSlide');
    } else {
        window.manabiInvalidateEBookSlideSnapshots?.('pageTurnStyleInstant', false);
    }
}

window.setEbookViewerPageTurnStyle = (style) => {
    const normalized = style === 'instant' ? 'instant' : 'slide';
    globalThis.__manabiEbookPageTurnStyle = normalized;
    applyViewerPageTurnStyle(globalThis.reader?.view, normalized);
};

window.setEbookViewerLayout = (layoutMode) => {
    const normalizedLayoutMode = typeof layoutMode === 'string' && layoutMode.length > 0 ? layoutMode : 'paginated';
    if (globalThis.__manabiEbookViewerLayoutMode === normalizedLayoutMode) {
        applyStoredChromeInsets('setEbookViewerLayout.same');
        return;
    }
    globalThis.__manabiEbookViewerLayoutMode = normalizedLayoutMode;
    // TODO: Add scrolled mode back...
//    globalThis.reader.view.renderer.setAttribute('flow', layoutMode)
    applyStoredChromeInsets('setEbookViewerLayout');
    globalThis.manabiInvalidateVisiblePageSegmentSnapshot?.('layout-change');
}

let ebookWritingDirectionRefresh = null;
// A preference is available to loading chapters before the current chapter
// has successfully reflowed. A failed application must remain retryable.
const failedDirectionReflows = new WeakSet();
window.setEbookViewerWritingDirection = writingDirection => {
    const next = normalizeBookWritingDirection(writingDirection);
    const renderer = globalThis.reader?.view?.renderer;
    if (globalThis.__manabiEbookViewerWritingDirection === next) {
        if (ebookWritingDirectionRefresh?.renderer === renderer) return ebookWritingDirectionRefresh?.done;
        if (!failedDirectionReflows.has(renderer)) return;
    }
    globalThis.__manabiEbookViewerWritingDirection = next;
    if (globalThis.__manabiReaderPresentationState) {
        globalThis.__manabiReaderPresentationState.writingDirection = next;
    }
    if (!renderer?.refreshWritingDirection || renderer.scrolled) return;
    const request = { renderer, done: null };
    ebookWritingDirectionRefresh = request;
    const isCurrent = () => ebookWritingDirectionRefresh === request
        && renderer === globalThis.reader?.view?.renderer
        && next === globalThis.__manabiEbookViewerWritingDirection;
    window.manabiInvalidateEBookSlideSnapshots?.('writing-direction-change', false);
    request.done = renderer.refreshWritingDirection(isCurrent).then(() => {
        if (!isCurrent()) return;
        failedDirectionReflows.delete(renderer);
        globalThis.manabiInvalidateVisiblePageSegmentSnapshot?.('writing-direction-change');
    }).catch(error => {
        if (isCurrent()) {
            failedDirectionReflows.add(renderer);
            globalThis.manabiInvalidateVisiblePageSegmentSnapshot?.('writing-direction-change');
        }
        throw error;
    }).finally(() => {
        if (ebookWritingDirectionRefresh === request) ebookWritingDirectionRefresh = null;
    });
    return request.done;
};

window.loadEBook = ({
    url,
    packageSessionID = null,
    layoutMode,
    pageTurnStyle,
    initialRestore,
    readerPresentationState,
    nativeBootstrap = null,
}) => {
    packageSessionID = normalizeEbookPackageSessionID(packageSessionID);
    const requestedURL = typeof url === 'string' ? url : '';
    globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.incoming', {
        hasInitialRestore: !!initialRestore,
        requestID: typeof initialRestore?.requestID === 'string' ? initialRestore.requestID : null,
        requestedLocator: typeof initialRestore?.requestedLocator === 'string' ? initialRestore.requestedLocator : null,
        incomingFractionType: typeof initialRestore?.fractionalCompletion,
        incomingFractionValue: initialRestore?.fractionalCompletion ?? null,
        incomingCFILength: typeof initialRestore?.cfi === 'string' ? initialRestore.cfi.length : 0,
    });
    const requestedRestoreFraction = coerceRestoreFraction(initialRestore?.fractionalCompletion);
    const effectiveInitialRestore = initialRestore
        ? {
            ...initialRestore,
            ...(requestedRestoreFraction != null ? { fractionalCompletion: requestedRestoreFraction } : {}),
        }
        : null;
    const requestedLocator = resolveRestoreLocator(effectiveInitialRestore);
    const requestedSyntheticRestore = requestedLocator.synthetic;
    const requestedSpineOnlySectionIndex = requestedLocator.spineSectionIndex;
    const hasRequestedSpineOnlyRestore = Number.isInteger(requestedSpineOnlySectionIndex);
    const requestedRestoreCFI = requestedLocator.cfi;
    const requestedRestoreKind = requestedLocator.kind;
    const hasExplicitInitialRestoreTarget = !!effectiveInitialRestore && requestedRestoreKind !== 'none';
    const applyInitialRestore = restore => window.loadLastPosition?.({
        cfi: typeof restore?.cfi === 'string' ? restore.cfi : '',
        fractionalCompletion: restore?.fractionalCompletion,
    });
    globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.normalizedRestore', {
        hasInitialRestore: !!effectiveInitialRestore,
        requestID: typeof effectiveInitialRestore?.requestID === 'string' ? effectiveInitialRestore.requestID : null,
        requestedLocator: typeof effectiveInitialRestore?.requestedLocator === 'string' ? effectiveInitialRestore.requestedLocator : null,
        restoreKind: requestedRestoreKind,
        requestedFraction: requestedRestoreFraction != null ? safeRound(requestedRestoreFraction, 6) : null,
        effectiveFractionType: typeof effectiveInitialRestore?.fractionalCompletion,
        effectiveFractionValue: effectiveInitialRestore?.fractionalCompletion ?? null,
        syntheticSectionIndex: requestedSyntheticRestore?.sectionIndex ?? null,
        spineSectionIndex: requestedSpineOnlySectionIndex ?? null,
        hasSpineOnlyRestore: hasRequestedSpineOnlyRestore,
        hasPreciseCFI: requestedRestoreCFI.length > 0,
    });
    globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.call', {
        hasURL: requestedURL.length > 0,
        layoutMode: layoutMode || null,
        hasInitialRestore: !!effectiveInitialRestore,
        initialCFILength: typeof effectiveInitialRestore?.cfi === 'string' ? effectiveInitialRestore.cfi.length : 0,
        restoreKind: requestedRestoreKind,
        syntheticSectionIndex: requestedSyntheticRestore?.sectionIndex ?? null,
        syntheticLocalPage: requestedSyntheticRestore?.localSectionIndex ?? null,
        syntheticRendererTotal: requestedSyntheticRestore?.rendererTotal ?? null,
        spineSectionIndex: requestedSpineOnlySectionIndex ?? null,
        requestedFraction: requestedRestoreFraction != null ? safeRound(requestedRestoreFraction, 6) : null,
        rawFractionType: typeof initialRestore?.fractionalCompletion,
        rawFractionValue: initialRestore?.fractionalCompletion ?? null,
        existingURLMatches: requestedURL.length > 0 && globalThis.manabiLoadEBookURL === requestedURL,
        existingInFlight: globalThis.manabiLoadEBookInFlight === true,
        existingReady: globalThis.manabiLoadEBookReady === true,
        hasRenderer: !!globalThis.reader?.view?.renderer,
        previousState: globalThis.manabiLoadEBookLastState || null,
    });
    if (
        requestedURL.length > 0
        && globalThis.manabiLoadEBookURL === requestedURL
        && globalThis.manabiLoadEBookPackageSessionID === packageSessionID
        && globalThis.manabiLoadEBookInFlight === true
    ) {
        const existingStartedAt = Number(globalThis.manabiLoadEBookStartedAt || 0);
        const existingStartedAgeMs = existingStartedAt > 0 ? Date.now() - existingStartedAt : 0;
        if (globalThis.reader?.view?.renderer || existingStartedAgeMs < 2500) {
            const existingLoadToken = globalThis.manabiLoadEBookToken ?? null;
            const existingLoadPromise = globalThis.manabiLoadEBookPromise;
            const loadRestoreMailbox = globalThis.__manabiLoadRestoreMailbox ?? null;
            const willQueueInitialRestore = !!effectiveInitialRestore
                && loadRestoreMailbox instanceof PendingInitialRestoreMailbox
                && loadRestoreMailbox.matches({
                    loadToken: existingLoadToken,
                    url: requestedURL,
                })
                && loadRestoreMailbox.queue(effectiveInitialRestore);
            const willApplyRestoreAfterLoad = !!effectiveInitialRestore && !willQueueInitialRestore;
            globalThis.manabiLoadEBookLastState = willQueueInitialRestore
                ? 'duplicate-inflight-pending-restore'
                : (willApplyRestoreAfterLoad
                    ? 'duplicate-inflight-deferred-restore'
                    : 'duplicate-inflight');
            globalThis.manabiPendingLoadEBookArgs = null;
            globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.return', {
                path: globalThis.manabiLoadEBookLastState,
                existingStartedAgeMs,
                hasInitialRestore: !!effectiveInitialRestore,
                queuedInitialRestore: willQueueInitialRestore,
                deferredInitialRestore: willApplyRestoreAfterLoad,
                restoreKind: requestedRestoreKind,
                requestedFraction: requestedRestoreFraction != null ? safeRound(requestedRestoreFraction, 6) : null,
                hasRenderer: !!globalThis.reader?.view?.renderer,
            });
            if (!willApplyRestoreAfterLoad) {
                return existingLoadPromise;
            }
            return Promise.resolve(existingLoadPromise).then(() => {
                if (
                    globalThis.manabiLoadEBookToken !== existingLoadToken
                    || globalThis.manabiLoadEBookURL !== requestedURL
                    || !globalThis.reader?.view?.renderer
                ) {
                    return {
                        accepted: false,
                        superseded: true,
                        reason: 'load-superseded-before-deferred-restore',
                    };
                }
                return applyInitialRestore(effectiveInitialRestore);
            });
        }
        globalThis.manabiLoadEBookLastState = 'duplicate-inflight-stale-restart';
    }
    if (
        requestedURL.length > 0
        && globalThis.manabiLoadEBookURL === requestedURL
        && globalThis.manabiLoadEBookPackageSessionID === packageSessionID
        && globalThis.manabiLoadEBookReady === true
        && globalThis.reader?.view?.renderer
    ) {
        const appliesRestore = !!effectiveInitialRestore;
        globalThis.manabiLoadEBookLastState = appliesRestore
            ? 'duplicate-ready-restore'
            : 'duplicate-ready';
        globalThis.manabiPendingLoadEBookArgs = null;
        globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.return', {
            path: globalThis.manabiLoadEBookLastState,
            hasInitialRestore: appliesRestore,
            initialRestoreHandled: !!globalThis.__manabiInitialRestoreHandled,
            hasRenderer: !!globalThis.reader?.view?.renderer,
            hasLoadedLastPosition: globalThis.reader?.hasLoadedLastPosition === true,
        });
        return appliesRestore ? applyInitialRestore(effectiveInitialRestore) : undefined;
    }
    // A duplicate can submit a restore but must not overwrite the active
    // renderer's direction behind the live settings setter's back.
    const normalizedReaderPresentationState = installReaderPresentationState(readerPresentationState, 'loadEBook');
    const loadToken = (globalThis.manabiLoadEBookToken ?? 0) + 1;
    resetReaderTransientState(globalThis);
    lastPositionRestoreCoordinator.cancelCurrent(`loadEBook:${loadToken}`);
    globalThis.__manabiLoadRestoreMailbox?.close?.();
    const loadRestoreMailbox = new PendingInitialRestoreMailbox({
        loadToken,
        url: requestedURL,
    });
    globalThis.__manabiLoadRestoreMailbox = loadRestoreMailbox;
    globalThis.manabiLoadEBookToken = loadToken;
    globalThis.manabiLoadEBookURL = requestedURL;
    globalThis.manabiLoadEBookPackageSessionID = packageSessionID;
    globalThis.manabiLoadEBookInFlight = true;
    globalThis.manabiLoadEBookStarted = true;
    globalThis.manabiLoadEBookStartedAt = Date.now();
    globalThis.manabiLoadEBookReady = false;
    globalThis.__manabiLoadEBookPerf = { tStart: performance.now() };
    globalThis.manabiLoadEBookLastState = 'start';
    globalThis.__manabiInitialRestoreResult = null;
    resetRestoreTransactionGlobals({ clearHandled: true });
    clearInitialRestoreRenderReadyGate('loadEBook.newLoad');
    if (hasExplicitInitialRestoreTarget) {
        enableInitialRestoreRenderReadyGate('loadEBook.initialRestore', {
            restoreKind: requestedRestoreKind,
            requestedFraction: requestedRestoreFraction != null ? safeRound(requestedRestoreFraction, 6) : null,
            cfiLength: typeof effectiveInitialRestore?.cfi === 'string' ? effectiveInitialRestore.cfi.length : null,
        });
    }
    window.manabiMarkEbookViewerInitializedAck?.();
    globalThis.manabiPendingLoadEBookArgs = {
        hasURL: typeof url === 'string' && url.length > 0,
        layoutMode: layoutMode || null,
        hasInitialRestore: !!effectiveInitialRestore,
        hasReaderPresentationState: !!normalizedReaderPresentationState,
    };
    if (globalThis.__manabiInitialForegroundCriticalSectionToken) {
        finishForegroundCriticalSection(globalThis.__manabiInitialForegroundCriticalSectionToken, 'loadEBook.replace');
        globalThis.__manabiInitialForegroundCriticalSectionToken = null;
    }
    globalThis.__manabiInitialForegroundCriticalSectionToken = beginForegroundCriticalSection(`loadEBook:${loadToken}`);
    const finishInitialForegroundCriticalSection = (reason) => {
        if (globalThis.manabiLoadEBookToken !== loadToken) {
            return;
        }
        const token = globalThis.__manabiInitialForegroundCriticalSectionToken;
        if (!token) {
            return;
        }
        finishForegroundCriticalSection(token, reason);
        if (globalThis.__manabiInitialForegroundCriticalSectionToken === token) {
            globalThis.__manabiInitialForegroundCriticalSectionToken = null;
        }
        if (globalThis.__manabiFinishInitialForegroundCriticalSection === finishInitialForegroundCriticalSection) {
            globalThis.__manabiFinishInitialForegroundCriticalSection = null;
        }
    };
    globalThis.__manabiFinishInitialForegroundCriticalSection = finishInitialForegroundCriticalSection;
    try {
        globalThis.__manabiFinishEPUBLoadWatchdogs?.('new-load');
    } catch (_error) {}
    globalThis.__manabiLiveProcessedSectionHrefs = new Set();
    globalThis.__manabiLiveSettledSectionHrefs = new Set();
    globalThis.__manabiFirstLiveSectionHref = null;
    globalThis.__manabiFinishEPUBLoadWatchdogs = null;
    const replacedReader = globalThis.reader ?? null;
    try {
        if (typeof replacedReader?.close === 'function') {
            replacedReader.close('loadEBook.replace')
        } else {
            replacedReader?.view?.close?.()
            replacedReader?.view?.remove?.()
        }
    } catch (_error) {}
    // Mark body as loading BEFORE constructing Reader/NavigationHUD so the
    // constructor's initial `_postNativeOverlayState` never emits a transient
    // `isLoading: false` dip before `loadEBook.start` runs.
    document.body?.classList?.add?.('loading');
    let reader = new Reader()
    globalThis.reader = reader
    if (pageTurnStyle !== undefined) window.setEbookViewerPageTurnStyle(pageTurnStyle);
    const isCurrentLoad = () => globalThis.manabiLoadEBookToken === loadToken
        && globalThis.__manabiLoadRestoreMailbox === loadRestoreMailbox
        && globalThis.reader === reader
        && reader.isClosed !== true;
    reader.setLoadingIndicator(true, 'loadEBook.start');

    const ebookSource = typeof url === 'string' && url.length > 0 && url.startsWith('ebook://')
        ? makeNativeSource(url, packageSessionID)
        : null

    if (url) {
        globalThis.manabiLoadEBookLastState = 'source-start';
        const sourcePromise = ebookSource
            ? Promise.resolve(ebookSource)
            : fetch(url, {
                headers: {
                    "IS-SWIFTUIWEBVIEW-VIEWER-FILE-REQUEST": "true",
                },
            })
                .then(res => {
                    return res.blob();
                })
                .then((blob) => {
                    return makeFileSource(new File([blob], new URL(url).pathname))
                })

        const openPromise = sourcePromise
        .then(async (source) => {
            if (!isCurrentLoad()) return;
            globalThis.manabiLoadEBookLastState = 'source-ready';
            globalThis.manabiPendingLoadEBookArgs = null;
            if (layoutMode) {
                window.initialLayoutMode = layoutMode
                globalThis.__manabiEbookViewerLayoutMode = layoutMode
            }
            const pendingInitialRestoreAtOpen = loadRestoreMailbox.hasPending;
            const initialRestoreForOpen = effectiveInitialRestore;
            globalThis.manabiLoadEBookLastState = 'reader-open-dispatch';
            globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.readerOpen.dispatch', {
                loadToken,
                hasInitialRestore: !!initialRestoreForOpen,
                hasPendingInitialRestore: pendingInitialRestoreAtOpen,
                requestID: typeof initialRestoreForOpen?.requestID === 'string' ? initialRestoreForOpen.requestID : null,
                requestedLocator: typeof initialRestoreForOpen?.requestedLocator === 'string' ? initialRestoreForOpen.requestedLocator : null,
                initialCFILength: typeof initialRestoreForOpen?.cfi === 'string' ? initialRestoreForOpen.cfi.length : 0,
                restoreKind: requestedRestoreKind,
                syntheticSectionIndex: requestedSyntheticRestore?.sectionIndex ?? null,
                spineSectionIndex: requestedSpineOnlySectionIndex ?? null,
                requestedFraction: coerceRestoreFraction(initialRestoreForOpen?.fractionalCompletion) != null
                    ? safeRound(coerceRestoreFraction(initialRestoreForOpen?.fractionalCompletion), 6)
                    : null,
            });
            await reader.open(source, {
                initialRestore: initialRestoreForOpen,
                readerPresentationState: normalizedReaderPresentationState,
                nativeBootstrap,
            })
            if (!isCurrentLoad()) {
                reader.close('loadEBook.superseded-after-open')
                return;
            }
            if (!reader?.view?.renderer) {
                throw new Error('reader-open-missing-renderer');
            }
            const postOpenLocation = reader?.view?.lastLocation ?? null;
            globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.readerOpen.finish', {
                loadToken,
                hasInitialRestore: !!effectiveInitialRestore,
                initialRestoreHandled: !!globalThis.__manabiInitialRestoreHandled,
                lastLocationFraction: typeof postOpenLocation?.fraction === 'number' ? safeRound(postOpenLocation.fraction, 6) : null,
                lastLocationCurrent: postOpenLocation?.location?.current ?? null,
                lastLocationTotal: postOpenLocation?.location?.total ?? null,
                sectionIndex: typeof postOpenLocation?.section?.current === 'number'
                    ? postOpenLocation.section.current
                    : (typeof postOpenLocation?.sectionIndex === 'number' ? postOpenLocation.sectionIndex : null),
                hasLoadedLastPosition: reader?.hasLoadedLastPosition === true,
            });
            if (globalThis.__manabiInitialRestoreHandled) {
                finalizeInitialRestoreHandledWithoutNativeRestore('loadEBook.initialRestoreHandled', reader);
            }
            const pendingInitialRestoreAfterOpen = loadRestoreMailbox.hasPending;
            const shouldDeferReaderOpenLoadingClear =
                globalThis.__manabiInitialRestoreRenderReadyGate?.active === true
                && !globalThis.__manabiInitialRestoreHandled
                && (!!initialRestoreForOpen || pendingInitialRestoreAfterOpen);
            if (!shouldDeferReaderOpenLoadingClear) {
                const settled = reader.settleInitialDisplayFromVisibleContent?.('readerOpenResolved');
                if (settled?.settled !== true) {
                    globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.readerOpen.loadingRetained', {
                        loadToken,
                        reason: settled?.reason ?? 'not-settled',
                        visibleSegmentCount: settled?.visibleSegmentCount ?? null,
                        observedSegmentCount: settled?.observedSegmentCount ?? null,
                    });
                }
            }
            let appliedPendingInitialRestore = false;
            let pendingRestoreSucceeded = false;
            let pendingRestoreSuperseded = false;
            while (isCurrentLoad()) {
                const pendingInitialRestore = loadRestoreMailbox.take();
                if (!pendingInitialRestore) break;
                appliedPendingInitialRestore = true;
                const pendingFraction = coerceRestoreFraction(pendingInitialRestore?.fractionalCompletion);
                globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.pendingRestore.apply', {
                    loadToken,
                    cfiLength: typeof pendingInitialRestore?.cfi === 'string' ? pendingInitialRestore.cfi.length : 0,
                    requestedFraction: pendingFraction != null ? safeRound(pendingFraction, 6) : null,
                    initialRestoreHandledBeforeApply: !!globalThis.__manabiInitialRestoreHandled,
                    hasLoadedLastPositionBeforeApply: reader?.hasLoadedLastPosition === true,
                });
                try {
                    const pendingRestoreResult = await applyInitialRestore(pendingInitialRestore);
                    if (!isCurrentLoad()) return;
                    pendingRestoreSuperseded = pendingRestoreResult?.superseded === true;
                    pendingRestoreSucceeded = !pendingRestoreSuperseded
                        && reader?.hasLoadedLastPosition === true
                        && !!globalThis.__manabiInitialRestoreHandled;
                } catch {
                    pendingRestoreSucceeded = false;
                }
                globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.pendingRestore.finish', {
                    loadToken,
                    restored: pendingRestoreSucceeded,
                    initialRestoreHandledAfterApply: !!globalThis.__manabiInitialRestoreHandled,
                    hasLoadedLastPositionAfterApply: reader?.hasLoadedLastPosition === true,
                    currentFraction: typeof reader?.view?.lastLocation?.fraction === 'number'
                        ? safeRound(reader.view.lastLocation.fraction, 6)
                        : null,
                });
            }
            const activeRestoreOwner = lastPositionRestoreCoordinator.current;
            const newerRestoreOwnsReader = activeRestoreOwner?.context?.reader === reader
                && activeRestoreOwner?.context?.loadToken === loadToken;
            if (!pendingRestoreSuperseded && !newerRestoreOwnsReader) {
                if (
                    appliedPendingInitialRestore
                    && pendingRestoreSucceeded
                    && shouldDeferReaderOpenLoadingClear
                ) {
                    const settled = reader.settleInitialDisplayFromVisibleContent?.('loadEBook.pendingRestoreAfterApply');
                    finishInitialRestoreRenderReadyGateWithTerminalResult('loadEBook.pendingRestoreAfterApply');
                    reader.finishRestoreLoading(settled, 'loadEBook.pendingRestoreAfterApply');
                }
                if (initialRestoreForOpen && !globalThis.__manabiInitialRestoreHandled) {
                    const postOpenLocation = reader?.view?.lastLocation ?? null;
                    globalThis.__manabiRestoreDebugLog?.('ebook.loadEBook.initialRestore.notHandledAfterOpen', {
                        loadToken,
                        restoreKind: requestedRestoreKind,
                        requestedFraction: requestedRestoreFraction != null ? safeRound(requestedRestoreFraction, 6) : null,
                        currentFraction: typeof postOpenLocation?.fraction === 'number' ? safeRound(postOpenLocation.fraction, 6) : null,
                        currentSectionIndex: typeof postOpenLocation?.section?.current === 'number'
                            ? postOpenLocation.section.current
                            : (typeof postOpenLocation?.sectionIndex === 'number' ? postOpenLocation.sectionIndex : null),
                        hasLoadedLastPosition: reader?.hasLoadedLastPosition === true,
                        action: 'finishTerminalRestoreGate',
                    });
                    const settled = reader.settleInitialDisplayFromVisibleContent?.('loadEBook.initialRestoreNotHandledAfterOpen');
                    finishInitialRestoreRenderReadyGateWithTerminalResult('loadEBook.initialRestoreNotHandledAfterOpen');
                    // The visible fallback remains interactive, but it is not a
                    // successful restore and must not overwrite the saved locator.
                    reader.hasLoadedLastPosition = false;
                    reader.completeLastPositionLoadAttempt('loadEBook.initialRestoreNotHandledAfterOpen');
                    reader.finishRestoreLoading(settled, 'loadEBook.initialRestoreNotHandledAfterOpen');
                } else if (
                    shouldDeferReaderOpenLoadingClear
                    && !globalThis.__manabiInitialRestoreHandled
                    && globalThis.__manabiInitialRestoreRenderReadyGate?.active === true
                ) {
                    const settled = reader.settleInitialDisplayFromVisibleContent?.('loadEBook.initialRestoreDeferredTerminal');
                    finishInitialRestoreRenderReadyGateWithTerminalResult('loadEBook.initialRestoreDeferredTerminal');
                    reader.hasLoadedLastPosition = false;
                    reader.completeLastPositionLoadAttempt('loadEBook.initialRestoreDeferredTerminal');
                    reader.finishRestoreLoading(settled, 'loadEBook.initialRestoreDeferredTerminal');
                }
            }
        })
        .then(async () => {
            if (!isCurrentLoad()) return;
            const terminalPendingInitialRestore = loadRestoreMailbox.closeAndTake();
            if (terminalPendingInitialRestore) {
                await applyInitialRestore(terminalPendingInitialRestore);
                if (!isCurrentLoad()) return;
            }
            const publishedReady = await commitAfterMatchingRestoreTransactionsSettle({
                coordinator: lastPositionRestoreCoordinator,
                matches: owner => owner?.context?.reader === reader
                    && owner?.context?.loadToken === loadToken,
                isCurrent: isCurrentLoad,
                commit: () => {
                    if (!isCurrentLoad()) return false;
                    globalThis.reader = reader;
                    globalThis.manabiLoadEBookReady = true;
                    globalThis.manabiLoadEBookLastState = 'reader-open-resolved';
                    const initialRestoreResult = globalThis.__manabiInitialRestoreResult ?? null;
                    const liveLoadedFraction = manabiFractionFromLocation(globalThis.reader?.view?.lastLocation ?? null);
                    const initialRestoreCurrentFraction = initialRestoreResult?.currentFraction ?? liveLoadedFraction;
                    const initialRestoreHandledFraction = initialRestoreResult?.handledFractionalCompletion
                        ?? (initialRestoreResult?.restoreSatisfied === true ? initialRestoreCurrentFraction : null);
                    const probe = globalThis.reader?.collectLayoutGapProbe?.('ebookViewerLoaded', {
                        bookDir: globalThis.reader?.bookDir || null,
                        isRTL: !!globalThis.reader?.isRTL,
                    }) ?? null;
                    window.webkit.messageHandlers.ebookViewerLoaded.postMessage({
                        topWindowURL: window.top.location.href,
                        pageTurnStyles: reader.view?.renderer?.supportedPageTurnStyles ?? ['instant'],
                        probe,
                        initialRestoreResult,
                        initialRestoreHandled: initialRestoreResult?.restoreSatisfied ?? false,
                        initialRestoreCurrentFractionalCompletion: initialRestoreCurrentFraction,
                        initialRestoreFractionalCompletion: initialRestoreHandledFraction,
                        documentStartedAtMs: readerDocumentStartedAtMs(window.top)
                            ?? readerDocumentStartedAtMs(),
                    });
                    return true;
                },
            });
            if (!publishedReady) return;
        })
        .catch((error) => {
            if (!isCurrentLoad()) {
                reader.close('loadEBook.superseded-error');
                return;
            }
            finishInitialForegroundCriticalSection('loadEBook.error');
            globalThis.manabiLoadEBookReady = false;
            globalThis.manabiLoadEBookLastState = `open-error:${error?.message || String(error)}`;
            reader.setLoadingIndicator(false, 'loadEBook.error', { terminal: true });
            reader.close('loadEBook.error');
            if (globalThis.reader === reader) globalThis.reader = null;
            throw error;
        })
        .finally(() => {
            loadRestoreMailbox.close();
            if (globalThis.__manabiLoadRestoreMailbox === loadRestoreMailbox) {
                globalThis.__manabiLoadRestoreMailbox = null;
            }
            if (globalThis.manabiLoadEBookToken !== loadToken) return;
            globalThis.manabiLoadEBookInFlight = false;
            globalThis.manabiLoadEBookPromise = null;
        })
        globalThis.manabiLoadEBookPromise = openPromise;
        return openPromise;
    } else {
        loadRestoreMailbox.close();
        if (globalThis.__manabiLoadRestoreMailbox === loadRestoreMailbox) {
            globalThis.__manabiLoadRestoreMailbox = null;
        }
        finishInitialForegroundCriticalSection('loadEBook.no-url');
        reader.setLoadingIndicator(false, 'loadEBook.no-url', { terminal: true });
        reader.close('loadEBook.no-url');
        if (globalThis.reader === reader) globalThis.reader = null;
        globalThis.manabiLoadEBookReady = false;
        globalThis.manabiLoadEBookLastState = 'no-url';
        globalThis.manabiPendingLoadEBookArgs = null;
        globalThis.manabiLoadEBookInFlight = false;
        globalThis.manabiLoadEBookPromise = null;
    }
    //.catch(e => console.error(e))
}

const markRestorePositionSaveUserInput = (_source = 'unknown') => {
    if (globalThis.__manabiRequireUserInputBeforePositionSave !== true) {
        return;
    }
    globalThis.__manabiRequireUserInputBeforePositionSave = false;
    globalThis.__manabiSuppressNextRestoreRelocateSave = false;
    globalThis.__manabiRestoreDebugLog?.('ebook.positionSave.userInput', { source: _source });
};

const markRestorePositionSavePageTurnInput = (source = 'page-turn') => {
    markRestorePositionSaveUserInput(source);
};

const ensureRestorePositionSaveUserInputTracking = () => {
    if (globalThis.__manabiRestoreUserInputTrackingInstalled === true) {
        return;
    }
    globalThis.__manabiRestoreUserInputTrackingInstalled = true;
    for (const eventName of ['pointerdown', 'touchstart', 'wheel', 'keydown', 'click']) {
        window.addEventListener(eventName, (event) => {
            markRestorePositionSaveUserInput(`window.${event?.type ?? eventName}`);
        }, {
            capture: true,
            passive: true,
        });
    }
};

const installRestorePositionSaveUserInputTracking = (target, source) => {
    if (!target?.addEventListener) {
        return () => {};
    }
    const registrations = [];
    for (const eventName of ['pointerdown', 'touchstart', 'wheel', 'keydown', 'click']) {
        const listener = (event) => {
            markRestorePositionSaveUserInput(`${source}.${event?.type ?? eventName}`);
        };
        const options = {
            capture: true,
            passive: true,
        };
        target.addEventListener(eventName, listener, options);
        registrations.push([eventName, listener, options]);
    }
    return () => {
        for (const [eventName, listener, options] of registrations) {
            target.removeEventListener?.(eventName, listener, options);
        }
    };
};

const finalizeInitialRestoreHandledWithoutNativeRestore = (
    reason = 'loadEBook.initialRestoreHandled',
    reader = globalThis.reader
) => {
    const handled = globalThis.__manabiInitialRestoreHandled ?? null;
    if (!handled || !reader?.view?.renderer || reader.isClosed === true) {
        return false;
    }
    ensureRestorePositionSaveUserInputTracking();
    globalThis.__manabiSuppressNextRestoreRelocateSave = true;
    globalThis.__manabiRequireUserInputBeforePositionSave = true;
    globalThis.__manabiRestoreInProgress = false;
    reader.completeLastPositionLoad(reason);
    const visibleSettleResult = reader.settleInitialDisplayFromVisibleContent?.(`${reason}.visibleContent`);
    if (visibleSettleResult?.settled === true) {
        clearInitialRestoreRenderReadyGate(reason);
        markReaderRenderReady(reason);
    }
    reader.refreshNativeMarkReadState?.(`${reason}.markRead`);
    globalThis.__manabiRestoreDebugLog?.('ebook.initialRestore.finalized', {
        reason,
        sectionIndex: handled.sectionIndex ?? null,
        localSectionIndex: handled.localSectionIndex ?? null,
        rendererTotal: handled.rendererTotal ?? null,
        fractionalCompletion: Number.isFinite(handled.fractionalCompletion) ? safeRound(handled.fractionalCompletion, 6) : null,
        cfiLength: typeof handled.cfi === 'string' ? handled.cfi.length : 0,
        hasLoadedLastPosition: reader?.hasLoadedLastPosition === true,
        suppressNextSave: globalThis.__manabiSuppressNextRestoreRelocateSave === true,
        requireUserInputBeforeSave: globalThis.__manabiRequireUserInputBeforePositionSave === true,
    });
    return true;
};

window.loadLastPosition = async ({
    cfi,
    fractionalCompletion,
    navigationTimeoutMs = 45000,
    stateSettleTimeoutMs = 45000,
}) => {
    const restoreReader = globalThis.reader ?? null;
    const restoreLoadToken = globalThis.manabiLoadEBookToken ?? null;
    if (!restoreReader || restoreReader.isClosed === true) {
        return {
            accepted: false,
            superseded: true,
            reason: 'missing-reader',
        };
    }
    // An empty native follow-up has no authority to supersede navigation,
    // replay a receipt after relocation, or re-enable saves after failure.
    if (fractionalCompletion == null && !(typeof cfi === 'string' && cfi.trim())
        && (globalThis.__manabiInitialRestoreHandled
            || globalThis.__manabiInitialRestoreResult?.terminalState === 'failed'
            || lastPositionRestoreCoordinator.current?.context?.reader === restoreReader)) {
        return;
    }
    const restoreOwner = lastPositionRestoreCoordinator.begin({
        reader: restoreReader,
        loadToken: restoreLoadToken,
    });
    const isCurrentRestore = () => lastPositionRestoreCoordinator.isCurrent(restoreOwner)
        && globalThis.reader === restoreReader
        && globalThis.manabiLoadEBookToken === restoreLoadToken
        && restoreReader.isClosed !== true;
    const assertCurrentRestore = (reason = 'reader-or-load-superseded') => {
        if (isCurrentRestore()) return;
        lastPositionRestoreCoordinator.cancel(restoreOwner, reason);
        throw makeRestoreTransactionSupersededError(
            restoreOwner.cancelReason ?? reason
        );
    };
    const waitForOwnedRestore = async (operation) => {
        assertCurrentRestore();
        const value = await lastPositionRestoreCoordinator.wait(
            restoreOwner,
            operation
        );
        assertCurrentRestore();
        return value;
    };
    const previouslyHandledInitialRestore = globalThis.__manabiInitialRestoreHandled ?? null;
    let restoreLocatorKind = 'unknown';
    let shouldKeepRestoreSaveGuard = false;
    const captureRestoreState = (stage, _extra = {}) => {
        assertCurrentRestore(`capture-state:${stage}`);
        const detail = restoreReader?.view?.lastLocation ?? null;
        const currentFraction = typeof detail?.fraction === 'number' ? detail.fraction : null;
        const locationCurrent = typeof detail?.location?.current === 'number' ? detail.location.current : null;
        const locationTotal = typeof detail?.location?.total === 'number' ? detail.location.total : null;
        const sectionIndex = typeof detail?.section?.current === 'number'
            ? detail.section.current
            : (typeof detail?.sectionIndex === 'number' ? detail.sectionIndex : null);
        return {
            detail,
            currentFraction,
            locationCurrent,
            locationTotal,
            sectionIndex,
        };
    };

    try {
        ensureRestorePositionSaveUserInputTracking();
        globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.incoming', {
            incomingFractionType: typeof fractionalCompletion,
            incomingFractionValue: fractionalCompletion ?? null,
            incomingCFILength: typeof cfi === 'string' ? cfi.length : 0,
        });
        const locator = resolveBookRestoreLocator(restoreReader.view, { cfi, fractionalCompletion });
        fractionalCompletion = locator.fraction;
        globalThis.__manabiRequestedRestoreFraction = Number.isFinite(fractionalCompletion)
            ? Math.max(0, Math.min(1, fractionalCompletion))
            : null;
        globalThis.__manabiRestoreInProgress = true;
        const restoreNavigationTimeoutMs = Number.isFinite(navigationTimeoutMs) && navigationTimeoutMs > 0
            ? navigationTimeoutMs
            : 45000;
        const restoreStateSettleTimeoutMs = Number.isFinite(stateSettleTimeoutMs) && stateSettleTimeoutMs > 0
            ? stateSettleTimeoutMs
            : 45000;
        const runRestoreNavigation = async (
            intent,
            operation,
            {
                timeoutMs = restoreNavigationTimeoutMs,
                throwOnError = true,
            } = {},
        ) => {
            const navigationResult = await waitForOwnedRestore(
                () => runAcceptedRestoreNavigation(
                    () => runWithNavigationIntent(intent, operation, { timeoutMs })
                )
            );
            if (navigationResult.ok) {
                return {
                    ok: true,
                    result: navigationResult.value,
                };
            }
            if (throwOnError) {
                throw navigationResult.error;
            }
            return {
                ok: false,
                error: navigationResult.error,
            };
        };
        const waitForFrames = async (count = 2) => {
            for (let index = 0; index < count; index += 1) {
                await waitForOwnedRestore(
                    () => new Promise((resolve) => requestAnimationFrame(() => resolve()))
                );
            }
        };
        const waitForPaintAfterNavigation = async () => {
            await waitForFrames(2);
        };
        const hasFractionalCompletion = Number.isFinite(fractionalCompletion) && fractionalCompletion >= 0;
        if (locator.invalid) throw new Error('Invalid saved EPUB position');
        let restoreUsesFraction = locator.usesFraction;
        const restoreStateHasUsableLocation = (state) => {
            if (!state) return false;
            if (restoreUsesFraction) {
                return typeof state.currentFraction === 'number';
            }
            return typeof state.currentFraction === 'number'
                || typeof state.sectionIndex === 'number'
                || typeof state.locationCurrent === 'number';
        };
        const restoreStateFractionSatisfied = (state) => !restoreUsesFraction
            || fractionRestoreLocationSatisfied({
                requestedFraction: fractionalCompletion,
                target: restoreReader.view.resolveNavigation({ fraction: fractionalCompletion }),
                location: state?.detail,
                paginated: usesPaginatedRestoreGeometry(restoreReader.view),
            });
        const waitForRestoreStateIfNeeded = async (
            state,
            reason,
            stage,
            {
                requireFractionSatisfied = false,
                timeoutMs = restoreStateSettleTimeoutMs,
            } = {},
        ) => {
            if (
                restoreStateHasUsableLocation(state)
                && (!requireFractionSatisfied || restoreStateFractionSatisfied(state))
            ) {
                return state;
            }
            globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.restoreState.wait.start', {
                reason,
                stage,
                timeoutMs,
                requireFractionSatisfied,
                requestedFraction: hasFractionalCompletion ? safeRound(fractionalCompletion, 6) : null,
                currentFraction: typeof state?.currentFraction === 'number' ? safeRound(state.currentFraction, 6) : null,
                currentSectionIndex: state?.sectionIndex ?? null,
                locationCurrent: state?.locationCurrent ?? null,
                locationTotal: state?.locationTotal ?? null,
                renderReady: document.documentElement?.dataset?.mnbReaderRenderReady === '1',
            });
            await waitForPaintAfterNavigation();
            const visibleSettleResult = typeof restoreReader?.settleInitialDisplayFromVisibleContent === 'function'
                ? restoreReader.settleInitialDisplayFromVisibleContent(`loadLastPosition.${reason}`)
                : null;
            assertCurrentRestore(`visible-settle:${reason}`);
            let waitedState = captureRestoreState(stage, {
                waitedForDisplay: false,
                visibleContentSettled: visibleSettleResult?.settled === true,
            });
            let displaySettledResult = null;
            if (
                (!restoreStateHasUsableLocation(waitedState)
                    || (requireFractionSatisfied && !restoreStateFractionSatisfied(waitedState)))
                && typeof restoreReader?.waitForNextDisplaySettled === 'function'
            ) {
                displaySettledResult = await waitForOwnedRestore(
                    () => restoreReader.waitForNextDisplaySettled(
                        `loadLastPosition.${reason}`,
                        { timeoutMs }
                    )
                );
                waitedState = captureRestoreState(stage, {
                    waitedForDisplay: true,
                    visibleContentSettled: visibleSettleResult?.settled === true,
                    displaySettledReason: displaySettledResult?.reason ?? null,
                });
            }
            globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.restoreState.wait.finish', {
                reason,
                stage,
                settledReason: displaySettledResult?.reason ?? visibleSettleResult?.reason ?? null,
                requestedFraction: hasFractionalCompletion ? safeRound(fractionalCompletion, 6) : null,
                currentFraction: typeof waitedState.currentFraction === 'number' ? safeRound(waitedState.currentFraction, 6) : null,
                currentSectionIndex: waitedState.sectionIndex ?? null,
                locationCurrent: waitedState.locationCurrent ?? null,
                locationTotal: waitedState.locationTotal ?? null,
                locationUsable: restoreStateHasUsableLocation(waitedState),
                fractionSatisfied: restoreStateFractionSatisfied(waitedState),
                renderReady: document.documentElement?.dataset?.mnbReaderRenderReady === '1',
            });
            return waitedState;
        };
        const syntheticRestoreLocator = locator.synthetic;
        const spineOnlyRestoreSectionIndex = locator.spineSectionIndex;
        const hasPreciseCFI = locator.cfi.length > 0;
        restoreLocatorKind = locator.kind;
        globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.normalizedRestore', {
            restoreLocatorKind,
            cfiLength: typeof cfi === 'string' ? cfi.length : 0,
            requestedFraction: Number.isFinite(fractionalCompletion) ? safeRound(fractionalCompletion, 6) : null,
            hasFractionalCompletion,
            syntheticSectionIndex: syntheticRestoreLocator?.sectionIndex ?? null,
            syntheticLocalPage: syntheticRestoreLocator?.localSectionIndex ?? null,
            syntheticRendererTotal: syntheticRestoreLocator?.rendererTotal ?? null,
            spineSectionIndex: spineOnlyRestoreSectionIndex ?? null,
            hasPreciseCFI,
            hasSpineOnlyCFI: Number.isInteger(spineOnlyRestoreSectionIndex),
            requestedDisplayPercent: Number.isFinite(fractionalCompletion) ? roundedDisplayPercent(fractionalCompletion) : null,
        });
        globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.start', {
            restoreLocatorKind,
            cfiLength: typeof cfi === 'string' ? cfi.length : 0,
            requestedFraction: hasFractionalCompletion ? safeRound(fractionalCompletion, 6) : null,
            syntheticSectionIndex: syntheticRestoreLocator?.sectionIndex ?? null,
            syntheticLocalPage: syntheticRestoreLocator?.localSectionIndex ?? null,
            syntheticRendererTotal: syntheticRestoreLocator?.rendererTotal ?? null,
            spineSectionIndex: spineOnlyRestoreSectionIndex ?? null,
            initialRestoreHandled: !!globalThis.__manabiInitialRestoreHandled,
            hasLoadedLastPosition: restoreReader?.hasLoadedLastPosition === true,
            restoreInProgress: globalThis.__manabiRestoreInProgress === true,
        });
        const releaseDispatchedNavigation = (reason, {
            markReadyReason = null,
        } = {}) => {
            assertCurrentRestore(`release-navigation:${reason}`);
            globalThis.__manabiRestoreInProgress = false;
            restoreReader.completeLastPositionLoad(reason);
            globalThis.__manabiSuppressNextRestoreRelocateSave = true;
            globalThis.__manabiRequireUserInputBeforePositionSave = true;
            shouldKeepRestoreSaveGuard = true;
            const visibleSettleResult = markReadyReason
                ? restoreReader?.settleInitialDisplayFromVisibleContent?.(`${markReadyReason}.visibleContent`)
                : null;
            assertCurrentRestore(`release-navigation-visible-settle:${reason}`);
            if (markReadyReason && visibleSettleResult?.settled === true) {
                clearInitialRestoreRenderReadyGate(markReadyReason);
                markReaderRenderReady(markReadyReason);
            }
            restoreReader?.setLoadingIndicator?.(false, reason);
        };
        const reconcileRestoreFractionIfNeeded = async (restoreState, reason, stageOnReconcile) => {
            assertCurrentRestore(`reconcile:${reason}`);
            // Compare the section and its local page. Whole-book completion
            // cannot be multiplied by a single chapter's page count.
            if (restoreStateFractionSatisfied(restoreState)) return;
            const hasCurrentFraction = typeof restoreState?.currentFraction === 'number';
            const delta = hasCurrentFraction
                ? Math.abs(restoreState.currentFraction - fractionalCompletion)
                : Number.POSITIVE_INFINITY;
            await runRestoreNavigation({
                source: 'restore.reconcile',
                reason,
                target: 'view.goToFraction',
                fraction: fractionalCompletion,
                stageOnReconcile,
            }, () => restoreReader.view.goToFraction(fractionalCompletion, { requireNavigationReceipt: true }), {
                throwOnError: false,
            });
            await waitForFrames(2);
            const reconciledState = captureRestoreState(stageOnReconcile, {
                drift: Number.isFinite(delta) ? safeRound(delta, 6) : null,
                missingCurrentFraction: !hasCurrentFraction,
            });
            return waitForRestoreStateIfNeeded(
                reconciledState,
                `restore.reconcile.${reason}`,
                stageOnReconcile,
                { requireFractionSatisfied: true },
            );
        };
        const navigateWithFallback = navigateLocator => runLocatorWithFractionFallback({
            navigateLocator,
            navigateFraction: hasFractionalCompletion
                ? () => restoreReader.view.goToFraction(fractionalCompletion, { requireNavigationReceipt: true })
                : null,
            isCurrent: () => {
                assertCurrentRestore('locator-fraction-fallback');
                return true;
            },
            onFallback: () => {
                restoreUsesFraction = true;
                restoreLocatorKind = 'fraction';
            },
        });
        let syntheticDisplaySettledForRestore = false;
        const initialRestoreHandled = globalThis.__manabiInitialRestoreHandled ?? null;
        const hasExplicitRestoreTarget = !!syntheticRestoreLocator
            || hasFractionalCompletion
            || hasPreciseCFI
            || Number.isInteger(spineOnlyRestoreSectionIndex);
        // A fraction-only request has no CFI. Match its original anchor,
        // then verify the current page, whose completion is its trailing edge.
        const requestedCFI = typeof cfi === 'string' ? cfi : '';
        const initialRestoreCfiMatches = (requestedCFI.length > 0 || restoreUsesFraction)
            && initialRestoreHandled?.cfi === requestedCFI;
        const initialRestoreFractionMatches = !restoreUsesFraction
            || (hasFractionalCompletion && initialRestoreHandled?.requestedFraction === fractionalCompletion);
        const initialState = initialRestoreHandled
            ? captureRestoreState('initial-restore-already-handled', {
                sectionIndex: initialRestoreHandled.sectionIndex ?? null,
            })
            : null;
        const initialRestoreCurrentFractionMatches = !restoreUsesFraction
            || (!!initialState?.detail && restoreStateFractionSatisfied(initialState));
        const initialRestoreHandledFractionDelta = hasFractionalCompletion && Number.isFinite(initialRestoreHandled?.fractionalCompletion)
            ? Math.abs(initialRestoreHandled.fractionalCompletion - fractionalCompletion)
            : null;
        const initialRestoreCurrentFractionDelta = hasFractionalCompletion && typeof initialState?.currentFraction === 'number'
            ? Math.abs(initialState.currentFraction - fractionalCompletion)
            : null;
        globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.initialRestoreHandledCheck', {
            hasInitialRestoreHandled: !!initialRestoreHandled,
            hasExplicitRestoreTarget,
            cfiMatches: initialRestoreCfiMatches,
            fractionMatches: initialRestoreFractionMatches,
            currentFractionMatches: initialRestoreCurrentFractionMatches,
            handledFraction: Number.isFinite(initialRestoreHandled?.fractionalCompletion) ? safeRound(initialRestoreHandled.fractionalCompletion, 6) : null,
            currentFraction: typeof initialState?.currentFraction === 'number' ? safeRound(initialState.currentFraction, 6) : null,
            requestedFraction: Number.isFinite(fractionalCompletion) ? safeRound(fractionalCompletion, 6) : null,
            handledFractionDelta: initialRestoreHandledFractionDelta != null ? safeRound(initialRestoreHandledFractionDelta, 6) : null,
            currentFractionDelta: initialRestoreCurrentFractionDelta != null ? safeRound(initialRestoreCurrentFractionDelta, 6) : null,
            currentSectionIndex: initialState?.sectionIndex ?? null,
            handledSectionIndex: initialRestoreHandled?.sectionIndex ?? null,
        });
        if (
            initialRestoreHandled
            && restoreReader.hasLoadedLastPosition
            && !restoreReader.bookEndcap?.visible
            && initialRestoreHandled.usedFraction === restoreUsesFraction
            && handledRestoreByLocation.get(initialState?.detail) === initialRestoreHandled
            && initialRestoreCfiMatches
            && initialRestoreFractionMatches
            && initialRestoreCurrentFractionMatches
        ) {
            restoreReader.completeLastPositionLoad('initial-restore-already-handled');
            globalThis.__manabiSuppressNextRestoreRelocateSave = true;
            globalThis.__manabiRequireUserInputBeforePositionSave = true;
            shouldKeepRestoreSaveGuard = true;
            const visibleSettleResult = restoreReader.settleInitialDisplayFromVisibleContent?.('loadLastPosition.initialRestoreAlreadyHandled.visibleContent');
            if (visibleSettleResult?.settled === true) {
                clearInitialRestoreRenderReadyGate('loadLastPosition.initialRestoreAlreadyHandled');
                markReaderRenderReady('loadLastPosition.initialRestoreAlreadyHandled');
            }
            restoreReader?.maybeFlashInitialForwardSideNavChevron?.(initialState);
            globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.return', {
                path: 'initialRestoreAlreadyHandled',
                restoreLocatorKind,
                handledSectionIndex: initialRestoreHandled.sectionIndex ?? null,
                handledFraction: Number.isFinite(initialRestoreHandled.fractionalCompletion) ? safeRound(initialRestoreHandled.fractionalCompletion, 6) : null,
                currentFraction: typeof initialState?.currentFraction === 'number' ? safeRound(initialState.currentFraction, 6) : null,
                currentSectionIndex: initialState?.sectionIndex ?? null,
            });
            return;
        }
        if (syntheticRestoreLocator) {
            globalThis.__manabiSuppressNextRestoreRelocateSave = true;
            globalThis.__manabiRequireUserInputBeforePositionSave = true;
            shouldKeepRestoreSaveGuard = true;
            const navigationResult = await runRestoreNavigation({
                source: 'restore.synthetic-locator',
                target: 'renderer.goTo',
                sectionIndex: syntheticRestoreLocator.sectionIndex,
                localPage: syntheticRestoreLocator.localSectionIndex,
                rendererTotal: syntheticRestoreLocator.rendererTotal,
                fraction: hasFractionalCompletion ? fractionalCompletion : null,
            }, () => navigateWithFallback(
                () => restoreReader.view.renderer.goTo?.({
                    index: syntheticRestoreLocator.sectionIndex,
                    localPage: syntheticRestoreLocator.localSectionIndex,
                })
            ), {
                throwOnError: false,
            });
            if (navigationResult?.ok !== true) {
                throw navigationResult?.error ?? new Error('Synthetic restore navigation failed');
            }
            await waitForPaintAfterNavigation();
            const visibleSettleResult = restoreReader.settleInitialDisplayFromVisibleContent?.('loadLastPosition.syntheticNavigationSettled');
            syntheticDisplaySettledForRestore = visibleSettleResult?.settled === true;
            releaseDispatchedNavigation('loadLastPosition.syntheticNavigation.release', {
                markReadyReason: 'loadLastPosition.syntheticNavigationSettled',
            });
            const syntheticState = captureRestoreState('after-synthetic-locator', {
                sectionIndex: syntheticRestoreLocator.sectionIndex,
                localSectionIndex: syntheticRestoreLocator.localSectionIndex,
                rendererTotal: syntheticRestoreLocator.rendererTotal,
                navigationOk: syntheticDisplaySettledForRestore,
                navigationPending: false,
            });
            globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.path.finish', {
                path: 'synthetic',
                navigationOk: syntheticDisplaySettledForRestore,
                requestedFraction: hasFractionalCompletion ? safeRound(fractionalCompletion, 6) : null,
                currentFraction: typeof syntheticState.currentFraction === 'number' ? safeRound(syntheticState.currentFraction, 6) : null,
                currentSectionIndex: syntheticState.sectionIndex ?? null,
                locationCurrent: syntheticState.locationCurrent ?? null,
                locationTotal: syntheticState.locationTotal ?? null,
            });
        } else if (Number.isInteger(spineOnlyRestoreSectionIndex)) {
            globalThis.__manabiSuppressNextRestoreRelocateSave = true;
            globalThis.__manabiRequireUserInputBeforePositionSave = true;
            shouldKeepRestoreSaveGuard = true;
            const navigationResult = await runRestoreNavigation({
                source: restoreUsesFraction ? 'restore.spine-cfi-fraction' : 'restore.spine-cfi',
                target: restoreUsesFraction ? 'view.goToFraction' : 'renderer.goTo',
                sectionIndex: spineOnlyRestoreSectionIndex,
                cfiLength: typeof cfi === 'string' ? cfi.length : 0,
                fraction: restoreUsesFraction ? fractionalCompletion : null,
            }, async () => {
                if (restoreUsesFraction) {
                    return restoreReader.view.goToFraction(fractionalCompletion, { requireNavigationReceipt: true });
                }
                return navigateWithFallback(() => restoreSectionStart(restoreReader.view, spineOnlyRestoreSectionIndex));
            }, {
                throwOnError: false,
            });
            if (navigationResult?.ok !== true) {
                throw navigationResult?.error ?? new Error('Spine restore navigation failed');
            }
            await waitForPaintAfterNavigation();
            const spineState = await waitForRestoreStateIfNeeded(
                captureRestoreState('after-spine-cfi'),
                'restore.spine-cfi.after-navigation',
                'after-spine-cfi',
            );
            const reconciledSpineState = await reconcileRestoreFractionIfNeeded(
                spineState,
                'spine-cfi-fraction-drift',
                'after-spine-cfi-fraction-reconcile',
            );
            const finalSpineState = await waitForRestoreStateIfNeeded(
                reconciledSpineState ?? captureRestoreState('after-spine-cfi-final'),
                'restore.spine-cfi.final',
                'after-spine-cfi-final',
                { requireFractionSatisfied: restoreUsesFraction },
            );
            globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.path.finish', {
                path: 'spine-cfi',
                cfiLength: typeof cfi === 'string' ? cfi.length : 0,
                sectionIndex: spineOnlyRestoreSectionIndex,
                requestedFraction: hasFractionalCompletion ? safeRound(fractionalCompletion, 6) : null,
                currentFraction: typeof finalSpineState.currentFraction === 'number' ? safeRound(finalSpineState.currentFraction, 6) : null,
                currentSectionIndex: finalSpineState.sectionIndex ?? null,
                locationCurrent: finalSpineState.locationCurrent ?? null,
                locationTotal: finalSpineState.locationTotal ?? null,
            });
        } else if (hasPreciseCFI) {
            globalThis.__manabiSuppressNextRestoreRelocateSave = true;
            globalThis.__manabiRequireUserInputBeforePositionSave = true;
            shouldKeepRestoreSaveGuard = true;
            const navigationResult = await runRestoreNavigation({
                source: 'restore.cfi',
                target: 'view.goTo',
                cfiLength: cfi.length,
                fraction: hasFractionalCompletion ? fractionalCompletion : null,
            }, () => navigateWithFallback(
                () => restoreReader.view.goTo(locator.cfi, { requireNavigationReceipt: true })
            ), {
                throwOnError: false,
            });
            if (navigationResult?.ok !== true) {
                const error = navigationResult?.error;
                console.error(error)
                globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.cfi.error', {
                    cfiLength: cfi.length,
                    spineSectionIndex: spineOnlyRestoreSectionIndex ?? null,
                    requestedFraction: hasFractionalCompletion ? safeRound(fractionalCompletion, 6) : null,
                    error: error?.message || String(error),
                });
                throw error ?? new Error('CFI restore navigation failed');
            }
            await waitForPaintAfterNavigation();
            const cfiState = await waitForRestoreStateIfNeeded(
                captureRestoreState('after-cfi'),
                'restore.cfi.after-navigation',
                'after-cfi',
            );
            const reconciledCfiState = await reconcileRestoreFractionIfNeeded(
                cfiState,
                'cfi-fraction-drift',
                'after-cfi-fraction-reconcile',
            );
            const finalCfiState = await waitForRestoreStateIfNeeded(
                reconciledCfiState ?? captureRestoreState('after-cfi-final'),
                'restore.cfi.final',
                'after-cfi-final',
                { requireFractionSatisfied: restoreUsesFraction },
            );
            globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.path.finish', {
                path: 'cfi',
                cfiLength: cfi.length,
                requestedFraction: hasFractionalCompletion ? safeRound(fractionalCompletion, 6) : null,
                currentFraction: typeof finalCfiState.currentFraction === 'number' ? safeRound(finalCfiState.currentFraction, 6) : null,
                currentSectionIndex: finalCfiState.sectionIndex ?? null,
                locationCurrent: finalCfiState.locationCurrent ?? null,
                locationTotal: finalCfiState.locationTotal ?? null,
            });
        } else if (hasFractionalCompletion) {
            try {
                globalThis.__manabiSuppressNextRestoreRelocateSave = true;
                globalThis.__manabiRequireUserInputBeforePositionSave = true;
                shouldKeepRestoreSaveGuard = true;
                await runRestoreNavigation({
                    source: 'restore.fraction',
                    target: 'view.goToFraction',
                    fraction: fractionalCompletion,
                }, () => restoreReader.view.goToFraction(fractionalCompletion, { requireNavigationReceipt: true }));
                await waitForPaintAfterNavigation();
                const fractionState = await waitForRestoreStateIfNeeded(
                    captureRestoreState('after-fraction'),
                    'restore.fraction.after-navigation',
                    'after-fraction',
                    { requireFractionSatisfied: true },
                );
                globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.path.finish', {
                    path: 'fraction',
                    requestedFraction: safeRound(fractionalCompletion, 6),
                    currentFraction: typeof fractionState.currentFraction === 'number' ? safeRound(fractionState.currentFraction, 6) : null,
                    currentSectionIndex: fractionState.sectionIndex ?? null,
                    locationCurrent: fractionState.locationCurrent ?? null,
                    locationTotal: fractionState.locationTotal ?? null,
                });
            } catch (error) {
                const fallbackState = captureRestoreState('after-fraction-restore-skipped');
                globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.path.error', {
                    path: 'fraction',
                    error: error?.message || String(error),
                    currentFraction: typeof fallbackState.currentFraction === 'number' ? safeRound(fallbackState.currentFraction, 6) : null,
                    currentSectionIndex: fallbackState.sectionIndex ?? null,
                });
                throw error;
            }
        } else {
            await waitForOwnedRestore(
                () => restoreReader?.displayInitialSection?.('loadLastPosition.noRestoreTarget')
            );
            const defaultState = captureRestoreState('after-no-restore-target');
            globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.path.finish', {
                path: 'default',
                currentFraction: typeof defaultState.currentFraction === 'number' ? safeRound(defaultState.currentFraction, 6) : null,
                currentSectionIndex: defaultState.sectionIndex ?? null,
                locationCurrent: defaultState.locationCurrent ?? null,
                locationTotal: defaultState.locationTotal ?? null,
            });
        }
        const doneState = await waitForRestoreStateIfNeeded(
            captureRestoreState('done'),
            'loadLastPosition.done',
            'done',
            { requireFractionSatisfied: restoreUsesFraction },
        );
        const doneHasUsableLocation = restoreStateHasUsableLocation(doneState);
        const doneFractionSatisfied = restoreStateFractionSatisfied(doneState);
        assertCurrentRestore('publish-done-state');
        // A renderer can accept navigation yet settle on an unrelated page.
        // Keep that fallback readable without allowing it to replace the bookmark.
        if (hasExplicitRestoreTarget && (!doneHasUsableLocation || !doneFractionSatisfied)) {
            throw new Error('Restore did not reach the requested position');
        }
        restoreReader.hasLoadedLastPosition = true;
        const doneVisibleSettleResult = restoreReader.settleInitialDisplayFromVisibleContent?.('loadLastPosition.done.visibleContent');
        assertCurrentRestore('publish-done-visible-settle');
        if (
            restoreReader.hasLoadedLastPosition
            && doneVisibleSettleResult?.settled === true
            && (!syntheticRestoreLocator || syntheticDisplaySettledForRestore)
        ) {
            clearInitialRestoreRenderReadyGate('loadLastPosition.done');
            markReaderRenderReady('loadLastPosition.done');
        }
        if (restoreReader.hasLoadedLastPosition) {
            restoreReader.refreshNativeMarkReadState?.('load-last-position-done');
        }
        if (hasExplicitRestoreTarget) {
            recordHandledRestore(doneState.detail, {
                usedFraction: restoreUsesFraction,
                requestedFraction: fractionalCompletion,
                cfi: typeof cfi === 'string' ? cfi : '',
                fractionalCompletion: typeof doneState.currentFraction === 'number'
                    ? doneState.currentFraction
                    : (Number.isFinite(fractionalCompletion) ? fractionalCompletion : null),
                sectionIndex: doneState.sectionIndex ?? null,
                localSectionIndex: syntheticRestoreLocator?.localSectionIndex ?? null,
                rendererTotal: syntheticRestoreLocator?.rendererTotal ?? null,
                fractionalAnchorSuppressed: !!syntheticRestoreLocator,
                handledAtMs: Date.now(),
                source: 'loadLastPosition',
            });
            manabiPublishInitialRestoreResult(manabiCreateInitialRestoreResult({
                requestID: null,
                terminalState: 'satisfied',
                requestedLocator: locator.kind,
                resolvedLocator: restoreLocatorKind,
                requestedFraction: Number.isFinite(fractionalCompletion) ? fractionalCompletion : null,
                requestedCFI: cfi,
                location: {
                    fraction: typeof doneState.currentFraction === 'number' ? doneState.currentFraction : null,
                    sectionIndex: doneState.sectionIndex ?? null,
                },
                handledFractionalCompletion: doneState.currentFraction ?? fractionalCompletion,
                navigationOk: true,
                error: null,
                reason: 'loadLastPosition',
            }));
        }
        restoreReader?.maybeFlashInitialForwardSideNavChevron?.(doneState);
        globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.done', {
            restoreLocatorKind,
            requestedFraction: Number.isFinite(fractionalCompletion) ? safeRound(fractionalCompletion, 6) : null,
            currentFraction: typeof doneState.currentFraction === 'number' ? safeRound(doneState.currentFraction, 6) : null,
            currentSectionIndex: doneState.sectionIndex ?? null,
            locationCurrent: doneState.locationCurrent ?? null,
            locationTotal: doneState.locationTotal ?? null,
            hasLoadedLastPosition: restoreReader?.hasLoadedLastPosition === true,
            locationUsable: doneHasUsableLocation,
            fractionSatisfied: doneFractionSatisfied,
            updatedInitialRestoreHandled: hasExplicitRestoreTarget,
            suppressNextSave: globalThis.__manabiSuppressNextRestoreRelocateSave === true,
            requireUserInputBeforeSave: globalThis.__manabiRequireUserInputBeforePositionSave === true,
        });
    } catch (error) {
        if (isRestoreTransactionSupersededError(error) || !isCurrentRestore()) {
            return {
                accepted: false,
                superseded: true,
                reason: error?.reason ?? restoreOwner.cancelReason ?? 'superseded',
            };
        }
        console.error(error);
        restoreReader.hasLoadedLastPosition = false;
        restoreReader.completeLastPositionLoadAttempt('loadLastPosition.failed');
        // A failed attempt must not replace the last locator that was already
        // proven valid. Native persistence remains untouched as well.
        globalThis.__manabiInitialRestoreHandled = previouslyHandledInitialRestore;
        const failedState = captureRestoreState('failed');
        manabiPublishInitialRestoreResult(manabiCreateInitialRestoreResult({
            requestID: null,
            terminalState: 'failed',
            requestedLocator: restoreLocatorKind,
            resolvedLocator: null,
            requestedFraction: Number.isFinite(fractionalCompletion) ? fractionalCompletion : null,
            requestedCFI: cfi,
            location: {
                fraction: typeof failedState.currentFraction === 'number' ? failedState.currentFraction : null,
                sectionIndex: failedState.sectionIndex ?? null,
            },
            navigationOk: false,
            error: error?.message || String(error),
            reason: 'loadLastPosition.failed',
        }));
        finishInitialRestoreRenderReadyGateWithTerminalResult('loadLastPosition.failed');
        restoreReader?.setLoadingIndicator?.(false, 'loadLastPosition.failed', { terminal: true });
        throw error;
    } finally {
        const ownsFinalization = isCurrentRestore();
        if (ownsFinalization) {
            globalThis.__manabiRestoreInProgress = false;
            if (!shouldKeepRestoreSaveGuard) {
                globalThis.__manabiSuppressNextRestoreRelocateSave = false;
            }
            globalThis.__manabiRequireUserInputBeforePositionSave = true;
            if (isCurrentRestore() && restoreReader?.hasLoadedLastPosition === true) {
                restoreReader.completeLastPositionLoad('load-last-position-finally');
            }
            if (isCurrentRestore()) {
                const loadLastPositionOptions = restoreReader?.hasLoadedLastPosition === true
                    ? undefined
                    : { terminal: true };
                restoreReader?.setLoadingIndicator?.(false, 'loadLastPosition.finally', loadLastPositionOptions);
            }
            if (isCurrentRestore() && restoreReader?.hasLoadedLastPosition === true) {
                restoreReader.refreshNativeMarkReadState?.('load-last-position-finally');
            }
            if (isCurrentRestore()) {
                globalThis.__manabiRestoreDebugLog?.('ebook.loadLastPosition.finally', {
                    restoreLocatorKind,
                    hasLoadedLastPosition: restoreReader?.hasLoadedLastPosition === true,
                    restoreInProgress: globalThis.__manabiRestoreInProgress === true,
                    suppressNextSave: globalThis.__manabiSuppressNextRestoreRelocateSave === true,
                    requireUserInputBeforeSave: globalThis.__manabiRequireUserInputBeforePositionSave === true,
                });
            }
            lastPositionRestoreCoordinator.finish(restoreOwner);
        }
    }
}

window.refreshBookReadingProgress = async (articleReadingProgress) => {
    if (!globalThis.reader) {
        return;
    }
    globalThis.reader.applyBookReadingProgress(articleReadingProgress, 'native-refresh');
    await globalThis.reader.updateNavButtons();
}

window.manabiToggleReaderTableOfContents = () => {
    globalThis.reader?.toggleTableOfContents?.();
}

window.manabiHandlePhysicalArrowKey = async (direction) => {
    return await globalThis.reader?.handlePhysicalArrowKey?.(direction) ?? false;
}

window.manabi_performLookupNavigationPageTurn = async (request = {}) => {
    return await globalThis.reader?.performLookupNavigationPageTurn?.(request) ?? {
        opened: false,
        pageTurnRequested: false,
        moved: false,
        failureReason: 'missingReader',
    };
}

window.manabiGetReaderGoToSheetSnapshot = async () => {
    return await globalThis.reader?.buildGoToSheetSnapshot?.() ?? {
        isRTL: false,
        currentChapterHref: null,
        currentChapterTitle: null,
        currentPercent: null,
        chapters: [],
    };
}

window.manabiScheduleReaderPageGoTo = (pageNumber) => {
    if (readerJumpNumber(pageNumber) == null) return;
    markRestorePositionSaveUserInput('bridge.scheduleReaderPageGoTo');
    globalThis.reader?.scheduleGoToFraction?.cancel?.();
    globalThis.reader?.scheduleGoToPageNumber?.(pageNumber);
}

window.manabiGoToReaderPage = async (pageNumber) => {
    if (readerJumpNumber(pageNumber) == null) return false;
    markRestorePositionSaveUserInput('bridge.goToReaderPage');
    return await globalThis.reader?.goToPageNumber?.(pageNumber, 'window.manabiGoToReaderPage');
}

window.manabiScheduleReaderLocationGoTo = (locationNumber) => {
    if (readerJumpNumber(locationNumber) == null) return;
    markRestorePositionSaveUserInput('bridge.scheduleReaderLocationGoTo');
    globalThis.reader?.scheduleGoToFraction?.cancel?.();
    globalThis.reader?.scheduleGoToPageNumber?.(locationNumber);
}

window.manabiGoToReaderLocation = async (locationNumber) => {
    if (readerJumpNumber(locationNumber) == null) return false;
    markRestorePositionSaveUserInput('bridge.goToReaderLocation');
    return await globalThis.reader?.goToLocationNumber?.(locationNumber, 'window.manabiGoToReaderLocation');
}

window.manabiGoToReaderPercent = async (percent) => {
    if (readerJumpNumber(percent) == null) return false;
    markRestorePositionSaveUserInput('bridge.goToReaderPercent');
    return await globalThis.reader?.goToPercent?.(percent, 'window.manabiGoToReaderPercent');
}

window.manabiGoToReaderHref = async (href) => {
    markRestorePositionSaveUserInput('bridge.goToReaderHref');
    return await globalThis.reader?.goToHref?.(href, 'window.manabiGoToReaderHref');
}

const readerProgressScrubDocuments = new WeakMap();

// Preserve numeric strings, but don't let Number(null) or Number('')
// turn missing input into a jump to the start of the book.
function readerJumpNumber(value) {
    if (typeof value === 'string' && value.trim()) value = Number(value);
    return Number.isFinite(value) ? value : null;
}

const readerProgressScrubOwnerMatches = (reader, session, ownerID) => {
    if ((session?.ownerID ?? null) !== ownerID) return false;
    if (!session) return true;
    const document = readerProgressScrubDocuments.get(session);
    return document?.reader === reader && document.view === reader?.view;
};


// Newer native sheets send both a sheet UUID and a distinct gesture UUID.
// A discrete accessibility jump may arrive without a preceding preview.
const nativeProgressScrub = createReaderProgressScrubController({
    getReader: () => globalThis.reader,
    schedulePreview(reader, fraction, session) {
        markRestorePositionSaveUserInput('bridge.scheduleReaderFractionGoTo');
        reader.scheduleGoToPageNumber?.cancel?.();
        readerProgressScrubDocuments.set(session, { reader, view: reader.view });
        reader.scheduleGoToFraction?.(fraction, session);
    },
    onRelease(cancel) {
        markRestorePositionSaveUserInput(cancel ? 'bridge.endReaderProgressScrub.cancel' : 'bridge.endReaderProgressScrub.commit');
        globalThis.reader?.scheduleGoToPageNumber?.cancel?.();
    },
    navigate: (view, fraction, relocationID, isCurrent, signal) => runWithNavigationIntent({
        source: 'scrub-release', target: 'view.goToFraction', fraction,
    }, () => isCurrent() ? view.goToFraction(fraction, {
        requireNavigationReceipt: true, relocationID, signal,
    }) : false),
});

window.manabiRetireReaderProgressScrub = ownerIDs =>
    Array.isArray(ownerIDs) && nativeProgressScrub.retire(ownerIDs);

window.manabiScheduleReaderFractionGoTo = (fraction, ownerID = null, gestureID = undefined) => {
    const numeric = readerJumpNumber(fraction);
    if (numeric == null) return false;
    if (gestureID !== undefined) return nativeProgressScrub.schedule(ownerID, gestureID, numeric);
    const reader = globalThis.reader;
    const session = reader?.navHUD?.scrubSession ?? null;
    if (!reader || (session?.ownerID ?? null) !== ownerID) return false;
    if (session && !readerProgressScrubDocuments.has(session)) {
        readerProgressScrubDocuments.set(session, { reader, view: reader.view });
    }
    if (session && !readerProgressScrubOwnerMatches(reader, session, ownerID)) return false;
    markRestorePositionSaveUserInput('bridge.scheduleReaderFractionGoTo');
    reader.scheduleGoToPageNumber?.cancel?.();
    reader.scheduleGoToFraction?.(fraction, session);
    return true;
}

window.manabiCancelScheduledReaderFractionGoTo = (ownerID = null) => {
    const reader = globalThis.reader;
    const session = reader?.navHUD?.scrubSession ?? null;
    if ((session?.ownerID ?? null) !== ownerID) return false;
    if (session && !readerProgressScrubOwnerMatches(reader, session, ownerID)) return false;
    reader?.scheduleGoToFraction?.cancel?.();
    return true;
}

window.manabiBeginReaderProgressScrub = (ownerID = null, gestureID = undefined) => {
    if (gestureID !== undefined) {
        if (!nativeProgressScrub.begin(ownerID, gestureID)) return false;
        markRestorePositionSaveUserInput('bridge.beginReaderProgressScrub');
        return true;
    }
    const reader = globalThis.reader;
    const navHUD = reader?.navHUD;
    const currentSession = navHUD?.scrubSession ?? null;
    if (currentSession?.active && ownerID == null && currentSession.ownerID != null) return false;
    markRestorePositionSaveUserInput('bridge.beginReaderProgressScrub');
    if (currentSession?.active && (currentSession.ownerID ?? null) === ownerID) {
        if (!readerProgressScrubDocuments.has(currentSession)) {
            readerProgressScrubDocuments.set(currentSession, { reader, view: reader?.view });
        }
        return readerProgressScrubOwnerMatches(reader, currentSession, ownerID);
    }
    reader?.scheduleGoToPageNumber?.cancel?.();
    reader?.scheduleGoToFraction?.cancel?.();
    if (currentSession) {
        navHUD.endProgressScrubSession?.(navHUD.getCurrentLocationDescriptor?.() ?? null, { cancel: true });
    }
    reader?.observeNativeNavigationIntent?.();
    if (globalThis.reader !== reader || reader?.navHUD !== navHUD) return false;
    const originDescriptor = navHUD?.getCurrentLocationDescriptor?.() ?? null;
    navHUD?.beginProgressScrubSession?.(originDescriptor);
    const session = navHUD?.scrubSession ?? null;
    if (session) {
        session.ownerID = ownerID;
        readerProgressScrubDocuments.set(session, { reader, view: reader?.view });
    }
    return true;
}

window.manabiEndReaderProgressScrub = async (fraction, cancel = false, ownerID = null, gestureID = undefined) => {
    if (gestureID !== undefined) {
        const numeric = readerJumpNumber(fraction);
        return nativeProgressScrub.end(ownerID, gestureID, numeric, cancel || numeric == null);
    }
    const scrubReader = globalThis.reader;
    const navHUD = scrubReader?.navHUD;
    const session = navHUD?.scrubSession ?? null;
    const view = scrubReader?.view;
    if ((session?.ownerID ?? null) !== ownerID) return false;
    if (session && !readerProgressScrubOwnerMatches(scrubReader, session, ownerID)) return false;
    const numericFraction = readerJumpNumber(fraction);
    if (numericFraction == null) cancel = true;
    markRestorePositionSaveUserInput(cancel ? 'bridge.endReaderProgressScrub.cancel' : 'bridge.endReaderProgressScrub.commit');
    scrubReader?.scheduleGoToPageNumber?.cancel?.();
    scrubReader?.scheduleGoToFraction?.cancel?.();
    const clampedFraction = numericFraction != null
        ? Math.max(0, Math.min(1, numericFraction))
        : null;
    const scrubSessionIsCurrent = () => globalThis.reader === scrubReader
        && scrubReader?.navHUD === navHUD
        && scrubReader?.view === view
        && navHUD?.scrubSession === session
        && (session?.ownerID ?? null) === ownerID
        && (!session || readerProgressScrubOwnerMatches(scrubReader, session, ownerID));
    const finalizeScrubSession = (committed, relocationID = null) => {
        if (!scrubSessionIsCurrent()) return false;
        // A reflowable page number is valid only after the HUD has applied
        // this release's renderer snapshot. Fixed pages and scroll offsets
        // already have section-relative positions in the relocation.
        const confirmed = committed && relocationID && view?.lastLocation?.relocationID === relocationID;
        const confirmedPage = confirmed && (view.isFixedLayout || view.renderer?.scrolled === true)
            ? navHUD?._makeLocationDescriptor?.(view.lastLocation)
            : confirmed && view.renderer?.scrolled === false && navHUD?.lastRelocateDetail?.relocationID === relocationID
                ? navHUD.getCurrentLocationDescriptor() : null;
        const descriptor = committed
            ? (confirmedPage ?? navHUD?._descriptorFromFraction?.(clampedFraction) ?? { fraction: clampedFraction })
            : navHUD?.getCurrentLocationDescriptor?.();
        navHUD?.endProgressScrubSession?.(descriptor, {
            cancel: !committed,
            releaseFraction: committed ? clampedFraction : null,
        });
        return committed || !!cancel;
    };
    if (!cancel && Number.isFinite(clampedFraction) && view) {
        const explicitRelocateOwnership = navHUD?.requestExplicitRelocateHistoryMutation?.(
            session ? 'scrub-session-release' : 'scrub-release'
        );
        try {
            const accepted = await runWithNavigationIntent({
                source: 'scrub-release',
                target: 'view.goToFraction',
                fraction: clampedFraction,
            }, () => scrubSessionIsCurrent() ? view.goToFraction(clampedFraction, {
                // A settled preview may already be showing the release page.
                requireNavigationReceipt: !!session,
                relocationID: explicitRelocateOwnership?.relocationID ?? null,
            }) : false);
            if (accepted !== true) {
                navHUD?.cancelExplicitRelocateHistoryMutation?.(explicitRelocateOwnership);
            }
            return finalizeScrubSession(accepted === true, explicitRelocateOwnership?.relocationID);
        } catch (error) {
            navHUD?.cancelExplicitRelocateHistoryMutation?.(explicitRelocateOwnership);
            console.error(error);
        }
    }
    return finalizeScrubSession(false);
}

window.manabiTriggerReaderRelocateJump = async (direction) => {
    const navHUD = globalThis.reader?.navHUD;
    if (direction !== 'back' && direction !== 'forward') {
        return false;
    }
    return await navHUD?._handleRelocateJump?.(direction) ?? false;
}

window.manabiScheduleReaderPercentGoTo = (percent) => {
    const numericPercent = readerJumpNumber(percent);
    if (numericPercent == null) {
        return;
    }
    markRestorePositionSaveUserInput('bridge.scheduleReaderPercentGoTo');
    globalThis.reader?.scheduleGoToPageNumber?.cancel?.();
    globalThis.reader?.scheduleGoToFraction?.(numericPercent / 100);
}

window.manabiOpenReaderGoToSheet = (source = 'window.manabiOpenReaderGoToSheet') => {
    postOpenReaderGoToSheetRequest(source, null);
}

window.nextSection = async () => {
    const btn = globalThis.reader?.buttons?.next;
    if (btn && btn.offsetParent !== null && getComputedStyle(btn).visibility !== 'hidden') {
        btn.click();
    } else {
        await globalThis.reader?.view?.renderer?.nextSection?.();
    }
}

window.manabiReadAloudAdvanceToNextSection = async () => {
    const reader = globalThis.reader;
    const renderer = reader?.view?.renderer;
    const isCurrentRenderer = () => globalThis.reader === reader
        && reader?.isClosed !== true
        && reader?.view?.renderer === renderer;
    return await advanceCurrentRendererSection({
        renderer,
        getCurrentIndex: () => getPrimaryRendererContentIndex(renderer),
        isCurrent: isCurrentRenderer,
    });
}

window.manabi_markAllSectionsAsRead = async () => {
    return await globalThis.reader?.markAllSectionsAsRead?.() ?? 0;
}

window.manabi_buildMarkAllSectionsAsReadPayload = () => {
    return globalThis.reader?.buildMarkAllSectionsAsReadPayload?.() ?? null;
}

window.manabi_applyCommittedMarkAllSectionsAsReadPayload = (payload) => {
    return globalThis.reader?.applyCommittedMarkAllSectionsAsReadPayload?.(payload) ?? 0;
}

// Compatibility hook retained as a fail-closed no-op. Read state is published
// only after the matching native Realm transaction replies successfully.
window.manabi_applyOptimisticMarkAllSectionsAsReadPayload = (_payload) => 0;

window.manabi_applyMarkSectionAsReadResult = (result) => {
    return globalThis.reader?.applyMarkSectionAsReadResult?.(result) ?? false;
}

installEbookViewerInitialization(window);

// The host replies to this reader's request ID; another reader cannot consume it.
window.manabi_bookActionDidComplete = (requestID, result) =>
    globalThis.reader?.bookActionBridge?.acknowledge(requestID, result) ?? false;
window.manabi_setBookEndcapBusy = (busy, message, contextID, locationRevision) =>
    globalThis.reader?.bookReadingRuntime?.setEndcapBusy(busy, message, contextID, locationRevision) ?? false;

window.manabi_bookAccountPresentationDidChange = stamp =>
    globalThis.reader?.bookReadingRuntime?.accountDidChange(stamp) ?? false;
window.manabi_refreshBookReadingState = () => globalThis.reader?.bookReadingRuntime?.state.refresh() ?? false;
window.manabi_bookReadingStateDidUpdate = (requestID, result) =>
    globalThis.reader?.bookReadingRuntime?.state.apply(requestID, result) ?? false;

// KOReader Progress Sync (KOSync) bridge. Uses OPF spine indices and authored
// Unicode code-point offsets matching `CREngineXPointerCodec`.
window.manabiCaptureKOSyncLocation = () =>
    captureKOSyncLocation(() => globalThis.reader?.view);

window.manabiNavigateKOSyncLocation = async (location) => {
    const view = globalThis.reader?.view;
    if (!view || !view.book) return { ok: false, mode: 'unavailable' };
    try {
        return await globalThis.reader.navigateKOSync(location);
    } catch (error) {
        console.error(error);
        return { ok: false, mode: 'error' };
    }
};
