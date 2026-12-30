// TODO: "prevent spread" for column mode: https://github.com/johnfactotum/foliate-js/commit/b7ff640943449e924da11abc9efa2ce6b0fead6d

import {
    ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION as MANABI_ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION,
    LOCKED_PAGE_TURN_DUPLICATE_SUPPRESSION_MS as MANABI_LOCKED_PAGE_TURN_DUPLICATE_SUPPRESSION_MS,
    POST_PAGE_TURN_DUPLICATE_SUPPRESSION_MS as MANABI_POST_PAGE_TURN_DUPLICATE_SUPPRESSION_MS,
    computeColumnPageCount as manabiComputeColumnPageCount,
    computeNodeLastColumnPage as manabiComputeNodeLastColumnPage,
    cssPixelValuesMatch as manabiCssPixelValuesMatch,
    expandedSizeCacheKey as manabiExpandedSizeCacheKey,
    findLastSubstantiveContentNode as manabiFindLastSubstantiveContentNode,
    lockedPageTurnQueueDecision as manabiLockedPageTurnQueueDecision,
    normalizeSingleMediaPageTarget as manabiNormalizeSingleMediaPageTarget,
    pageSummaryIsVisiblyBlank as manabiPageSummaryIsVisiblyBlank,
    pageTurnBoundaryDecision as manabiPageTurnBoundaryDecision,
    paginatorAnchorForLocalPage as manabiPaginatorAnchorForLocalPage,
    paginatorPageTurnMovementResult as manabiPaginatorPageTurnMovementResult,
    paginatorRenderSignature as manabiPaginatorRenderSignature,
    preparePaginatorLayoutMeasurement as manabiPreparePaginatorLayoutMeasurement,
    readCachedExpandedSize as manabiReadCachedExpandedSize,
    readerLoadPathsMatch as manabiReaderLoadPathsMatch,
    revealPaginatorDocument as manabiRevealPaginatorDocument,
    resolveBlankPageTarget as manabiResolveBlankPageTarget,
    scrolledPageTurnDecision as manabiScrolledPageTurnDecision,
    shouldSuppressPostPageTurnDuplicate as manabiShouldSuppressPostPageTurnDuplicate,
    writeCachedExpandedSize as manabiWriteCachedExpandedSize,
} from './paginator-decisions.js'
import { edgeRubberBandOffset, horizontalWheelPageDelta, isLookupPopoverPresented, isNearBlackPaperLuma, LayeredPageTurnController, nestedScrollOwnsInput, pageTurnDirectionForSpine, paperLiftStrength, parseCSSColorLuma, slideGeometry, wheelPageDistance } from './layered-page-turn.js'
import {
    applySlidePreviewDirection,
    canBufferPageTurnPreviewMutation,
    computeSlidePreviewLayout,
    createPageTurnChapterLoadingSurface,
    createPageTurnPreviewSurface,
    disposePageTurnPreviewSurface,
    paintEdgeRubberBand,
    paintPageTurnPreview,
    preparePageTurnPreviewDocument,
    pageTurnPreviewStylesheetKey,
    supportsPageTurnPreviewDocument,
    pageTurnPreviewThemeAttributes,
    synchronizePageTurnPreviewTheme,
    syncPageTurnPreviewSegmentMutations,
} from './page-turn-preview.js'
import { installBookContentStyles } from './book-content-style.js'
import { readerDocumentStartedAtMs } from './reader-document-clock.js'
import { nativeEBookSlideBridge } from './page-turn-coordination.js'
import { hasSingleMediaWithoutText } from './renderer-content.js'
import { rendererNavigationNotOwned } from './renderer-navigation.js'
import {
    chapterWritingDirection,
    applyObservedWritingDirectionToDocument as manabiApplyPreferredWritingDirectionToDocument,
    writingDirectionInputsForDocument as manabiWritingDirectionInputsForDocument,
} from './paginator-writing-direction.js'

export {
    manabiNormalizeSingleMediaPageTarget,
    manabiPageSummaryIsVisiblyBlank,
    manabiPaginatorAnchorForLocalPage,
    manabiPreparePaginatorLayoutMeasurement,
    manabiResolveBlankPageTarget,
    manabiShouldSuppressPostPageTurnDuplicate,
}

const MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS = true;
const MANABI_ENABLE_PAGINATOR_DIAGNOSTICS = false;
// A 122k-element processed chapter costs nearly a second to copy/layout even
// without serialization. Bound optional paint work; the normal paginator still
// performs one physical turn for larger chapters. 12k-element fixtures prepare
// in roughly 100ms; keep this conservative until physical-device qualification.
const MANABI_MAX_SLIDE_PREVIEW_ELEMENTS = 20_000;
// Optional visual preparation must not hold a page turn behind a stalled asset.
const MANABI_SLIDE_PREVIEW_READY_TIMEOUT_MS = 1200;
const MANABI_CHAPTER_PREPARATION_TIMEOUT_MS = 1200;
let endcapSlideSequence = 0
// WebKit does not reliably fire iframe 'error' when a custom URL scheme fails.
// Allow generous headroom for cold uncached Japanese chapter processing (esp. in Debug).
const MANABI_VIEW_LOAD_TIMEOUT_MS = 60000;
const MANABI_DISPLAY_SETTLE_COVER_TIMEOUT_MS = 1500;
const MANABI_SLIDE_PREVIEW_PREWARM_DELAY_MS = 250;
const MANABI_NEIGHBOR_PREFETCH_DELAY_MS = 0;
const MANABI_NEIGHBOR_PREFETCH_AFTER_SECTION_DISPLAY_DELAY_MS = 1500;
const CSS_DEFAULTS = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
    ? {
        gapPct: 5,
        minGapPx: 36,
        topMarginPx: 4,
        bottomMarginPx: 32,
        verticalPaginatedGapPx: 12,
        verticalPaginatedTopMarginPx: 0,
        verticalPaginatedBottomMarginPx: 0,
        sideMarginPx: 32,
        maxInlineSizePx: 720,
        maxBlockSizePx: 1440,
        maxColumnCount: 2,
        maxColumnCountPortrait: 1,
    }
    : {
        gapPct: 7,
        minGapPx: 0,
        topMarginPx: 48,
        bottomMarginPx: 48,
        verticalPaginatedGapPx: 0,
        verticalPaginatedTopMarginPx: 48,
        verticalPaginatedBottomMarginPx: 48,
        sideMarginPx: 32,
        maxInlineSizePx: 720,
        maxBlockSizePx: 1440,
        maxColumnCount: 2,
        maxColumnCountPortrait: 1,
    };

const MANABI_DISABLE_POST_LOAD_RERENDER = false;
const MANABI_ENABLE_NEIGHBOR_PREFETCH = false;
const MANABI_ENABLE_PREFETCH_PROMISE_REUSE = false;
const MANABI_ENABLE_PREFETCH_WAIT_FOR_IN_FLIGHT = false;
const MANABI_ENABLE_SIMPLIFIED_SECTION_LOADING = true;
const MANABI_ENABLE_PAGE_METRICS_CACHE = false;
const MANABI_NEIGHBOR_PREFETCH_END_PAGE_THRESHOLD = 5;
const MANABI_MIN_INLINE_CHARS_FOR_MULTICOLUMN = 17;
const manabiDocumentIsProcessedEbook = doc => {
    const body = doc?.body;
    const documentElement = doc?.documentElement;
    if (body?.dataset?.isEbook === 'true' || documentElement?.dataset?.isEbook === 'true') {
        return true;
    }
    try {
        return String(doc?.location?.href ?? '').startsWith('ebook://ebook/processed-section');
    } catch (_error) {
        return false;
    }
};
const manabiPerfNow = () =>
    globalThis.__manabiPerformanceNowMs?.()
        ?? (typeof performance !== 'undefined' && typeof performance.now === 'function'
            ? performance.now()
            : Date.now());
const manabiRound = (value, digits = 1) =>
    globalThis.__manabiSafeRound?.(value, digits)
        ?? (typeof value === 'number' && Number.isFinite(value)
            ? Number(value.toFixed(digits))
            : null);
const MANABI_TIMELINE_SLOW_THRESHOLD_MS = 1000;
const manabiTimelineValue = value => {
    if (value == null) return 'nil';
    if (typeof value === 'number') return Number.isFinite(value) ? String(manabiRound(value, 1)) : String(value);
    if (typeof value === 'boolean') return value ? 'true' : 'false';
    return String(value).replace(/\s+/g, ' ').slice(0, 96);
};
const manabiTimelinePayload = payload => Object.entries(payload || {})
    .filter(([, value]) => value !== undefined)
    .map(([key, value]) => `${key}=${manabiTimelineValue(value)}`)
    .join(' ');
const manabiTimelineMark = (event, payload = {}) => {
    const details = manabiTimelinePayload(payload);
    const label = details.length > 0 ? `MANABI ${event} ${details}` : `MANABI ${event}`;
    try {
        performance?.mark?.(label);
    } catch (_error) {}
    return label;
};
const manabiTimelineMeasure = (
    event,
    startedAt,
    payload = {},
    thresholdMs = MANABI_TIMELINE_SLOW_THRESHOLD_MS,
) => {
    const endedAt = manabiPerfNow();
    const elapsedMs = endedAt - startedAt;
    if (elapsedMs < thresholdMs && globalThis.__manabiTimelineTraceAll !== true) {
        return elapsedMs;
    }
    const label = MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark(event, { ...payload, elapsedMs });
    try {
        performance?.measure?.(label, { start: startedAt, end: endedAt });
    } catch (_error) {}
    return elapsedMs;
};
const manabiShouldLogPaginatorReaderLoad = (cacheWarmer = false) => {
    if (cacheWarmer) return false;
    const source = String(globalThis.__manabiNavigationIntent?.source || '');
    return source.startsWith('restore')
        || source.startsWith('reader.open')
        || source.includes('initialRestore')
        || globalThis.__manabiTracePaginatorLoadBoundaries === true;
};
const manabiRememberObservedWritingDirection = (doc, direction) => {
    if (!direction) return;
    const source = direction.source ?? null;
    const writingMode = direction.writingMode ?? null;
    const explicitSource = source && source !== 'computed' && source !== 'bodyless-iframe';
    if (!explicitSource && !direction.vertical) return;
    const nextDirection = direction.vertical ? 'vertical' : 'horizontal';
    if (!direction.vertical && source !== 'attribute' && source !== 'attribute-mode' && source !== 'inline') return;
    if (globalThis.__manabiObservedBookWritingDirection === nextDirection
        && globalThis.__manabiObservedBookWritingMode === writingMode) {
        return;
    }
    globalThis.__manabiObservedBookWritingDirection = nextDirection;
    globalThis.__manabiObservedBookWritingMode = writingMode;
    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.direction.observedBookDirection', {
        href: doc?.location?.href ?? null,
        source,
        writingMode,
        observedDirection: nextDirection,
    });
};
const manabiReaderLoadPayload = (payload = {}) => Object.fromEntries(
    Object.entries(payload).filter(([key, value]) =>
        value !== undefined
        && key !== 'src'
        && key !== 'url'
        && key !== 'currentURL'
        && key !== 'href'
    )
);
const manabiReaderLoadSubpathFromURL = value => {
    const documentURL = String(value ?? '')
    if (!documentURL.includes('subpath=')) return null
    const encodedSubpath = documentURL.split('subpath=')[1]?.split('&')[0] ?? ''
    try {
        return decodeURIComponent(encodedSubpath).slice(0, 96)
    } catch (_error) {
        return encodedSubpath.slice(0, 96)
    }
};
const manabiShouldEmitPaginatorFallbackReaderLoadLog = stage => {
    if (globalThis.__manabiReaderLoadVerbose === true || globalThis.__manabiPaginatorVerbosePageTurns === true) return true;
    if (typeof stage !== 'string') return false;
    if (stage.includes('error') || stage.includes('fail') || stage.includes('invalid') || stage.includes('watchdog') || stage.includes('slow')) return true;
    return stage === 'paginator.pageTurn.ignoreLocked'
        || stage === 'paginator.pageTurn.dropDuplicate'
        || stage === 'paginator.pageTurn.noMove'
        || stage === 'paginator.pageTurn.anomaly';
}
const manabiPaginatorReaderLoadLog = (stage, payload = {}) => {
    try {
        void stage;
        void payload;
    } catch (_error) {}
};
const manabiPaginatorVerbosePageTurns = () =>
    globalThis.__manabiPaginatorVerbosePageTurns === true;
const manabiShouldIncludeLivePaginatorLayoutMetrics = () =>
    globalThis.__manabiPaginatorVerboseLayoutMetrics === true;
const manabiClamp01 = value =>
    Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : 0;
// In scrolled mode the final viewport starts before the section ends.
const maxScrollFraction = ({ size, viewSize }) =>
    size > 0 && viewSize > 0 ? Math.max(0, 1 - size / viewSize) : undefined
const manabiRunPaginatorBoundary = async (stage, payload, operation, { logReaderLoad = false } = {}) => {
    const startedAt = manabiPerfNow();
    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark(`${stage}.start`, payload);
    if (logReaderLoad) {
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog(`${stage}.start`, payload);
    }
    try {
        const result = await operation();
        const elapsedMs = manabiRound(manabiPerfNow() - startedAt, 1);
        const finishedPayload = { ...payload, elapsedMs };
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark(`${stage}.finish`, finishedPayload);
        if (logReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog(`${stage}.finish`, finishedPayload);
        }
        return result;
    } catch (error) {
        const errorPayload = {
            ...payload,
            elapsedMs: manabiRound(manabiPerfNow() - startedAt, 1),
            error: error?.message || String(error),
        };
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark(`${stage}.error`, errorPayload);
        if (logReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog(`${stage}.error`, errorPayload);
        }
        throw error;
    }
};
const manabiSetStyleIfChanged = (style, property, value) => {
    if (!style || manabiCssPixelValuesMatch(style[property], value)) {
        return false;
    }
    style[property] = value;
    return true;
};
const manabiSetPropertyIfChanged = (style, property, value) => {
    if (!style || style.getPropertyValue?.(property) === value) {
        return false;
    }
    style.setProperty(property, value);
    return true;
};
const manabiBlobResourceInfo = url => {
    try {
        return globalThis.__manabiBlobResourceMap?.get?.(url) ?? null;
    } catch (_error) {
        return null;
    }
};
// https://learnersbucket.com/examples/interview/debouncing-with-leading-and-trailing-options/
export const debounce = (fn, delay) => {
    let timeout;
    let isLeadingInvoked = false;
    let trailingContext;
    let trailingArgs;

    const debounced = function (...args) {
        const context = this;

        if (!timeout) {
            fn.apply(context, args);
            isLeadingInvoked = true;

            timeout = setTimeout(() => {
                timeout = null;
                if (!isLeadingInvoked) {
                    const ctx = trailingContext;
                    const callArgs = trailingArgs;
                    trailingContext = undefined;
                    trailingArgs = undefined;
                    fn.apply(ctx, callArgs);
                }
            }, delay);
        } else {
            isLeadingInvoked = false;
            trailingContext = context;
            trailingArgs = args;
        }
    }
    debounced.cancel = () => {
        if (timeout) clearTimeout(timeout)
        timeout = null
        isLeadingInvoked = false
        trailingContext = undefined
        trailingArgs = undefined
    }
    return debounced
};

const lerp = (min, max, x) => x * (max - min) + min
const easeOutQuad = x => 1 - (1 - x) * (1 - x)
export const manabiAnimate = (a, b, duration, ease, render) => new Promise((resolve, reject) => {
    let start
    const step = now => {
        try {
            start ??= now
            const fraction = Math.min(1, (now - start) / duration)
            render(lerp(a, b, ease(fraction)))
            if (fraction < 1) requestAnimationFrame(step)
            else resolve()
        } catch (error) {
            reject(error)
        }
    }
    requestAnimationFrame(step)
})

export const manabiRunAnimationFrameOperation = operation => new Promise((resolve, reject) => {
    requestAnimationFrame(() => {
        Promise.resolve()
            .then(operation)
            .then(resolve, reject)
    })
})

// collapsed range doesn't return client rects sometimes (or always?)
// try make get a non-collapsed range or element
export const uncollapse = range => {
    if (!range?.collapsed) return range
    const {
        endOffset,
        endContainer
    } = range
    if (!endContainer) return range
    if (endContainer.nodeType === 1) {
        const node = endContainer.childNodes[endOffset]
        if (node?.nodeType === 1) return node
        return endContainer
    }
    if (endContainer.nodeType !== 3) {
        return endContainer.parentNode ?? range
    }
    const targetRange = typeof range.cloneRange === 'function' ? range.cloneRange() : range
    if (endOffset + 1 <= endContainer.length) targetRange.setEnd(endContainer, endOffset + 1)
    else if (endOffset >= 1) targetRange.setStart(endContainer, endOffset - 1)
    else return endContainer.parentNode ?? range
    return targetRange
}

const {
    SHOW_ELEMENT,
    SHOW_TEXT,
    SHOW_CDATA_SECTION,
    FILTER_ACCEPT,
    FILTER_REJECT,
    FILTER_SKIP
} = NodeFilter

/**
 * Creates a hidden iframe with a cloned document (head and empty body) to compute computed style.
 * @param {Document} sourceDoc - The source document to clone.
 * @returns {Promise<{cs: CSSStyleDeclaration, doc: Document}>} - Computed style and iframe document.
 */
async function getBodylessComputedStyle(sourceDoc, signal = null) {
    const startedAt = manabiPerfNow();
    const resourceURLs = [];
    let iframe;
    let rejectLoad;
    const cancellationError = () => signal?.reason ?? new DOMException('Preview cancelled', 'AbortError');
    const onAbort = () => rejectLoad?.(cancellationError());
    const requireCurrent = () => { if (signal?.aborted) throw cancellationError(); };
    try {
        requireCurrent();
        // 1. Clone a minimal document
        const cloneDoc = document.implementation.createHTMLDocument();

        // 2. Deep-clone the <head>, stripping unwanted styles/scripts
        if (sourceDoc.head) {
            const clonedHead = sourceDoc.head.cloneNode(true);
            ['mnb-font-data', 'mnb-custom-fonts'].forEach(id => {
                const el = clonedHead.querySelector(`#${id}`);
                if (el) el.remove();
            });
            // Refresh blob-based CSS
            const stylesheetLinks = Array.from(clonedHead.querySelectorAll('link[rel="stylesheet"][href^="blob:"]'));
            for (const link of stylesheetLinks) {
                const cssFetchStartedAt = manabiPerfNow();
                const originalHref = link.href;
                const originalInfo = manabiBlobResourceInfo(originalHref);
                try {
                    const css = await fetch(link.href, { signal }).then(r => r.text());
                    const blobUrl = URL.createObjectURL(new Blob([css], {
                        type: 'text/css'
                    }));
                    resourceURLs.push(blobUrl);
                    try {
                        globalThis.__manabiBlobResourceMap?.set?.(blobUrl, {
                            href: originalInfo?.href ?? originalHref,
                            type: 'text/css',
                            parent: originalInfo?.parent ?? null,
                            bytes: css.length,
                            source: 'bodyless-computed-style',
                        });
                    } catch (_error) {}
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('bodylessStyle.cssFetch', cssFetchStartedAt, {
                        href: originalInfo?.href ?? originalHref,
                        bytes: css.length,
                    }, 25);
                    link.href = blobUrl;
                } catch {
                    requireCurrent();
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('bodylessStyle.cssFetch.error', cssFetchStartedAt, {
                        href: originalInfo?.href ?? originalHref,
                    }, 25);
                    link.remove();
                }
            }
            clonedHead.querySelectorAll('script').forEach(el => el.remove());
            cloneDoc.head.replaceWith(clonedHead);
        }

        // 3. Shallow-clone the <body> (to preserve dir, but empty)
        if (sourceDoc.body) {
            const bodyClone = sourceDoc.body.cloneNode(false);
            cloneDoc.body.replaceWith(bodyClone);
        }
        if (sourceDoc.documentElement) {
            // Copy all attributes from the source <html> (e.g. xmlns, xml:lang, class, lang)
            for (const { name, value } of sourceDoc.documentElement.attributes) {
                cloneDoc.documentElement.setAttribute(name, value);
            }
            // Override or add the 'dir' attribute explicitly
            cloneDoc.documentElement.setAttribute(
                'dir',
                sourceDoc.documentElement.getAttribute('dir') || ''
            );
        }

        // 4. Serialize the cloneDoc to HTML and create a Blob URL
        const html = '<!doctype html>' + cloneDoc.documentElement.outerHTML;
        const blob = new Blob([html], {
            type: 'text/html'
        });
        const blobUrl = URL.createObjectURL(blob);
        resourceURLs.push(blobUrl);

        // 5. Create a hidden iframe, append, and wait for load
        requireCurrent();
        iframe = document.createElement('iframe');
        iframe.style.cssText = 'position:fixed;visibility:hidden;width:0;height:0;border:0;contain:strict;';
        document.documentElement.appendChild(iframe);
        const iframeLoadStartedAt = manabiPerfNow();
        await new Promise((resolve, reject) => {
            rejectLoad = reject;
            iframe.onload = resolve;
            signal?.addEventListener('abort', onAbort, { once: true });
            if (signal?.aborted) onAbort();
            else iframe.src = blobUrl;
        });
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('bodylessStyle.iframeLoad', iframeLoadStartedAt, {
            stylesheetCount: stylesheetLinks.length,
        }, 25);

        // wait a frame for CSS to apply before measuring
        await new Promise(r => requestAnimationFrame(r));
        requireCurrent();

        // 6. Snapshot computed style before `finally` removes the iframe
        const bodylessDoc = iframe.contentDocument;
        const liveStyle = bodylessDoc?.body && iframe.contentWindow?.getComputedStyle
            ? iframe.contentWindow.getComputedStyle(bodylessDoc.body)
            : null;
        const bodylessStyle = {
            writingMode: liveStyle?.writingMode || '',
            direction: liveStyle?.direction || '',
        };

        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('bodylessStyle.total', startedAt, {
            stylesheetCount: stylesheetLinks.length,
        }, 25);
        return { bodylessStyle, bodylessDoc };
    } finally {
        signal?.removeEventListener('abort', onAbort);
        if (iframe) { iframe.onload = null; iframe.remove(); }
        for (const url of resourceURLs) URL.revokeObjectURL(url);
    }
}

/**
 * Determines writing mode and directionality (vertical, verticalRTL, rtl) by using a computed style from a cloned iframe.
 * @param {Document} sourceDoc - The source document to analyze.
 * @returns {Promise<{vertical: boolean, verticalRTL: boolean, rtl: boolean}>}
 */
async function getDirection({ bodylessStyle, bodylessDoc }) {
    const writingMode = bodylessStyle?.writingMode || '';
    const direction = bodylessStyle?.direction || '';
    const vertical = writingMode === 'vertical-rl' || writingMode === 'vertical-lr';
    const verticalRTL = writingMode === 'vertical-rl';
    const rtl =
        bodylessDoc?.body?.dir === 'rtl' ||
        direction === 'rtl' ||
        bodylessDoc?.documentElement?.dir === 'rtl';
    return { vertical, verticalRTL, rtl };
}

function getDirectionFromDocument(doc) {
    const body = doc?.body;
    const documentElement = doc?.documentElement;
    if (!body || !documentElement) return null;

    let pageParams = null;
    try {
        pageParams = new URL(doc.location?.href ?? '').searchParams;
    } catch (_error) {}
    const explicitDirection = body.getAttribute('data-mnb-writing-direction')?.trim?.().toLowerCase?.() ?? null;
    const foliateDirection = body.getAttribute('data-mnb-foliate-writing-direction')?.trim?.().toLowerCase?.()
        ?? pageParams?.get?.('mnbWritingDirection')?.trim?.().toLowerCase?.()
        ?? null;
    const foliateWritingMode = body.getAttribute('data-mnb-foliate-writing-mode')?.trim?.().toLowerCase?.()
        ?? pageParams?.get?.('mnbWritingMode')?.trim?.().toLowerCase?.()
        ?? null;
    const styleText = [
        body.getAttribute('style') ?? '',
        documentElement.getAttribute('style') ?? '',
        doc.getElementById?.('mnb-writing-direction-bootstrap')?.textContent ?? '',
    ].join(';');
    const writingModeMatch = styleText.match(/writing-mode\s*:\s*([a-z-]+)/i);
    const directionMatch = styleText.match(/(?:^|;)\s*direction\s*:\s*([^;]+)/i);
    let writingMode = foliateWritingMode || (writingModeMatch?.[1]?.toLowerCase() ?? null);
    let direction = directionMatch?.[1]?.trim?.().toLowerCase?.() ?? null;
    let source = foliateWritingMode ? 'attribute-mode' : (writingMode ? 'inline' : null);
    if (!writingMode && (
        explicitDirection === 'vertical'
        || foliateDirection === 'vertical'
        || body.classList?.contains?.('reader-vertical-writing')
        || documentElement.classList?.contains?.('vrtl')
    )) {
        writingMode = 'vertical-rl';
        source = explicitDirection === 'vertical' || foliateDirection === 'vertical' ? 'attribute' : 'class';
    }
    if (!writingMode && (explicitDirection === 'horizontal' || foliateDirection === 'horizontal')) {
        writingMode = 'horizontal-tb';
        source = 'attribute';
    }
    if (!writingMode) {
        try {
            const computedStyle = doc.defaultView?.getComputedStyle?.(body);
            const computedWritingMode = (
                computedStyle?.writingMode
                || computedStyle?.webkitWritingMode
                || computedStyle?.getPropertyValue?.('writing-mode')
                || computedStyle?.getPropertyValue?.('-webkit-writing-mode')
            )?.trim?.().toLowerCase?.() ?? null;
            const isProcessedEBook =
                body.dataset?.isEbook === 'true'
                || body.classList?.contains?.('readability-mode') === true
                || doc.location?.href?.startsWith?.('ebook://ebook/processed-section') === true;
            if (computedWritingMode && !(isProcessedEBook && computedWritingMode === 'horizontal-tb')) {
                writingMode = computedWritingMode;
                direction = (
                    computedStyle?.direction
                    || computedStyle?.getPropertyValue?.('direction')
                )?.trim?.().toLowerCase?.() ?? direction;
                source = 'computed';
            }
        } catch (_error) {}
    }
    if (!writingMode) return null;

    const vertical = writingMode === 'vertical-rl' || writingMode === 'vertical-lr';
    const verticalRTL = writingMode === 'vertical-rl';
    const rtl =
        body.dir === 'rtl' ||
        documentElement.dir === 'rtl' ||
        direction === 'rtl';
    return { vertical, verticalRTL, rtl, writingMode, direction, source };
}

const makeMarginals = (length, part) => Array.from({
    length
}, () => {
    const div = document.createElement('div')
    const child = document.createElement('div')
    div.append(child)
    child.setAttribute('part', part)
    return div
})

const setStylesImportant = (el, styles) => {
    const style = el?.style
    if (!style) return false
    let changed = false
    for (const [property, value] of Object.entries(styles)) {
        if (
            style.getPropertyValue(property) === value
            && style.getPropertyPriority(property) === 'important'
        ) {
            continue
        }
        style.setProperty(property, value, 'important')
        changed = true
    }
    return changed
}

const isJapaneseLanguageTag = value => {
    if (typeof value !== 'string') return false
    const normalized = value.trim().toLowerCase()
    return normalized === 'ja' || normalized.startsWith('ja-')
}

const getJapaneseLayoutFlags = doc => {
    const hasManabiSentences = !!doc?.body?.matches?.('[data-mnb-has-sentences="true"]')
        || !!doc?.querySelector?.('m-s')
    const hasManabiSegments = !!doc?.body?.matches?.('[data-mnb-has-segments="true"]')
        || !!doc?.querySelector?.('m-m')
    const lang =
        doc?.documentElement?.getAttribute?.('lang')
        || doc?.documentElement?.getAttribute?.('xml:lang')
        || doc?.body?.getAttribute?.('lang')
        || doc?.body?.getAttribute?.('xml:lang')
        || ''
    const isJapanese = isJapaneseLanguageTag(lang) || hasManabiSentences || hasManabiSegments
    return {
        isJapanese,
        lang: lang || null,
        hasManabiSentences,
        hasManabiSegments,
    }
}

class View {
    #debouncedExpand
    #hasResizerObserverTriggered = false
    #lastResizerRect = null
    cachedViewSize = null
    #resizeObserver = new ResizeObserver(entries => {
        if (this.#isCacheWarmer) return;

        const entry = entries[0];
        const rect = entry.contentRect;

        const newSize = {
            width: Math.round(rect.width),
            height: Math.round(rect.height),
            top: Math.round(rect.top),
            left: Math.round(rect.left),
        };

        if (!this.#hasResizerObserverTriggered) {
            this.#hasResizerObserverTriggered = true;
            this.#lastResizerRect = newSize;
            return;
        }

        const old = this.#lastResizerRect;
        const unchanged =
            old &&
            newSize.width === old.width &&
            newSize.height === old.height &&
            newSize.top === old.top &&
            newSize.left === old.left;

        if (unchanged) {
            return
        }

        this.#lastResizerRect = newSize
        this.cachedViewSize = null

        void this.expand()
    })
    #element = document.createElement('div')
    #iframe = document.createElement('iframe')
    #contentRange = document.createRange()
    #overlayer
    #vertical = null
    #verticalRTL = null
    #rtl = null
    #directionReadyResolve = null;
    #directionReady = new Promise(r => (this.#directionReadyResolve = r));
    isSingleMediaElementWithoutText() {
        const doc = this.document ?? null;
        if (doc?.__manabiSingleMediaElementWithoutTextCache?.ready === true) {
            return doc.__manabiSingleMediaElementWithoutTextCache.value === true;
        }
        const container = doc?.querySelector('[data-mnb-reader-content-root]')
            || doc?.getElementById('reader-content');
        if (!container) return false;
        const result = hasSingleMediaWithoutText(container);
        doc.__manabiSingleMediaElementWithoutTextCache = { ready: true, value: result };
        return result;
    }
    #chapterDirection = null
    applyWritingDirection(original) {
        if (original) this.#chapterDirection = chapterWritingDirection(this.document, original)
        if (!this.#chapterDirection) return null
        // An illustration-only page uses the cover stylesheet and side insets.
        const cover = MANABI_ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION && this.isSingleMediaElementWithoutText()
        const resolved = this.#chapterDirection(this.#isCacheWarmer || cover
            ? 'original' : globalThis.__manabiEbookViewerWritingDirection)
        this.#vertical = resolved.vertical
        this.#verticalRTL = resolved.verticalRTL
        this.#rtl = resolved.rtl
        this.#lastRenderSignature = null
        return resolved
    }
    _column = true
    _size
    #lastRenderSignature = null
    #renderInFlightSignature = null
    #renderInFlightPromise = null
    #lastExpandSignature = null
    #lastExpandedMetrics = null
    #scheduledExpandPromise = null
    #expandGeneration = 0
    layout = {}
    #isCacheWarmer
    #isPreview = false
    #loadCleanup = null
    #coldRenderMetrics = null
    #coldPreIframeMs = -1
    constructor({
        container,
        onBeforeExpand,
        onExpand,
        isCacheWarmer,
        isPreview = false,
    }) {
        this.container = container
        this.#isCacheWarmer = isCacheWarmer
        this.#isPreview = isPreview
        if (isPreview) this.#iframe.setAttribute('sandbox', 'allow-same-origin')
        this.#debouncedExpand = this.expand.bind(this)
        this.onBeforeExpand = onBeforeExpand
        this.onExpand = onExpand
        //        this.#iframe.setAttribute('part', 'filter')
        if (isPreview) this.#element.append(this.#iframe)
        Object.assign(this.#element.style, {
            boxSizing: 'content-box',
            position: 'relative',
            overflow: 'hidden',
            flex: '0 0 auto',
            width: '100%',
            height: '100%',
            display: 'flex',
            justifyContent: 'center',
            alignItems: 'center',
        })
        Object.assign(this.#iframe.style, {
            overflow: 'hidden',
            border: '0',
            //            display: 'none',
            display: 'block',
            width: '100%',
            height: '100%',
        })
        // `allow-scripts` is needed for events because of WebKit bug
        // https://bugs.webkit.org/show_bug.cgi?id=218086
        //        this.#iframe.setAttribute('sandbox', 'allow-scripts allow-same-origin allow-popups allow-downloads')
        //this.#iframe.setAttribute('sandbox', 'allow-same-origin allow-scripts') // Breaks font-src data: blobs...
        this.#iframe.setAttribute('scrolling', 'no')
    }
    get element() {
        return this.#element
    }
    get document() {
        return this.#iframe.contentDocument
    }
    get expandedMetrics() {
        return this.#lastExpandedMetrics
    }
    async loadPreview(source, baseURL, afterLoad, beforeRender) {
        if (!this.#isPreview) throw new Error('paintOnlyViewRequired')
        this.prepareForReuse()
        const cancellation = new AbortController()
        this.#loadCleanup = () => cancellation.abort()
        const generation = this.#expandGeneration
        const current = () => generation === this.#expandGeneration && this.#iframe.isConnected
        const doc = this.document
        const documentReady = await preparePageTurnPreviewDocument(doc, source, baseURL, current, afterLoad, cancellation.signal)
        if (!documentReady || !current()) return false
        manabiApplyPreferredWritingDirectionToDocument(doc)
        let direction = getDirectionFromDocument(doc)
        if (!direction) direction = await getDirection(await getBodylessComputedStyle(doc, cancellation.signal))
        if (!current()) return false
        direction = this.applyWritingDirection(direction)
        this.#directionReadyResolve?.()
        this.#contentRange.selectNodeContents(doc.body)
        const layout = await beforeRender?.({ view: this, document: doc, ...direction })
        if (!current()) return false
        await this.render(layout)
        return current()
    }
    async load(src, afterLoad, beforeRender) {
        if (typeof src !== 'string') throw new Error(`${src} is not string`)
        this.prepareForReuse()
        const loadGeneration = this.#expandGeneration
        const loadIsCurrent = () => loadGeneration === this.#expandGeneration
            && (!this.#isPreview || this.#iframe.isConnected)
        const loadStartedAt = manabiPerfNow();
        const logReaderLoad = manabiShouldLogPaginatorReaderLoad(this.#isCacheWarmer);
        const basePayload = {
            src,
            cacheWarmer: this.#isCacheWarmer,
        };
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.load.start', basePayload);
        if (!this.#isCacheWarmer) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                phase: 'load.start',
                elapsedMs: 0,
                iframeConnected: this.#iframe.isConnected,
                elementConnected: this.#element.isConnected,
            });
        }
        if (logReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.load.start', basePayload);
        }
        // Reset direction flags and promise before loading a new section
        this.#vertical = this.#verticalRTL = this.#rtl = null;
        this.#directionReady = new Promise(r => (this.#directionReadyResolve = r));
        this.#lastRenderSignature = null
        this.#renderInFlightSignature = null
        this.#renderInFlightPromise = null
        this.#lastExpandSignature = null
        this.#lastExpandedMetrics = null
        return new Promise((resolve, reject) => {
            let settled = false
            const finishResolve = value => {
                if (settled) return
                settled = true
                resolve(value)
            }
            const finishReject = error => {
                if (settled) return
                settled = true
                reject(error)
            }
            if (this.#isCacheWarmer) {
                finishResolve()
            } else {
                const onLoad = async () => {
                    clearTimeout(loadTimeout)
                    this.#iframe.removeEventListener('error', onError)
                    this.#loadCleanup = null
                    try {
                        const coldPerfRoot = (!this.#isCacheWarmer && !this.#isPreview
                            && (globalThis.__manabiColdTrace === true || globalThis.top?.__manabiColdTrace === true))
                            ? (globalThis.top?.__manabiLoadEBookPerf ?? globalThis.__manabiLoadEBookPerf)
                            : null;
                        const coldPag = (coldPerfRoot && !coldPerfRoot.paginator)
                            ? (coldPerfRoot.paginator = {
                                iframeLoadMs: Math.round(manabiPerfNow() - loadStartedAt),
                                preIframeMs: this.#coldPreIframeMs ?? -1,
                            })
                            : null;
                        const eventPayload = {
                            ...basePayload,
                            elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                            href: this.document?.location?.href ?? null,
                        };
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.iframeLoad', eventPayload);
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                                phase: 'iframeLoad',
                                elapsedMs: eventPayload.elapsedMs,
                                documentSubpath: manabiReaderLoadSubpathFromURL(this.document?.location?.href),
                                docReadyState: this.document?.readyState ?? null,
                                hasBody: !!this.document?.body,
                                bodyClass: this.document?.body?.className ?? null,
                                mediaCount: this.document?.body?.querySelectorAll?.('img, svg, image, picture, video, object, canvas')?.length ?? null,
                            });
                        }
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.iframeLoad', eventPayload);
                        }
                        if (!loadIsCurrent()) return finishResolve(false)
                        const doc = this.document
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.nativeProcessing', {
                            ...basePayload,
                            cacheOutcome: doc?.body?.dataset?.mnbNativeCacheOutcome ?? null,
                            cacheProbeOutcome: doc?.body?.dataset?.mnbNativeCacheProbeOutcome ?? null,
                            cacheProbeMs: doc?.body?.dataset?.mnbNativeCacheProbeMs ?? null,
                            cacheReaderAvailable: doc?.body?.dataset?.mnbNativeCacheReaderAvailable ?? null,
                            cacheWriterAvailable: doc?.body?.dataset?.mnbNativeCacheWriterAvailable ?? null,
                            contentFingerprint: doc?.body?.dataset?.mnbNativeContentFingerprint ?? null,
                            didCoalesce: doc?.body?.dataset?.mnbNativeDidCoalesce ?? null,
                            sourceBytes: doc?.body?.dataset?.mnbNativeSourceBytes ?? null,
                            responseBytes: doc?.body?.dataset?.mnbNativeResponseBytes ?? null,
                            settingsKey: doc?.body?.dataset?.mnbNativeSettingsKey ?? null,
                            dictionariesKey: doc?.body?.dataset?.mnbNativeDictionariesKey ?? null,
                            processorSchema: doc?.body?.dataset?.mnbNativeProcessorSchema ?? null,
                            sourceReadyMs: doc?.body?.dataset?.mnbNativeSourceReadyMs ?? null,
                            sourceReadMs: doc?.body?.dataset?.mnbNativeSourceReadMs ?? null,
                            processingMs: doc?.body?.dataset?.mnbNativeProcessingMs ?? null,
                            documentBytes: doc?.body?.dataset?.mnbNativeDocumentBytes ?? null,
                            sidecarBytes: doc?.body?.dataset?.mnbNativeSidecarBytes ?? null,
                            sidecarDelivery: doc?.body?.dataset?.mnbNativeSidecarDelivery ?? null,
                            sidecarExternalizationMs: doc?.body?.dataset?.mnbNativeSidecarExternalizationMs ?? null,
                            sidecarSplitMs: doc?.body?.dataset?.mnbNativeSidecarSplitMs ?? null,
                            sidecarPublishMs: doc?.body?.dataset?.mnbNativeSidecarPublishMs ?? null,
                            cacheMigrationMs: doc?.body?.dataset?.mnbNativeCacheMigrationMs ?? null,
                        })

                        const externalSidecarStartedAt = manabiPerfNow();
                        const waitForExternalSidecar = doc?.defaultView?.manabi_waitForExternalSegmentSidecar;
                        const externalSidecarState = doc?.defaultView?.manabi_externalSegmentSidecarState ?? null;
                        const shouldDeferExternalSidecar =
                            doc?.body?.dataset?.mnbNativeSidecarDelivery === 'external'
                            && externalSidecarState != null
                            && externalSidecarState.entry == null
                            && externalSidecarState.error == null
                            && typeof waitForExternalSidecar === 'function';
                        if (shouldDeferExternalSidecar) {
                            if (coldPag) {
                                coldPag.sidecarMs = 0;
                                coldPag.sidecarFetchMs = -1;
                                coldPag.sidecarParseMs = -1;
                                coldPag.sidecarDeferred = 1;
                            }
                            Promise.resolve(waitForExternalSidecar())
                                .then((resolvedSidecar) => {
                                    const settledState = doc?.defaultView?.manabi_externalSegmentSidecarState ?? null;
                                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.view.externalSidecar', externalSidecarStartedAt, {
                                        ...basePayload,
                                        force: true,
                                        deferred: true,
                                        source: resolvedSidecar?.source ?? 'none',
                                        textBytes: resolvedSidecar?.byteCount ?? 0,
                                        fetchElapsedMs: resolvedSidecar?.fetchElapsedMs ?? null,
                                        parseElapsedMs: resolvedSidecar?.parseElapsedMs ?? null,
                                        descriptorFound: settledState?.descriptor != null,
                                        error: settledState?.error?.message || null,
                                    }, 0);
                                    if (loadIsCurrent() && doc === this.document) {
                                        try {
                                            doc.dispatchEvent(new CustomEvent('manabi-external-segment-sidecar-ready'));
                                        } catch (_error) {}
                                    }
                                })
                                .catch(() => {});
                        } else {
                            const externalSidecar = await waitForExternalSidecar?.();
                            if (coldPag) {
                                coldPag.sidecarMs = Math.round(manabiPerfNow() - externalSidecarStartedAt);
                                coldPag.sidecarFetchMs = externalSidecar?.fetchElapsedMs != null ? Math.round(externalSidecar.fetchElapsedMs) : -1;
                                coldPag.sidecarParseMs = externalSidecar?.parseElapsedMs != null ? Math.round(externalSidecar.parseElapsedMs) : -1;
                            }
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.view.externalSidecar', externalSidecarStartedAt, {
                                ...basePayload,
                                force: true,
                                source: externalSidecar?.source ?? 'none',
                                textBytes: externalSidecar?.byteCount ?? 0,
                                fetchElapsedMs: externalSidecar?.fetchElapsedMs ?? null,
                                parseElapsedMs: externalSidecar?.parseElapsedMs ?? null,
                                descriptorFound: externalSidecarState?.descriptor != null,
                                error: externalSidecarState?.error?.message || null,
                            }, 0);
                        }

                        const coldAfterLoadStartedAt = coldPag ? manabiPerfNow() : 0;
                        await manabiRunPaginatorBoundary(
                            'paginator.view.afterLoad',
                            { ...basePayload, href: doc?.location?.href ?? null },
                            () => afterLoad?.(doc),
                            { logReaderLoad }
                        )
                        if (coldPag) {
                            coldPag.afterLoadMs = Math.round(manabiPerfNow() - coldAfterLoadStartedAt);
                        }
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                                phase: 'afterLoad.finish',
                                elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                                documentSubpath: manabiReaderLoadSubpathFromURL(doc?.location?.href),
                                docReadyState: doc?.readyState ?? null,
                                hasBody: !!doc?.body,
                                bodyClass: doc?.body?.className ?? null,
                                bodyTextLength: doc?.body?.textContent?.trim?.().length ?? null,
                                mediaCount: doc?.body?.querySelectorAll?.('img, svg, image, picture, video, object, canvas')?.length ?? null,
                            });
                        }

                        if (!loadIsCurrent()) return finishResolve(false)
                        const coldDirStartedAt = coldPag ? manabiPerfNow() : 0;
                        let direction = await manabiRunPaginatorBoundary(
                            'paginator.view.direction.document',
                            {
                                ...basePayload,
                                href: doc?.location?.href ?? null,
                                appliedPreferredDirection: manabiApplyPreferredWritingDirectionToDocument(doc),
                            },
                            () => getDirectionFromDocument(doc),
                            { logReaderLoad }
                        );
                        let directionSource = 'document';
                        if (!direction) {
                            const { bodylessStyle, bodylessDoc } = await manabiRunPaginatorBoundary(
                                'paginator.view.direction.bodylessStyle',
                                { ...basePayload, href: doc?.location?.href ?? null },
                                () => getBodylessComputedStyle(doc),
                                { logReaderLoad }
                            )
                            direction = await manabiRunPaginatorBoundary(
                                'paginator.view.direction.bodyless',
                                { ...basePayload, href: doc?.location?.href ?? null },
                                () => getDirection({ bodylessStyle, bodylessDoc }),
                                { logReaderLoad }
                            );
                            directionSource = 'bodyless-iframe';
                        } else {
                            directionSource = direction.source ?? directionSource;
                        }
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.direction.inputs', {
                            ...basePayload,
                            ...manabiWritingDirectionInputsForDocument(doc),
                            resolvedSource: directionSource,
                            resolvedWritingMode: direction?.writingMode ?? null,
                            resolvedDirection: direction?.direction ?? null,
                            resolvedVertical: direction?.vertical === true,
                            resolvedRTL: direction?.rtl === true,
                        });
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.direction.resolved', {
                                cacheWarmer: this.#isCacheWarmer,
                                source: directionSource,
                                writingMode: direction?.writingMode ?? null,
                                direction: direction?.direction ?? null,
                                vertical: direction?.vertical === true,
                                verticalRTL: direction?.verticalRTL === true,
                                rtl: direction?.rtl === true,
                                bodyClass: doc?.body?.className ?? null,
                            });
                        }
                        if (!loadIsCurrent()) return finishResolve(false)
                        if (!this.#isPreview) {
                            manabiRememberObservedWritingDirection(doc, {
                                ...direction,
                                source: directionSource,
                            });
                        }
                        direction = this.applyWritingDirection(direction);
                        this.#directionReadyResolve?.();
                        if (coldPag) {
                            coldPag.dirMs = Math.round(manabiPerfNow() - coldDirStartedAt);
                        }
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                                phase: 'direction.resolved',
                                elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                                documentSubpath: manabiReaderLoadSubpathFromURL(doc?.location?.href),
                                directionSource,
                                writingMode: direction?.writingMode ?? null,
                                direction: direction?.direction ?? null,
                                vertical: this.#vertical,
                                verticalRTL: this.#verticalRTL,
                                rtl: this.#rtl,
                                bodyClass: doc?.body?.className ?? null,
                            });
                        }
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.direction', {
                            source: directionSource,
                            writingMode: direction.writingMode,
                            direction: direction.direction,
                            vertical: this.#vertical,
                            rtl: this.#rtl,
                            cacheWarmer: this.#isCacheWarmer,
                        });

                        const directionalFontFamily = this.#vertical
                            ? doc?.documentElement?.dataset?.mnbVerticalFontFamily
                                ?? doc?.body?.dataset?.mnbVerticalFontFamily
                            : doc?.documentElement?.dataset?.mnbHorizontalFontFamily
                                ?? doc?.body?.dataset?.mnbHorizontalFontFamily;
                        if (
                            !this.#isCacheWarmer
                            && doc?.fonts?.load
                            && (directionalFontFamily === 'YuKyokasho'
                                || directionalFontFamily === 'YuKyokasho Yoko')
                        ) {
                            // Column geometry depends on the selected face's metrics. Waiting here
                            // prevents WebKit from laying out every column once with fallback metrics
                            // and again when the locally served reader font becomes usable.
                            const fontLoadStartedAt = manabiPerfNow();
                            const fontSize = doc?.body?.style?.fontSize || '16px';
                            let loadedFaceCount = 0;
                            let fontLoadError = null;
                            try {
                                const loadedFaces = await doc.fonts.load(
                                    `500 ${fontSize} "${directionalFontFamily}"`,
                                    '日'
                                );
                                loadedFaceCount = loadedFaces?.length ?? 0;
                            } catch (error) {
                                fontLoadError = error?.message || String(error);
                            }
                            if (coldPag) {
                                coldPag.fontMs = Math.round(manabiPerfNow() - fontLoadStartedAt);
                            }
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.view.directionalFontReady', fontLoadStartedAt, {
                                ...basePayload,
                                family: directionalFontFamily,
                                fontSize,
                                loadedFaceCount,
                                error: fontLoadError,
                            }, 0);
                        }

                        if (!loadIsCurrent()) return finishResolve(false)
                        this.#contentRange.selectNodeContents(doc.body)

                        const coldBeforeRenderStartedAt = coldPag ? manabiPerfNow() : 0;
                        const layout = await manabiRunPaginatorBoundary(
                            'paginator.view.beforeRender',
                            {
                                ...basePayload,
                                href: doc?.location?.href ?? null,
                                vertical: this.#vertical,
                                rtl: this.#rtl,
                            },
                            () => beforeRender?.({
                                view: this,
                                document: doc,
                                vertical: this.#vertical,
                                verticalRTL: this.#verticalRTL,
                                rtl: this.#rtl,
                            }),
                            { logReaderLoad }
                        )
                        if (coldPag) {
                            coldPag.beforeRenderMs = Math.round(manabiPerfNow() - coldBeforeRenderStartedAt);
                        }
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                                phase: 'beforeRender.finish',
                                elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                                documentSubpath: manabiReaderLoadSubpathFromURL(doc?.location?.href),
                                flow: layout?.flow ?? null,
                                vertical: this.#vertical,
                                rtl: this.#rtl,
                            });
                        }
                        if (!loadIsCurrent()) return finishResolve(false)
                        const coldRenderStartedAt = coldPag ? manabiPerfNow() : 0;
                        const coldRenderSub = coldPag ? (coldPag.renderSub = {}) : null;
                        this.#coldRenderMetrics = coldRenderSub;
                        try {
                            await manabiRunPaginatorBoundary(
                                'paginator.view.render',
                                {
                                    ...basePayload,
                                    href: doc?.location?.href ?? null,
                                    flow: layout?.flow ?? null,
                                    vertical: this.#vertical,
                                    rtl: this.#rtl,
                                },
                                () => this.render(layout),
                                { logReaderLoad }
                            )
                        } finally {
                            if (this.#coldRenderMetrics === coldRenderSub) {
                                this.#coldRenderMetrics = null;
                            }
                        }
                        if (coldPag) {
                            const doneAt = manabiPerfNow();
                            coldPag.renderMs = Math.round(doneAt - coldRenderStartedAt);
                            coldPag.renderDoneAt = doneAt;
                        }
                        if (logReaderLoad) {
                            const includeLiveLayoutMetrics = manabiShouldIncludeLivePaginatorLayoutMetrics()
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                                phase: 'render.finish',
                                elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                                documentSubpath: manabiReaderLoadSubpathFromURL(doc?.location?.href),
                                flow: layout?.flow ?? null,
                                vertical: this.#vertical,
                                rtl: this.#rtl,
                                bodyClass: doc?.body?.className ?? null,
                                ...(includeLiveLayoutMetrics ? {
                                    docClientWidth: doc?.documentElement?.clientWidth ?? null,
                                    docClientHeight: doc?.documentElement?.clientHeight ?? null,
                                    docScrollWidth: doc?.documentElement?.scrollWidth ?? null,
                                    docScrollHeight: doc?.documentElement?.scrollHeight ?? null,
                                    bodyClientWidth: doc?.body?.clientWidth ?? null,
                                    bodyClientHeight: doc?.body?.clientHeight ?? null,
                                    bodyScrollWidth: doc?.body?.scrollWidth ?? null,
                                    bodyScrollHeight: doc?.body?.scrollHeight ?? null,
                                } : null),
                            });
                        }

                        if (!loadIsCurrent()) return finishResolve(false)
                        this.#resizeObserver.observe(doc.body)
                        if (doc.fonts?.ready && doc.fonts.status !== 'loaded') {
                            doc.fonts.ready.then(() => {
                                if (!loadIsCurrent()) return
                                void manabiRunPaginatorBoundary(
                                    'paginator.view.fontsReadyExpand',
                                    { ...basePayload, href: doc?.location?.href ?? null },
                                    () => this.expand(),
                                    { logReaderLoad }
                                )
                            })
                        } else {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.fontsReadyExpand.skipLoaded', {
                                ...basePayload,
                                href: doc?.location?.href ?? null,
                                fontsStatus: doc.fonts?.status ?? null,
                            });
                        }
                        const finishPayload = {
                            ...basePayload,
                            href: doc?.location?.href ?? null,
                            elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                        };
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.load.finish', finishPayload);
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                                phase: 'load.finish',
                                elapsedMs: finishPayload.elapsedMs,
                                documentSubpath: manabiReaderLoadSubpathFromURL(doc?.location?.href),
                                fontsStatus: doc.fonts?.status ?? null,
                                hasExpandedMetrics: !!this.#lastExpandedMetrics,
                                expandedSize: this.#lastExpandedMetrics?.expandedSize ?? null,
                                expandedPageCount: this.#lastExpandedMetrics?.pageCount ?? null,
                            });
                        }
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.load.finish', finishPayload);
                        }
                        finishResolve()
                    } catch (error) {
                        const errorPayload = {
                            ...basePayload,
                            elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                            error: error?.message || String(error),
                        };
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.load.error', errorPayload);
                        if (logReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.load.error', errorPayload);
                        }
                        finishReject(error)
                    }
                }
                const onError = error => {
                    clearTimeout(loadTimeout)
                    this.#iframe.removeEventListener('load', onLoad)
                    this.#loadCleanup = null
                    const errorPayload = {
                        ...basePayload,
                        elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                        error: error?.message || String(error),
                    };
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.iframeError', errorPayload);
                    if (logReaderLoad) {
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.iframeError', errorPayload);
                    }
                    finishReject(error);
                }
                const loadTimeout = setTimeout(() => {
                    onError(new Error('paginatorViewLoadTimeout'))
                }, MANABI_VIEW_LOAD_TIMEOUT_MS)
                loadTimeout?.unref?.()
                this.#loadCleanup = () => {
                    clearTimeout(loadTimeout)
                    this.#iframe.removeEventListener('load', onLoad)
                    this.#iframe.removeEventListener('error', onError)
                    finishResolve(false)
                }
                this.#iframe.addEventListener('load', onLoad, { once: true })
                this.#iframe.addEventListener('error', onError, { once: true })
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.assignSrc', basePayload);
                if (!this.#isCacheWarmer) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.lifecycle', {
                        phase: 'assignSrc',
                        elapsedMs: manabiRound(manabiPerfNow() - loadStartedAt, 1),
                        iframeConnected: this.#iframe.isConnected,
                        elementConnected: this.#element.isConnected,
                    });
                }
                if (logReaderLoad) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.assignSrc', basePayload);
                }
                const coldPreRoot = (!this.#isCacheWarmer && !this.#isPreview
                    && (globalThis.__manabiColdTrace === true || globalThis.top?.__manabiColdTrace === true))
                    ? (globalThis.top?.__manabiLoadEBookPerf ?? globalThis.__manabiLoadEBookPerf)
                    : null;
                if (coldPreRoot && !coldPreRoot.paginator && typeof coldPreRoot.tStart === 'number') {
                    this.#coldPreIframeMs = Math.round(manabiPerfNow() - coldPreRoot.tStart);
                }
                this.#iframe.src = src
                if (!this.#iframe.isConnected && this.#iframe.parentNode !== this.#element) {
                    this.#element.append(this.#iframe)
                }
            }
        })
    }
    async render(layout) {
        //        console.log("render(layout)...")
        if (!layout) {
            //            console.log("render(layout)... return")
            return
        }
        const doc = this.document
        if (!doc?.documentElement || !doc?.body) {
            return
        }
        this._column = layout.flow !== 'scrolled'
        this.layout = layout

        doc.defaultView?.manabi_seedViewportMetrics?.({
            width: Number(layout.width) || 0,
            height: Number(layout.height) || 0,
        })

        const foliateWritingMode = this.#vertical
            ? (this.#verticalRTL ? 'vertical-rl' : 'vertical-lr')
            : 'horizontal-tb'
        // When turning horizontal prose vertical, WebKit can keep the
        // uncombined advance of publisher 縦中横. Recompute the combine
        // style once before pagination, without changing nested passages
        // during normal horizontal display.
        if (this.#vertical && doc.body.dataset.mnbFoliateWritingDirection === 'horizontal') {
            const combined = doc.body.querySelector('.tcy, .upright, .upright-1')
            if (combined) {
                doc.body.setAttribute('data-mnb-reset-tcy', '')
                try {
                    void doc.defaultView.getComputedStyle(combined).textCombineUpright
                } finally {
                    doc.body.removeAttribute('data-mnb-reset-tcy')
                }
            }
        }
        doc.body.dataset.mnbFoliateWritingDirection = this.#vertical ? 'vertical' : 'horizontal'
        doc.body.dataset.mnbFoliateWritingMode = foliateWritingMode
        doc.body.classList.toggle('reader-vertical-writing', this.#vertical)
        if (!this.#isPreview && !this.#isCacheWarmer) doc.defaultView?.manabiApplyDirectionalInjectedFont?.()

        const logReaderLoad = manabiShouldLogPaginatorReaderLoad(this.#isCacheWarmer);
        const renderSignature = manabiPaginatorRenderSignature({
            layout,
            vertical: this.#vertical,
            rtl: this.#rtl,
        })
        const renderPayload = {
            flow: layout.flow ?? null,
            width: Math.round(Number(layout.width) || 0),
            height: Math.round(Number(layout.height) || 0),
            gap: manabiRound(Number(layout.gap) || 0, 2),
            columnWidth: manabiRound(Number(layout.columnWidth) || 0, 2),
            divisor: Number(layout.divisor) || 0,
            vertical: !!this.#vertical,
            rtl: !!this.#rtl,
        }
        if (this.#lastRenderSignature === renderSignature) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.render.skipSameSignature', renderPayload)
            if (logReaderLoad) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.render.skipSameSignature', {
                    ...renderPayload,
                    renderSignature,
                });
            }
            return
        }
        if (this.#renderInFlightSignature === renderSignature && this.#renderInFlightPromise) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.view.render.awaitSameSignature', renderPayload)
            if (logReaderLoad) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.view.render.awaitSameSignature', {
                    ...renderPayload,
                    renderSignature,
                });
            }
            await this.#renderInFlightPromise
            return
        }

        const renderWork = this._column
            ? manabiRunPaginatorBoundary(
                'paginator.view.render.columnize',
                renderPayload,
                () => this.columnize(layout),
                { logReaderLoad }
            )
            : manabiRunPaginatorBoundary(
                'paginator.view.render.scrolled',
                renderPayload,
                () => this.scrolled(layout),
                { logReaderLoad }
            )
        this.#renderInFlightSignature = renderSignature
        this.#renderInFlightPromise = renderWork
        try {
            await renderWork
            this.#lastRenderSignature = renderSignature
        } finally {
            if (this.#renderInFlightPromise === renderWork) {
                this.#renderInFlightPromise = null
                this.#renderInFlightSignature = null
            }
        }
    }
    #prepareTextLayout(doc) {
        const coldSub = this.#coldRenderMetrics;
        const prepStartedAt = coldSub ? manabiPerfNow() : 0;
        // Native chapters start with display:none. Resolve publisher font
        // features after the direction class and final styles are in place,
        // before measuring either the foreground page or its slide preview.
        manabiRevealPaginatorDocument(doc)
        // A same-direction reflow can toggle a publisher media query too.
        if (this.#isCacheWarmer || this.isSingleMediaElementWithoutText()) {
            if (coldSub) {
                coldSub.prepMs = Math.round(manabiPerfNow() - prepStartedAt);
                coldSub.kernMs = 0;
            }
            return
        }
        const typography = globalThis.manabiTategakiText ?? doc.defaultView?.manabiTategakiText
        const kernStartedAt = coldSub ? manabiPerfNow() : 0;
        typography?.kernJapanesePunctuation?.(doc.body)
        const kernMs = coldSub ? (manabiPerfNow() - kernStartedAt) : 0;
        if (this._column && doc.body.dataset.mnbForcedWritingDirection && doc.defaultView) {
            // WebKit needs a fit allowance even with break-after:avoid.
            // Respect chapter breaks and publisher-generated decorations.
            // Read styles together before changing any heading.
            const keep = []
            for (const heading of doc.body.querySelectorAll(':is(h1,h2,h3,h4,h5,h6):lang(ja)')) {
                const next = heading.nextElementSibling
                if (!next?.matches('p') || heading.matches('[class], [style]')) continue
                const style = doc.defaultView.getComputedStyle(heading)
                const prose = doc.defaultView.getComputedStyle(next)
                const after = doc.defaultView.getComputedStyle(heading, '::after')
                if (style.breakAfter === 'avoid' && prose.breakBefore === 'auto'
                    && style.display === 'block' && prose.display === 'block'
                    && ['none', 'normal', '""'].includes(after.content)) keep.push(heading)
            }
            const previous = new Set(doc.body.querySelectorAll('[data-mnb-keep-heading]'))
            for (const heading of keep) {
                if (!previous.delete(heading)) heading.setAttribute('data-mnb-keep-heading', '')
            }
            for (const heading of previous) heading.removeAttribute('data-mnb-keep-heading')
        } else {
            for (const heading of doc.body.querySelectorAll('[data-mnb-keep-heading]'))
                heading.removeAttribute('data-mnb-keep-heading')
        }
        if (coldSub) {
            coldSub.kernMs = Math.round(kernMs);
            coldSub.prepMs = Math.max(0, Math.round((manabiPerfNow() - prepStartedAt) - kernMs));
        }
    }
    async scrolled({
        gap,
        columnWidth
    }) {
        await this.#awaitDirection();
        const vertical = this.#vertical
        const doc = this.document
        const { isJapanese } = getJapaneseLayoutFlags(doc)
        setStylesImportant(doc.documentElement, {
            'box-sizing': 'border-box',
            'padding': vertical ? `${gap}px 0` : `0 ${gap}px`,
            //            border: `${gap}px solid transparent`,
            //            borderWidth: vertical ? `${gap}px 0` : `0 ${gap}px`,
            'column-width': 'auto',
            'height': 'auto',
            'width': 'auto',

            //            // columnize parity
            // columnGap: '0',
            '--paginator-column-gap': `${gap}px`,
            'column-gap': `${gap}px`,
            'column-fill': 'auto',
            'overflow': 'hidden',
            'overflow-wrap': isJapanese ? 'normal' : 'anywhere',
            'word-break': 'normal',
            'line-break': isJapanese ? 'strict' : 'auto',
            '-webkit-line-break': isJapanese ? 'strict' : 'auto',
            // reset some potentially problematic props
            'position': 'static',
            'border': '0',
            'margin': '0',
            'max-height': 'none',
            'max-width': 'none',
            'min-height': 'none',
            'min-width': 'none',
            // fix glyph clipping in WebKit
            '-webkit-line-box-contain': 'block glyphs replaced',

            // columnize parity
            '--paginator-margin': '30px',
        })
        // columnize parity
        setStylesImportant(doc.body, {
            [vertical ? 'max-height' : 'max-width']: `${columnWidth}px`,
            'margin': 'auto',
        })
        this.#prepareTextLayout(doc)
        this.setImageSize()
        this.#debouncedExpand()
        //        await this.expand()
    }
    async columnize({
        width,
        height,
        gap,
        columnWidth,
        divisor,
    }) {
        //        console.log("columnize...")
        await this.#awaitDirection();
        //        console.log("columnize... await'd direction")
        const vertical = this.#vertical
        this._size = vertical ? height : width
        //        console.log("columnize _size = ", this._size)

        const doc = this.document
        const { isJapanese } = getJapaneseLayoutFlags(doc)
        const paginationSide = vertical ? 'height' : 'width'
        const paginationOtherSide = paginationSide === 'width' ? 'height' : 'width'
        let preMeasureGeometryChanged = false
        setStylesImportant(doc.documentElement, {
            'box-sizing': 'border-box',
            'column-width': `${Math.trunc(columnWidth)}px`,
            '--paginator-column-gap': `${gap}px`,
            'column-gap': `${gap}px`,
            'column-fill': 'auto',
            'width': `${width}px`,
            'height': `${height}px`,
            'padding': vertical ? `${gap / 2}px 0` : `0 ${gap / 2}px`,
            'overflow': 'hidden',
            'overflow-wrap': isJapanese ? 'normal' : 'break-word',
            'word-break': 'normal',
            'line-break': isJapanese ? 'strict' : 'auto',
            '-webkit-line-break': isJapanese ? 'strict' : 'auto',
            // reset some potentially problematic props
            'position': 'static',
            'border': '0',
            'margin': '0',
            'max-height': 'none',
            'max-width': 'none',
            'min-height': 'none',
            'min-width': 'none',
            // fix glyph clipping in WebKit
            '-webkit-line-box-contain': 'block glyphs replaced',
        })
        manabiSetPropertyIfChanged(doc.documentElement.style, '--paginator-margin', `30px`)
        setStylesImportant(doc.body, {
            'max-height': 'none',
            'max-width': 'none',
            'margin': '0',
        })
        const coldSub = this.#coldRenderMetrics;
        // Pre-size the iframe to the cached expandedSize before revealing the
        // document from `display:none` so WebKit runs ONE full-chapter layout
        // instead of laying out at 1 page and re-laying out after expand().
        const expandedSizeKey = (!this.#isCacheWarmer && !this.#isPreview)
            ? manabiExpandedSizeCacheKey(doc, this.layout, vertical, this.#rtl)
            : null;
        const cachedExpandedSize = manabiReadCachedExpandedSize(expandedSizeKey, this._size, paginationSide);
        const initialIframeSize = cachedExpandedSize ?? this._size;
        if (coldSub) {
            coldSub.preHit = cachedExpandedSize != null ? 1 : 0;
            coldSub.preSz = cachedExpandedSize;
        }
        if (cachedExpandedSize != null) {
            preMeasureGeometryChanged =
                manabiSetStyleIfChanged(this.#element.style, 'padding', '0px') || preMeasureGeometryChanged
            preMeasureGeometryChanged =
                this.#applyOverlayerGeometry(vertical, paginationSide, initialIframeSize) || preMeasureGeometryChanged
        }
        preMeasureGeometryChanged =
            manabiSetStyleIfChanged(this.#iframe.style, paginationSide, `${initialIframeSize}px`) || preMeasureGeometryChanged
        preMeasureGeometryChanged =
            manabiSetStyleIfChanged(this.#element.style, paginationSide, `${cachedExpandedSize != null ? cachedExpandedSize + this._size * 2 : this._size}px`) || preMeasureGeometryChanged
        preMeasureGeometryChanged =
            manabiSetStyleIfChanged(this.#iframe.style, paginationOtherSide, '100%') || preMeasureGeometryChanged
        preMeasureGeometryChanged =
            manabiSetStyleIfChanged(this.#element.style, paginationOtherSide, '100%') || preMeasureGeometryChanged
        this.#prepareTextLayout(doc)
        const imgStartedAt = coldSub ? manabiPerfNow() : 0;
        this.setImageSize()
        if (coldSub) coldSub.imgMs = Math.round(manabiPerfNow() - imgStartedAt);
        const closeStartedAt = coldSub ? manabiPerfNow() : 0;
        if (!this.#isCacheWarmer) this.#keepClosingPair(doc)
        if (coldSub) coldSub.closeMs = Math.round(manabiPerfNow() - closeStartedAt);
        // Don't infinite loop.
        //        if (!this.needsRenderForMutation) {
        //        console.log("columnize... await expand")
        await this.expand({ immediate: this.#lastExpandSignature == null })
        //        console.log("columnize... await'd expand")
        //            //            this.#debouncedExpand()
        //        }
    }
    #keepClosingPair(doc) {
        // Recheck the unadjusted page after a font or viewport change.
        doc.body.querySelector('[data-mnb-closing-pair]')?.removeAttribute('data-mnb-closing-pair')
        if (!doc.body.dataset.mnbForcedWritingDirection || !doc.defaultView) return

        // Only the last two ordinary paragraphs can qualify. Do not move
        // an entire passage or override a deliberate chapter break.
        const ignored = 'script, style, template, reader-sentinel, mnb-kern'
        const prevContentElement = el => {
            let cur = el?.previousElementSibling ?? null
            while (cur?.matches(ignored)) cur = cur.previousElementSibling
            return cur
        }
        let end = doc.body.lastElementChild
        while (end) {
            if (end.matches(ignored)) end = end.previousElementSibling
            else if (end.matches('main, article, section, div')) end = end.lastElementChild
            else break
        }
        const prior = prevContentElement(end)
        const simple = 'p:lang(ja):not([class], [style])'
        if (!prior?.matches(simple) || !end.matches(simple)
            || prevContentElement(prior)?.matches('h1,h2,h3,h4,h5,h6')) return

        const [extent, axis] = this.#vertical ? ['width', 'y'] : ['height', 'x']
        const line = p => {
            const style = doc.defaultView.getComputedStyle(p)
            if (style.display !== 'block' || style.breakBefore !== 'auto' || style.breakAfter !== 'auto'
                || style.writingMode !== doc.body.dataset.mnbFoliateWritingMode) return
            const rect = p.getBoundingClientRect()
            if (rect[extent] > 0 && rect[extent] <= parseFloat(style.lineHeight) + 1) return rect
        }
        const a = line(prior), b = line(end)
        // Require aligned starts exactly one column apart. An indented
        // closing credit on the same page must not trigger a page turn.
        const stride = this.layout.columnWidth + this.layout.gap
        if (!a || !b || Math.abs(Math.abs(a[axis] - b[axis]) - stride) > 2) return
        prior.setAttribute('data-mnb-closing-pair', '')
        // At large type sizes even two single lines may not fit together.
        const start = prior.getBoundingClientRect()[axis]
        if (Math.abs(start - end.getBoundingClientRect()[axis]) > 2)
            prior.removeAttribute('data-mnb-closing-pair')
    }
    #applyOverlayerGeometry(vertical, side, size) {
        if (!this.#overlayer) return false
        const style = this.#overlayer.element.style
        let changed = false
        changed = manabiSetStyleIfChanged(style, 'margin', '0px') || changed
        changed = manabiSetStyleIfChanged(style, 'left', vertical ? '0px' : `${this._size}px`) || changed
        changed = manabiSetStyleIfChanged(style, 'top', vertical ? `${this._size}px` : '0px') || changed
        changed = manabiSetStyleIfChanged(style, side, `${size}px`) || changed
        return changed
    }
    async #awaitDirection() {
        if (this.#vertical === null) await this.#directionReady;
    }
    #sourceMediaLimits = new WeakMap()
    setImageSize() {
        const {
            width,
            height,
            topMargin = 0,
            bottomMargin = 0,
            margin = 0,
        } = this.layout || {};
        const vertical = this.#vertical;
        const doc = this.document;
        const view = doc?.defaultView;
        if (!view) return;
        const media = doc?.body?.querySelectorAll?.('img, svg, video') || []
        const forcedVertical = vertical && !this.#isCacheWarmer
            && doc?.body?.dataset.mnbForcedWritingDirection === 'vertical'
            && !doc.body.classList.contains('reader-is-single-media-element-without-text')
        if (media.length === 0) {
            if (forcedVertical && this._column && Number.isFinite(height) && Number.isFinite(width) && height > width) {
                for (const figure of doc.body.querySelectorAll('figure[data-mnb-wrap-illustration]')) {
                    figure.removeAttribute('data-mnb-wrap-illustration')
                }
            }
            return;
        }
        const numericWidth = Number.isFinite(width) ? width : 0;
        const numericHeight = Number.isFinite(height) ? height : 0;
        const verticalMaxWidth = Math.max(1, numericWidth - margin * 2);
        const horizontalMaxHeight = Math.max(1, numericHeight - topMargin - bottomMargin - margin * 2);
        let imageCount = 0;
        const parentMediaCounts = new WeakMap();
        const mediaOnlyCache = new WeakMap();
        const textNodeType = doc?.defaultView?.Node?.TEXT_NODE ?? 3;
        const nodeFilter = doc?.defaultView?.NodeFilter ?? globalThis.NodeFilter ?? null;
        const showText = nodeFilter?.SHOW_TEXT ?? 4;
        const filterAccept = nodeFilter?.FILTER_ACCEPT ?? 1;
        const filterReject = nodeFilter?.FILTER_REJECT ?? 2;
        const mediaSelector = 'img, svg, image, picture, video, object, iframe, canvas, embed';
        const ignoredTextContainerSelector = `${mediaSelector}, script, style, noscript`;
        const hasSubstantiveDirectText = parent => {
            for (const node of parent?.childNodes || []) {
                if (node.nodeType === textNodeType && /\S/.test(node.textContent || '')) {
                    return true;
                }
            }
            return false;
        };
        const hasSubstantiveTextExcludingMedia = element => {
            if (!element) return false;
            if (mediaOnlyCache.has(element)) {
                return !mediaOnlyCache.get(element);
            }
            const walker = doc.createTreeWalker?.(element, showText, {
                acceptNode: node => {
                    const parent = node?.parentElement;
                    if (!parent || parent.closest?.(ignoredTextContainerSelector)) {
                        return filterReject;
                    }
                    return /\S/.test(node.textContent || '')
                        ? filterAccept
                        : filterReject;
                },
            });
            const hasText = !!walker?.nextNode?.();
            mediaOnlyCache.set(element, !hasText);
            return hasText;
        };
        const applyVerticalMediaWrapperSizing = element => {
            if (!vertical || !element || element === doc.body || element === doc.documentElement) return;
            // Keep the vertical-only sizing in book-content.css. An inline
            // !important width would survive a return to horizontal writing.
            element.setAttribute('data-mnb-vertical-media-wrapper', '')
        };
        // Restore the publisher's limits before resolving stylesheet rules
        // (including em-sized inline symbols) at the current font and viewport.
        for (const el of media) {
            const source = this.#sourceMediaLimits.get(el)
            if (source) {
                for (const rule of source) el.style.setProperty(...rule)
            } else {
                this.#sourceMediaLimits.set(el, ['max-height', 'max-width'].map(name =>
                    [name, el.style.getPropertyValue(name), el.style.getPropertyPriority(name)]))
            }
        }
        const columnLength = Math.trunc(this.layout?.columnWidth || 0)
        const illustrationHeight = Math.min(horizontalMaxHeight, columnLength) * 0.32
        const wrappedImages = new Map()
        const illustrationWidths = new Map()
        // Batch style reads before changing media sizes. Float only simple art
        // followed by ordinary prose. WebKit can mispaginate cleared floats.
        if (forcedVertical && this._column && numericHeight > numericWidth) {
            // A previous wrap replaces the publisher’s margins and float.
            // Restore them before measuring a resized page or larger type.
            for (const figure of doc.body.querySelectorAll('figure[data-mnb-wrap-illustration]')) {
                figure.removeAttribute('data-mnb-wrap-illustration')
            }
            for (const img of media) {
                const figure = img.parentElement
                if (img.localName !== 'img' || figure?.localName !== 'figure'
                    || hasSubstantiveDirectText(figure)) continue
                // A short caption beside the image can share its float. Keep
                // multi-line or complex figures in the publisher's block flow.
                const caption = img.nextElementSibling
                let wrapHeight = illustrationHeight
                let compactCaption = false
                if (figure.childElementCount !== 1) {
                    if (figure.childElementCount !== 2 || caption?.localName !== 'figcaption'
                        || caption.querySelector(mediaSelector + ', br')) continue
                    const style = view.getComputedStyle(caption)
                    if (style.writingMode !== 'vertical-rl') continue
                    const em = parseFloat(style.fontSize)
                    const range = doc.createRange()
                    range.selectNodeContents(caption)
                    const bounds = range.getBoundingClientRect()
                    if (!bounds.height || bounds.height > columnLength * 0.4
                        || bounds.width > em * 2) continue
                    // Only tighten captions that fit in two short lines. Keep
                    // the full measured height for the prose clearance check.
                    compactCaption = bounds.height <= 11 * em && style.whiteSpace === 'normal'
                        && img.naturalWidth > img.naturalHeight
                    wrapHeight = Math.max(wrapHeight, bounds.height)
                }
                const prose = figure.nextElementSibling
                if (prose?.localName !== 'p' || prose.querySelector(mediaSelector)
                    || !hasSubstantiveTextExcludingMedia(prose)) continue
                const text = view.getComputedStyle(prose)
                const art = view.getComputedStyle(figure)
                const image = view.getComputedStyle(img)
                if (text.writingMode !== 'vertical-rl' || text.display !== 'block'
                    || art.writingMode !== text.writingMode || image.clear !== 'none' || image.float !== 'none'
                    || text.clear !== 'none' || text.float !== 'none' || art.clear !== 'none'
                    || art.float !== 'none') continue
                // JLReq-d recommends avoiding wraps of ten characters or fewer.
                // Reserve the figure's 1em bottom margin and first-line indent.
                const advance = parseFloat(text.fontSize) + Math.max(0, parseFloat(text.letterSpacing) || 0)
                const indent = parseFloat(text.textIndent) * (text.textIndent.endsWith('%') ? columnLength / 100 : 1)
                // The paragraph may be shorter than the page (e.g. max-inline-size).
                const available = Math.min(columnLength, prose.clientHeight)
                const remaining = available - wrapHeight - parseFloat(art.fontSize)
                    - Math.max(0, indent) - parseFloat(text.paddingTop) - parseFloat(text.paddingBottom)
                if (remaining >= 11 * advance) {
                    wrappedImages.set(img, compactCaption ? 'compact-caption' : '')
                } else {
                    // If a modest reduction leaves two full lines beside
                    // the art, avoid stranding a single line on this page.
                    const width = numericWidth - parseFloat(art.marginLeft) - parseFloat(art.marginRight)
                        - 2 * parseFloat(text.lineHeight) - 1
                    if (width >= numericWidth * 0.36 && width < numericWidth * 0.5) illustrationWidths.set(img, width)
                }
            }
        }
        const sizeLimit = (source, cap) => {
            if (source === 'none' || source === cap) return cap
            const limit = `min(${source}, ${cap})`
            const css = view.CSS ?? globalThis.CSS
            return css?.supports?.('max-width', limit) ? limit : cap
        }
        const limits = new Map()
        for (const el of media) {
            const { maxWidth, maxHeight } = view.getComputedStyle(el)
            limits.set(el, { maxWidth, maxHeight })
        }
        const applyMediaSizeLimits = (el, { inlineIllustration, wrapIllustration }) => {
            const { maxWidth, maxHeight } = limits.get(el)
            const mediaWidth = inlineIllustration
                ? Math.min(verticalMaxWidth, illustrationWidths.get(el) ?? numericWidth * (wrapIllustration ? 0.45 : 0.5))
                : verticalMaxWidth
            const verticalMaxHeight = wrapIllustration ? `${illustrationHeight}px` : '100%'
            Object.assign(el.style, {
                maxHeight: sizeLimit(maxHeight, vertical ? verticalMaxHeight : `${horizontalMaxHeight}px`),
                maxWidth: sizeLimit(maxWidth, vertical ? `${mediaWidth}px` : '100%'),
            })
        }
        for (const el of media) {
            imageCount += 1;
            // Leave space for adjacent text on small vertical pages. Covers
            // and full-page artwork keep the entire page.
            const figure = el.closest('figure')
            const inlineIllustration = figure && forcedVertical
            const wrapIllustration = wrappedImages.has(el)
            if (wrapIllustration) figure.setAttribute('data-mnb-wrap-illustration', wrappedImages.get(el))
            else figure?.removeAttribute('data-mnb-wrap-illustration')
            applyMediaSizeLimits(el, { inlineIllustration, wrapIllustration })
            Object.assign(el.style, {
                objectFit: 'contain',
                pageBreakInside: vertical ? 'auto' : 'avoid',
                breakInside: vertical ? 'auto' : 'avoid',
                boxSizing: 'border-box',
            });
            const parent = el.parentElement;
            let parentMediaCount = parentMediaCounts.get(parent);
            if (parent && parentMediaCount == null) {
                parentMediaCount = parent.querySelectorAll?.('img, svg, video')?.length ?? 0;
                parentMediaCounts.set(parent, parentMediaCount);
            }
            // A figcaption is nested text. Keep the author's break rules
            // instead of resetting this figure as an image-only wrapper.
            if (parent && parent !== doc.body && !hasSubstantiveDirectText(parent) && parentMediaCount === 1
                && !(parent === figure && figure.querySelector('figcaption'))) {
                Object.assign(parent.style, {
                    pageBreakInside: vertical ? 'auto' : 'avoid',
                    breakInside: vertical ? 'auto' : 'avoid',
                    webkitColumnBreakInside: vertical ? 'auto' : 'avoid',
                    boxSizing: 'border-box',
                });
            }
            let ancestor = parent;
            while (vertical && ancestor && ancestor !== doc.body && ancestor !== doc.documentElement) {
                if (ancestor.matches?.('p, figure, div')) {
                    let ancestorMediaCount = parentMediaCounts.get(ancestor);
                    if (ancestorMediaCount == null) {
                        ancestorMediaCount = ancestor.querySelectorAll?.(mediaSelector)?.length ?? 0;
                        parentMediaCounts.set(ancestor, ancestorMediaCount);
                    }
                    if (ancestorMediaCount === 1 && !hasSubstantiveTextExcludingMedia(ancestor)) {
                        applyVerticalMediaWrapperSizing(ancestor);
                    }
                }
                ancestor = ancestor.parentElement;
            }
        }
        // In vertical multicol a float that is too wide can land on the
        // next page *after* its following prose. Try a single caption line
        // first, then let normal block flow preserve the reading order.
        // Read all geometry together so each fallback costs one layout.
        if (wrappedImages.size) {
            const entries = Array.from(wrappedImages.keys(), img => [img, img.parentElement])
            const displaced = figure => {
                const first = figure.nextElementSibling?.getClientRects?.()[0]
                return first && figure.getBoundingClientRect().top > first.top + columnLength / 2
            }
            const compact = entries.filter(([, figure]) =>
                figure.getAttribute('data-mnb-wrap-illustration') === 'compact-caption' && displaced(figure))
            for (const [, figure] of compact) figure.setAttribute('data-mnb-wrap-illustration', 'caption')
            // Ruby can make even the single-line caption a little too wide.
            // Try a narrower image before giving up the float and moving the
            // whole figure to the next page. Preserve any tighter author limit.
            for (const [img] of compact.filter(([, figure]) => displaced(figure))) {
                illustrationWidths.set(img, numericWidth * 0.4)
                applyMediaSizeLimits(img, { inlineIllustration: true, wrapIllustration: true })
            }
            for (const [img, figure] of entries.filter(([, figure]) => displaced(figure))) {
                figure.removeAttribute('data-mnb-wrap-illustration')
                illustrationWidths.delete(img)
                applyMediaSizeLimits(img, { inlineIllustration: true, wrapIllustration: false })
            }
        }
    }
    #makeExpandSignature() {
        const doc = this.document
        return JSON.stringify({
            column: !!this._column,
            vertical: !!this.#vertical,
            rtl: !!this.#rtl,
            size: manabiRound(Number(this._size) || 0, 2),
            render: this.#renderInFlightSignature || this.#lastRenderSignature,
            href: doc?.location?.href ?? null,
        })
    }
    expand({ skipIfSignatureUnchanged = false, immediate = false } = {}) {
        // Resize/font callbacks commonly converge before the next frame. Share that
        // scheduled pass, while clearing the slot as soon as work starts so a real
        // geometry change during expansion can enqueue a follow-up pass.
        if (this.#scheduledExpandPromise) {
            return this.#scheduledExpandPromise
        }
        const expandGeneration = this.#expandGeneration
        const expandStartedAt = manabiPerfNow();
        const coldSub = this.#coldRenderMetrics;
        const scheduleExpand = immediate
            ? callback => Promise.resolve().then(callback)
            : callback => requestAnimationFrame(callback)
        //        console.log("expand...")
        const scheduledPromise = new Promise((resolve, reject) => {
            scheduleExpand(async () => {
                const rafStartedAt = manabiPerfNow();
                if (coldSub) coldSub.rafMs = Math.round(rafStartedAt - expandStartedAt);
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.expand.rafWait', expandStartedAt, {
                    cacheWarmer: this.#isCacheWarmer,
                    column: this._column,
                    vertical: this.#vertical,
                }, 0);
                if (this.#scheduledExpandPromise === scheduledPromise) {
                    this.#scheduledExpandPromise = null
                }
                if (expandGeneration !== this.#expandGeneration) {
                    resolve()
                    return
                }
                let expandSignature = null
                try {
                    //                console.log("expand... inside 0")
                    const doc = this.document
                    const documentElement = doc?.documentElement
                    if (!doc?.body || !documentElement || !this.#iframe?.isConnected) {
                        resolve()
                        return
                    }
                    const defaultSide = this.#vertical ? 'height' : 'width'
                    const defaultOtherSide = defaultSide === 'width' ? 'height' : 'width'
                    let expandedMetrics = null
                    expandSignature = this.#makeExpandSignature()
                    if (skipIfSignatureUnchanged
                        && this.#lastExpandSignature === expandSignature
                        && this.#lastExpandedMetrics?.loadingSettled === true) {
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.expand.skipSameSignature', {
                            cacheWarmer: this.#isCacheWarmer,
                            column: this._column,
                            vertical: this.#vertical,
                        });
                        resolve()
                        return
                    }
                    const beforeExpandStartedAt = manabiPerfNow();
                    await this.onBeforeExpand()
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.expand.beforeExpand', beforeExpandStartedAt, {
                        cacheWarmer: this.#isCacheWarmer,
                        column: this._column,
                        vertical: this.#vertical,
                    }, 0);
                    if (this._column) {
                        const contentMeasureStartedAt = manabiPerfNow();
                        const lastSubstantiveMatch = this.#syncColumnContentRange(doc)
                        const lastSubstantiveNode = lastSubstantiveMatch?.node ?? null
                        const contentRect = this.#contentRange.getBoundingClientRect()
                        const inlineProgression = this.#usesInlineProgressionForVerticalColumn(contentRect)
                        const side = inlineProgression ? 'width' : defaultSide
                        const otherSide = side === 'width' ? 'height' : 'width'
                        const scrollProp = side === 'width' ? 'scrollLeft' : 'scrollTop'
                        // Capture scroll state while the content measurement above has
                        // already resolved layout. Reading it after the geometry writes
                        // below would force WebKit to synchronously lay out the section
                        // again just to assemble the cached page metrics.
                        const scrollStart = Math.abs(this.container?.[scrollProp] ?? 0)
                        // offset caused by column break at the start of the page
                        // which seem to be supported only by WebKit and only for horizontal writing
                        const rootRect = documentElement.getBoundingClientRect()
                        const contentStart = this.#vertical ? 0 : (
                            this.#rtl ? rootRect.right - contentRect.right : contentRect.left - rootRect.left
                        )
                        const contentSize = contentStart + contentRect[side]
                        let lastNodeDiag = null
                        let lastSubstantivePage = null
                        if (lastSubstantiveNode && !inlineProgression) {
                            try {
                                const lastRect = lastSubstantiveMatch.rect ?? null
                                let lastClientRects = null
                                if (lastSubstantiveNode.nodeType === 1) {
                                    if (typeof lastSubstantiveNode.getClientRects === 'function') {
                                        lastClientRects = lastSubstantiveNode.getClientRects()
                                    }
                                } else if (lastSubstantiveNode.nodeType === 3) {
                                    const r = lastSubstantiveMatch.measureRange
                                        ?? (typeof doc.createRange === 'function' ? doc.createRange() : null)
                                    if (r) {
                                        if (!lastSubstantiveMatch.measureRange) r.selectNode(lastSubstantiveNode)
                                        if (typeof r.getClientRects === 'function') {
                                            lastClientRects = r.getClientRects()
                                        }
                                    }
                                }
                                lastSubstantivePage = manabiComputeNodeLastColumnPage({
                                    rects: (lastClientRects && lastClientRects.length > 0) ? lastClientRects : (lastRect ? [lastRect] : null),
                                    rootStart: side === 'height' ? rootRect.top : rootRect.left,
                                    rootEnd: side === 'height' ? rootRect.bottom : rootRect.right,
                                    side,
                                    rtl: this.#rtl,
                                    pageSize: this._size,
                                    gap: this.layout?.gap ?? 0,
                                })
                                lastNodeDiag = {
                                    nodeType: lastSubstantiveNode.nodeType,
                                    tag: lastSubstantiveNode.localName || lastSubstantiveNode.parentElement?.localName || null,
                                    page: lastSubstantivePage,
                                    end: lastRect
                                        ? manabiRound(
                                            side === 'height'
                                                ? (lastRect.bottom - rootRect.top)
                                                : (this.#rtl ? (rootRect.right - lastRect.left) : (lastRect.right - rootRect.left)),
                                            1
                                        )
                                        : null,
                                }
                            } catch (_error) {}
                        }
                        const maxTrailingOverhangPx = Math.max(
                            (Number.isFinite(this.layout?.gap) ? this.layout.gap : 0) * 2,
                            48
                        )
                        const pageCount = manabiComputeColumnPageCount({
                            contentSize,
                            pageSize: this._size,
                            lastSubstantivePage,
                            maxTrailingOverhangPx,
                        })
                        const expandedSize = pageCount * this._size
                        const remainder = this._size > 0 ? contentSize % this._size : null
                        if (coldSub) coldSub.measMs = Math.round(manabiPerfNow() - contentMeasureStartedAt);
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.expand.contentMeasure', contentMeasureStartedAt, {
                            cacheWarmer: this.#isCacheWarmer,
                            vertical: this.#vertical,
                            inlineProgression,
                            contentSize: manabiRound(contentSize, 1),
                            pageCount,
                        }, 0);
                        expandedMetrics = {
                            column: true,
                            side,
                            otherSide,
                            contentRectWidth: contentRect.width,
                            contentRectHeight: contentRect.height,
                            contentRectStart: side === 'height' ? contentRect.top : contentRect.left,
                            contentRectEnd: side === 'height' ? contentRect.bottom : contentRect.right,
                            contentSize,
                            expandedSize,
                            pageCount,
                            size: this._size,
                            inlineProgression,
                            scrollProp,
                            scrollStart,
                            contentStart,
                            remainder,
                            divisor: this.layout?.divisor ?? null,
                            gap: this.layout?.gap ?? null,
                            lastNodeDiag,
                        }
                        const geometryApplyStartedAt = manabiPerfNow();
                        let geometryChanged = false
                        const geomProps = coldSub ? [] : null
                        const trackGeom = (tag, changed) => {
                            if (changed) {
                                geometryChanged = true
                                if (geomProps) geomProps.push(tag)
                            }
                        }
                        trackGeom('pad', manabiSetStyleIfChanged(this.#element.style, 'padding', '0px'))
                        trackGeom('ifS', manabiSetStyleIfChanged(this.#iframe.style, side, `${expandedSize}px`))
                        trackGeom('elS', manabiSetStyleIfChanged(this.#element.style, side, `${expandedSize + this._size * 2}px`))
                        trackGeom('ifO', manabiSetStyleIfChanged(this.#iframe.style, otherSide, '100%'))
                        trackGeom('elO', manabiSetStyleIfChanged(this.#element.style, otherSide, '100%'))
                        if (documentElement) {
                            trackGeom('doc', manabiSetStyleIfChanged(documentElement.style, side, `${this._size}px`))
                        }
                        if (this.#overlayer) {
                            trackGeom('ovl', this.#applyOverlayerGeometry(this.#vertical, side, expandedSize))
                            if (geometryChanged) {
                                this.#overlayer.redraw()
                            }
                        }
                        if (coldSub) {
                            coldSub.geomMs = Math.round(manabiPerfNow() - geometryApplyStartedAt);
                            coldSub.geomChg = geometryChanged ? 1 : 0;
                            if (geometryChanged && geomProps.length > 0) {
                                coldSub.geomProps = geomProps.join(',');
                                coldSub.expSz = expandedSize;
                            }
                        }
                        if (!this.#isCacheWarmer && !this.#isPreview && expandedSize > 0) {
                            const writeCacheKey = manabiExpandedSizeCacheKey(doc, this.layout, this.#vertical, this.#rtl);
                            if (writeCacheKey) {
                                manabiWriteCachedExpandedSize(writeCacheKey, expandedSize, side);
                            }
                        }
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.expand.geometryApply', geometryApplyStartedAt, {
                            cacheWarmer: this.#isCacheWarmer,
                            vertical: this.#vertical,
                            inlineProgression,
                            geometryChanged,
                            overlayer: !!this.#overlayer,
                        }, 0);
                    } else {
                        const side = defaultSide
                        const otherSide = defaultOtherSide
                        const contentSize = documentElement.getBoundingClientRect()[side]
                        const expandedSize = contentSize
                        expandedMetrics = {
                            column: false,
                            side,
                            otherSide,
                            contentRectWidth: null,
                            contentRectHeight: null,
                            contentSize,
                            expandedSize,
                            pageCount: this._size > 0 ? Math.max(1, Math.ceil(expandedSize / this._size)) : 0,
                            size: this._size,
                            inlineProgression: false,
                            scrollProp: null,
                        }
                        const {
                            topMargin,
                            bottomMargin
                        } = this.layout
                        //                    const paddingTop = `${marginTop}px`
                        //                    const paddingBottom = `${marginBottom}px`
                        const paddingTop = `${topMargin}px`
                        const paddingBottom = `${bottomMargin}px`
                        if (this.#vertical) {
                            manabiSetStyleIfChanged(this.#element.style, 'paddingLeft', paddingTop)
                            manabiSetStyleIfChanged(this.#element.style, 'paddingRight', paddingBottom)
                            manabiSetStyleIfChanged(this.#element.style, 'paddingTop', '0px')
                            manabiSetStyleIfChanged(this.#element.style, 'paddingBottom', '0px')
                        } else {
                            manabiSetStyleIfChanged(this.#element.style, 'paddingLeft', '0px')
                            manabiSetStyleIfChanged(this.#element.style, 'paddingRight', '0px')
                            manabiSetStyleIfChanged(this.#element.style, 'paddingTop', paddingTop)
                            manabiSetStyleIfChanged(this.#element.style, 'paddingBottom', paddingBottom)
                        }
                        manabiSetStyleIfChanged(this.#iframe.style, side, `${expandedSize}px`)
                        manabiSetStyleIfChanged(this.#element.style, side, `${expandedSize}px`)
                        manabiSetStyleIfChanged(this.#iframe.style, otherSide, '100%')
                        manabiSetStyleIfChanged(this.#element.style, otherSide, '100%')
                        if (this.#overlayer) {
                            let overlayerChanged = false
                            if (this.#vertical) {
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginLeft', paddingTop) || overlayerChanged
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginRight', paddingBottom) || overlayerChanged
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginTop', '0px') || overlayerChanged
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginBottom', '0px') || overlayerChanged
                            } else {
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginLeft', '0px') || overlayerChanged
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginRight', '0px') || overlayerChanged
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginTop', paddingTop) || overlayerChanged
                                overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'marginBottom', paddingBottom) || overlayerChanged
                            }
                            overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'left', '0px') || overlayerChanged
                            overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, 'top', '0px') || overlayerChanged
                            overlayerChanged = manabiSetStyleIfChanged(this.#overlayer.element.style, side, `${expandedSize}px`) || overlayerChanged
                            if (overlayerChanged) {
                                this.#overlayer.redraw()
                            }
                        }
                    }
                    //                console.log("expand... call onexpand")
                    this.#lastExpandSignature = expandSignature
                    this.#lastExpandedMetrics = expandedMetrics
                    const onExpandStartedAt = manabiPerfNow();
                    await this.onExpand(expandedMetrics)
                    if (coldSub) coldSub.onExpMs = Math.round(manabiPerfNow() - onExpandStartedAt);
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.expand.onExpand', onExpandStartedAt, {
                        cacheWarmer: this.#isCacheWarmer,
                        column: this._column,
                        vertical: this.#vertical,
                    }, 0);
                    if (this.#lastExpandedMetrics) {
                        this.#lastExpandedMetrics.loadingSettled = true
                    }
                    //                console.log("expand... call'd onexpand")
                    resolve()
                } catch (error) {
                    reject(error)
                } finally {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.expand.raf', expandStartedAt, {
                        cacheWarmer: this.#isCacheWarmer,
                        column: this._column,
                        scrolled: !this._column,
                        vertical: this.#vertical,
                        rafWorkMs: manabiRound(manabiPerfNow() - rafStartedAt, 1),
                    });
                }
            })
        })
        this.#scheduledExpandPromise = scheduledPromise
        return scheduledPromise
    }
    set overlayer(overlayer) {
        this.#overlayer = overlayer
        this.#element.append(overlayer.element)
    }
    get overlayer() {
        return this.#overlayer
    }
    #syncColumnContentRange(doc) {
        const body = doc?.body
        if (!body) return null
        if (typeof body.getBoundingClientRect === 'function') {
            try {
                const bodyRect = body.getBoundingClientRect()
                if (bodyRect && bodyRect.width <= 0 && bodyRect.height <= 0) {
                    this.#contentRange.selectNodeContents(body)
                    return null
                }
            } catch (_error) {}
        }
        let measureRange = null
        let lastMatchedRect = null
        const getComputedStyle = typeof doc.defaultView?.getComputedStyle === 'function'
            ? doc.defaultView.getComputedStyle.bind(doc.defaultView)
            : null
        const isSubtreeHidden = node => {
            try {
                if (typeof node.getBoundingClientRect !== 'function') return false
                const rect = node.getBoundingClientRect()
                if (rect && rect.width === 0 && rect.height === 0 && getComputedStyle) {
                    return getComputedStyle(node)?.display === 'none'
                }
                return false
            } catch (_error) {
                return false
            }
        }
        const hasVisibleBox = node => {
            try {
                let rect = null
                if (node.nodeType === 1 && typeof node.getBoundingClientRect === 'function') {
                    rect = node.getBoundingClientRect()
                } else if (node.nodeType === 3 && typeof doc.createRange === 'function') {
                    if (!measureRange) measureRange = doc.createRange()
                    measureRange.selectNode(node)
                    rect = measureRange.getBoundingClientRect()
                }
                if (rect && (rect.width > 0 || rect.height > 0)) {
                    lastMatchedRect = rect
                    return true
                }
                return false
            } catch (_error) {
                return false
            }
        }
        const lastSubstantiveNode = manabiFindLastSubstantiveContentNode(body, { hasVisibleBox, isSubtreeHidden })
        if (lastSubstantiveNode) {
            try {
                this.#contentRange.setStart(body, 0)
                this.#contentRange.setEndAfter(lastSubstantiveNode)
                return {
                    node: lastSubstantiveNode,
                    measureRange: lastSubstantiveNode.nodeType === 3 ? measureRange : null,
                    rect: lastMatchedRect,
                }
            } catch (_error) {}
        }
        this.#contentRange.selectNodeContents(body)
        return null
    }
    #usesInlineProgressionForVerticalColumn(contentRect) {
        if (!this.#vertical || !this._column) return false
        const body = this.document?.body
        if (!body) return false
        const isEBook = body.dataset?.isEbook === 'true' || body.classList?.contains?.('readability-mode')
        const isManabiVertical = body.dataset?.mnbFoliateWritingDirection === 'vertical'
            || body.classList?.contains?.('reader-vertical-writing')
        if (!isEBook || !isManabiVertical) return false
        const rectWidth = Number(contentRect?.width) || 0
        const rectHeight = Number(contentRect?.height) || 0
        const scrollWidth = Number(body.scrollWidth) || 0
        const scrollHeight = Number(body.scrollHeight) || 0
        return rectWidth > rectHeight * 2 && scrollWidth > scrollHeight * 2
    }
    prepareForReuse() {
        this.#expandGeneration += 1
        this.#chapterDirection = null
        this.#scheduledExpandPromise = null
        this.#loadCleanup?.()
        this.#loadCleanup = null
        const body = this.document?.body
        if (body) this.#resizeObserver.unobserve(body)
        this.#overlayer?.element?.remove?.()
        this.#overlayer = null
    }
    destroy() {
        this.prepareForReuse()
    }
}

class PaginatorDirectNavigationCancelled extends Error {
    constructor(reason = 'rendererNavigationSuperseded') {
        super(`Paginator direct navigation was cancelled: ${reason}`)
        this.name = 'PaginatorDirectNavigationCancelled'
        this.reason = reason
    }
}

export const manabiCommitPaginatorDocumentState = ({
    state,
    publishCommit,
    requireCurrent,
    takePendingRelocation,
    publishRelocation,
}) => {
    if (!state || state.committed === true) return false
    const pendingRelocation = takePendingRelocation?.()
    state.committed = true
    publishCommit()
    requireCurrent?.()

    if (pendingRelocation != null) {
        publishRelocation?.(pendingRelocation)
        requireCurrent?.()
    }
    return true
}

// NOTE: everything here assumes the so-called "negative scroll type" for RTL
export class Paginator extends HTMLElement {
    static observedAttributes = [
        'flow', 'gap', 'marginTop', 'marginBottom',
        'max-inline-size', 'max-block-size', 'max-column-count',
    ]
    #root = this.attachShadow({
        mode: 'closed'
    })
    #debouncedRender = this.render.bind(this)
    #lastResizerRect = null
    #resizeObserver = new ResizeObserver(entries => {
        if (this.#destroyed || this.#isCacheWarmer) return;

        const entry = entries[0];
        const rect = entry.contentRect;

        const newSize = {
            width: Math.round(rect.width),
            height: Math.round(rect.height),
            top: Math.round(rect.top),
            left: Math.round(rect.left),
        };
        //        console.log("RESIZE OBS...", newSize)

        const old = this.#lastResizerRect
        const unchanged =
            old &&
            newSize.width === old.width &&
            newSize.height === old.height &&
            newSize.top === old.top &&
            newSize.left === old.left

        if (unchanged) {
            return
        }

        this.#cancelSlideInteraction()
        this.#lastResizerRect = newSize
        this.#cachedSizes = null
        this.#cachedVerticalPaginatedSizes = null
        this.#sizesPromise = null
        //            console.log("sizes() from resize updated to ", this.#cachedSizes)
        this.#cachedStart = null
        this.#invalidatePageMetricsCache()
        this.#invalidateVisibleRangeCache()

        if (this.#isLoading) {
            return
        }

        //        this.render()
        //        requestAnimationFrame(() => {
        this.#debouncedRender();
        //        })
    })
    #slideController = null
    #bookEndcap = null
    get bookEndcap() { return this.#bookEndcap }
    set bookEndcap(value) {
        this.#bookEndcap = value
        this.#slideController?.bindEndcap(value?.element)
    }
    #slidePreview = null
    #slideCache = null
    #slideSequence = 0
    #settledSlideMetrics = null
    #lastDisplaySettlePromise = null
    #slidePrewarmTimer = null
    #slidePrewarmAbort = null
    #currentSlideTopTranslateX = 0
    #pendingNativeSlideTurns = new Map()
    #chapterLoad = null
    #snapshotPeekActive = false
    #nativeChainedCommitActive = false
    #snapshotPeekSaved = null
    #liveSlideJumpTarget = null
    #liveJumpGeneration = 0
    #top
    #transitioning = false;
    //    #background
    #container
    #header
    #footer
    #view
    #displayedView = null
    #displayedIndex = null
    #viewDocumentDetails = new WeakMap()
    #documentInputCleanups = new Map()
    #hostInputRegistrations = []
    #pendingProvisionalRelocation = null
    #destroyed = false
    #containerScrollListener = null
    #liveScrollListener = null
    #settledScrollListener = null
    #containerLifecycleInstalled = false
    #lifecycleGeneration = 0
    #lifecycleCancellationListeners = new Set()
    #vertical = null
    #verticalRTL = null
    #rtl = null
    #directionReadyResolve = null;
    #directionReady = new Promise(r => (this.#directionReadyResolve = r));
    #topMargin = 0
    #bottomMargin = 0
    #index = -1
    #anchor = 0 // anchor view to a fraction (0-1), Range, or Element
    #justAnchored = false
    #isLoading = false
    #locked = false // while true, prevent any further navigation
    #lockedAt = null
    #directNavigationOwner = null
    #directNavigationSequence = 0
    #pastContentCorrectionSequence = 0
    #queuedPageTurn = null
    #styles
    #bookContentStylesPromise = null
    #bookContentStylesReadyMap = new WeakMap()
    #styleMap = new WeakMap()
    #scrollBounds
    #touchState
    #isCacheWarmer = false
    #skipTouchEndOpacity = false
    #isAdjustingSelectionHandle = false
    #wheelCooldown = false
    #wheelCooldownTimer = null
    #wheelGestureDelta = 0
    #wheelGestureTimer = null
    #suspendOnExpandAnchor = false
    #prefetchTimer = null
    #prefetchCache = new Map()
    #pendingPageTurnDirection = null
    #pendingPageTurnStep = null
    #pendingPageTurnQueueAllowed = false
    #pendingPageTurnRequestedPage = null
    #pendingPageTurnPageCount = null
    #lastSettledPageTurn = null

    #cachedSizes = null
    #cachedVerticalPaginatedSizes = null
    #cachedStart = null
    #sizesPromise = null
    #viewSizePromise = null
    #lastRenderContainerSize = null
    #lastTypographyRenderSignature = null
    #renderInFlightTypographySignature = null
    #renderInFlightPromise = null
    #renderGeneration = 0
    #visibleRangeCache = null
    #visibleRangeInFlight = null
    #visibleRangeCacheVersion = 0
    #lastGeometryVisibleSentinelDiagnostics = null
    #pageMetricsCache = null
    #lastRelocateDispatchSignature = null
    #elementVisibilityObserver = null
    #pendingSentinelObservations = new Set()
    #elementMutationObserver = null
    #mediaVisualDiagnosticsToken = 0
    #loadingWatchdogToken = 0

    constructor() {
        super()
        const {
            gapPct,
            topMarginPx,
            bottomMarginPx,
            sideMarginPx,
            maxInlineSizePx,
            maxBlockSizePx,
            maxColumnCount,
            maxColumnCountPortrait
        } = CSS_DEFAULTS;
    const topSpacingCSS = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
        ? `
                --_top-margin: ${topMarginPx}px;
                --_bottom-margin: ${bottomMarginPx}px;
                --_side-margin: var(--side-nav-width, ${sideMarginPx}px);
            `
            : `
                --_margin: ${topMarginPx}px;
                --_side-margin: var(--side-nav-width, ${sideMarginPx}px);
            `;
        const gridTemplateColumnsCSS = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
            ? `
                var(--_side-margin)
                1fr
                minmax(0, calc(var(--_max-width) - var(--_gap)))
                1fr
                var(--_side-margin)
            `
        : `
                var(--_side-margin)
                var(--_half-gap)
                minmax(0, calc(var(--_max-width) - var(--_gap)))
                var(--_half-gap)
                var(--_side-margin)
            `;
        const gridTemplateRowsCSS = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
            ? `
                minmax(var(--_top-margin), 1fr)
                minmax(0, var(--_max-height))
                minmax(var(--_bottom-margin), 1fr)
            `
            : `
                minmax(var(--_margin), 1fr)
                minmax(0, var(--_max-height))
                minmax(var(--_margin), 1fr)
            `;
        const headerFooterHeightCSS = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
            ? `
                #header {
                    height: var(--_top-margin);
                }
                #footer {
                    height: var(--_bottom-margin);
                }
            `
            : `
                #header, #footer {
                    height: var(--_margin);
                }
            `;
        const verticalPaginatedCSS = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
            ? `
                #top.mnb-vertical-paginated {
                    grid-template-rows: 0 minmax(0, 1fr) 0;
                }
                #top.mnb-vertical-paginated #container {
                    grid-row: 1 / -1;
                }
                #top.mnb-vertical-paginated #header,
                #top.mnb-vertical-paginated #footer {
                    display: none;
                    height: 0;
                }
            `
            : '';
        this.#root.innerHTML = `<style>
            :host {
                display: block;
                container-type: size;
            }
            :host, #top {
                box-sizing: border-box;
                position: relative;
                overflow: hidden;
                width: 100%;
                height: 100%;
            }
            #top {
                --_gap: ${gapPct}%;
                ${topSpacingCSS}
                --_max-inline-size: ${maxInlineSizePx}px;
                --_max-block-size: ${maxBlockSizePx}px;
                --_max-column-count: ${maxColumnCount};
                --_max-column-count-portrait: ${maxColumnCountPortrait};
                --_max-column-count-spread: var(--_max-column-count);
                --_half-gap: calc(var(--_gap) / 2);
                --_max-width: calc(var(--_max-inline-size) * var(--_max-column-count-spread));
                --_max-height: var(--_max-block-size);
                display: grid;
                grid-template-columns: ${gridTemplateColumnsCSS};
                grid-template-rows: ${gridTemplateRowsCSS};
                &.vertical {
                    --_max-column-count-spread: var(--_max-column-count-portrait);
                    --_max-width: var(--_max-block-size);
                    --_max-height: calc(var(--_max-inline-size) * var(--_max-column-count-spread));
                }
                @container (orientation: portrait) {
                    & {
                        --_max-column-count-spread: var(--_max-column-count-portrait);
                    }
                    &.vertical {
                        --_max-column-count-spread: var(--_max-column-count);
                    }
                }
            }
            /* Only native iOS 27+ supplies measured corners. Other platforms stay square. */
            :host([page-turn="slide"]) {
                border-radius: var(--reader-page-radius, 0px);
                overflow: visible;
                touch-action: pan-y pinch-zoom;
            }
            :host([page-turn="slide"]) #top {
                border-radius: inherit;
                overflow: visible;
                clip-path: inset(calc(-1 * var(--reader-page-bleed-top, 0px)) 0 calc(-1 * var(--reader-page-bleed-bottom, 0px)) 0 round var(--reader-page-radius, 0px));
                isolation: isolate;
            }
            .mnb-slide-paper { display: none; }
            :host([page-turn="slide"]) .mnb-slide-paper {
                display: block;
                /* The native reader palette stays live through drag, settle,
                   cancellation and reuse; do not snapshot a chapter's color. */
                background: var(--theme-background-color, Canvas);
                z-index: -1;
            }
            .mnb-slide-paper, .mnb-slide-lift, .mnb-slide-shade {
                position: absolute;
                inset: calc(-1 * var(--reader-page-bleed-top, 0px)) 0 calc(-1 * var(--reader-page-bleed-bottom, 0px));
                pointer-events: none;
                border-radius: inherit;
            }
            :host([page-turn="slide"]) #top:not(.mnb-slide-sheet) > .mnb-slide-paper {
                /* The expanded paper is also the live margin hit surface.
                   Preview copies stay inert and shades never intercept input. */
                pointer-events: auto;
            }
            #top.mnb-slide-sheet { position: absolute; inset: 0; pointer-events: none; }
            .mnb-slide-chapter-spinner {
                position: absolute;
                inset: calc(-1 * var(--reader-page-bleed-top, 0px)) 0 calc(-1 * var(--reader-page-bleed-bottom, 0px));
                display: flex;
                align-items: center;
                justify-content: center;
                pointer-events: none;
                z-index: 1;
            }
            .mnb-slide-ispinner {
                position: relative;
                width: 20px;
                height: 20px;
                contain: strict;
            }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade {
                position: absolute;
                top: 6.5px;
                left: 8.5px;
                width: 2.5px;
                height: 6.5px;
                background-color: #8e8e93;
                border-radius: 1.25px;
                animation-name: mnbSlideSpinnerBlade;
                animation-duration: 1s;
                animation-timing-function: linear;
                animation-iteration-count: infinite;
                animation-fill-mode: forwards;
            }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(1) { transform: rotate(45deg) translateY(-6.5px); animation-delay: -1.625s; }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(2) { transform: rotate(90deg) translateY(-6.5px); animation-delay: -1.5s; }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(3) { transform: rotate(135deg) translateY(-6.5px); animation-delay: -1.375s; }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(4) { transform: rotate(180deg) translateY(-6.5px); animation-delay: -1.25s; }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(5) { transform: rotate(225deg) translateY(-6.5px); animation-delay: -1.125s; }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(6) { transform: rotate(270deg) translateY(-6.5px); animation-delay: -1s; }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(7) { transform: rotate(315deg) translateY(-6.5px); animation-delay: -0.875s; }
            .mnb-slide-ispinner .mnb-slide-ispinner-blade:nth-child(8) { transform: rotate(360deg) translateY(-6.5px); animation-delay: -0.75s; }
            @keyframes mnbSlideSpinnerBlade {
                0% { opacity: 0.85; }
                50% { opacity: 0.25; }
                100% { opacity: 0; }
            }
            .mnb-slide-lift {
                background: white;
                z-index: 4;
            }
            .mnb-slide-shade {
                background: black;
                z-index: 5;
            }
            .mnb-slide-edge-shadow {
                position: absolute;
                top: calc(-1 * var(--reader-page-bleed-top, 0px));
                bottom: calc(-1 * var(--reader-page-bleed-bottom, 0px));
                left: 0;
                width: 20px;
                pointer-events: none;
                z-index: 3;
                will-change: transform, opacity;
                background: linear-gradient(to right, rgba(0, 0, 0, 0.16), rgba(0, 0, 0, 0.05) 45%, transparent);
            }
            .mnb-slide-edge-shadow[data-side="left"] {
                background: linear-gradient(to left, rgba(0, 0, 0, 0.16), rgba(0, 0, 0, 0.05) 45%, transparent);
            }
            .mnb-slide-edge-shadow[data-near-black="true"] {
                background: linear-gradient(to right, rgba(255, 255, 255, 0.045) 0, rgba(255, 255, 255, 0.045) 1px, transparent 1px);
            }
            .mnb-slide-edge-shadow[data-side="left"][data-near-black="true"] {
                background: linear-gradient(to left, rgba(255, 255, 255, 0.045) 0, rgba(255, 255, 255, 0.045) 1px, transparent 1px);
            }
            #top.reader-loading {
                pointer-events: none;
            }
            /* #background {
                grid-column: 1 / -1;
                grid-row: 1 / -1;
            } */
            #container {
                grid-column: 2 / 5;
                grid-row: 2;
                position: relative;
                overflow: hidden;
            }
            :host([flow="scrolled"]) #container {
                grid-column: 1 / -1;
                grid-row: 1 / -1;
                overflow: auto;
            }
            ${verticalPaginatedCSS}
            #header {
                grid-column: 3 / 4;
                grid-row: 1;
            }
            #footer {
                grid-column: 3 / 4;
                grid-row: 3;
                align-self: end;
            }
            #header, #footer {
                display: grid;
            }
            ${headerFooterHeightCSS}
            :is(#header, #footer) > * {
                display: flex;
                align-items: center;
                min-width: 0;
            }
            :is(#header, #footer) > * > * {
                width: 100%;
                overflow: hidden;
                white-space: nowrap;
                text-overflow: ellipsis;
                text-align: center;
                font-size: .75em;
                opacity: .6;
            }        
            /* For page-turning */
            .view-fade {
                opacity: 0.45;
                /*transition: opacity 0.85s ease-out;*/
            }
            .view-faded {
                opacity: 0.45;
            }
        </style>
        <div id="top">
            <div class="mnb-slide-paper" aria-hidden="true"></div>
            <!-- <div id="background" part="filter"></div> -->
            <div id="header"></div>
            <div id="container"></div>
            <div id="footer"></div>
        </div>
        `

        this.#top = this.#root.getElementById('top')
        //        this.#background = this.#root.getElementById('background')
        this.#container = this.#root.getElementById('container')
        this.#header = this.#root.getElementById('header')
        this.#footer = this.#root.getElementById('footer')

        this.#containerScrollListener = () => {
            if (this.#destroyed || this.#snapshotPeekActive) return
            const cached = this.#pageMetricsCache
            const currentStart = cached?.scrollProp
                ? Math.abs(this.#container[cached.scrollProp] ?? NaN)
                : NaN
            const preservesProgrammaticMetrics = cached
                && Number.isFinite(cached.start)
                && Number.isFinite(currentStart)
                && Math.abs(currentStart - cached.start) < 1
            if (!preservesProgrammaticMetrics) {
                this.#cachedStart = null
                this.#invalidatePageMetricsCache()
            }
            this.dispatchEvent(new Event('scroll'))
        }

        // Continuously fire relocate during scroll
        this.#liveScrollListener = debounce(async () => {
            if (this.#destroyed || this.#snapshotPeekActive || this.bookEndcap?.visible
                || !this.#view || this.#view.isLoading) return;
            if (this.scrolled && !this.#isCacheWarmer) {
                const index = this.#index;
                let fraction = 0;
                const metrics = await this.pageMetrics();
                if (this.scrolled) {
                    fraction = metrics.viewSize > 0 ? metrics.start / metrics.viewSize : 0;
                } else if (metrics.pages > 0) {
                    const { page, pages } = metrics;
                    fraction = (page - 1) / (pages - 2);
                }
                if (this.bookEndcap?.visible) return
                // Don't include all details, just enough for the slider
                this.dispatchEvent(new CustomEvent('relocate', {
                    detail: {
                        reason: 'live-scroll',
                        maxScrollFraction: maxScrollFraction(metrics),
                        index,
                        fraction
                    }
                }));
            }
        }, 450)

        this.#settledScrollListener = debounce(async () => {
            if (this.#destroyed || this.#snapshotPeekActive || !this.#view) return
            if (this.scrolled) {
                if (this.#justAnchored) {
                    this.#justAnchored = false
                } else {
                    await this.#afterScroll('scroll')
                }
            }
        }, 450)
        this.#installContainerLifecycle()
    }
    #installContainerLifecycle() {
        if (this.#containerLifecycleInstalled || !this.#container) return
        this.#resizeObserver.observe(this.#container)
        this.#container.addEventListener('scroll', this.#containerScrollListener)
        this.#container.addEventListener('scroll', this.#liveScrollListener)
        this.#container.addEventListener('scroll', this.#settledScrollListener)
        this.#containerLifecycleInstalled = true
    }
    #releaseContainerLifecycle() {
        if (!this.#containerLifecycleInstalled || !this.#container) return
        this.#container.removeEventListener('scroll', this.#containerScrollListener)
        this.#container.removeEventListener('scroll', this.#liveScrollListener)
        this.#container.removeEventListener('scroll', this.#settledScrollListener)
        this.#liveScrollListener?.cancel?.()
        this.#settledScrollListener?.cancel?.()
        this.#resizeObserver.unobserve(this.#container)
        this.#containerLifecycleInstalled = false
    }
    #installHostInputHandlers() {
        const lifecycleGeneration = this.#lifecycleGeneration
        const opts = { passive: false }
        const own = handler => event => {
            if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
            return handler.call(this, event)
        }
        const registrations = [
            ['touchstart', own(this.#onTouchStart), opts],
            ['touchmove', own(this.#onTouchMove), opts],
            ['touchend', own(this.#onTouchEnd), undefined],
            ['load', own(event => this.#installDocumentInputHandlers(event?.detail?.doc, opts)), undefined],
            ['wheel', own(this.#onWheel), opts],
        ]
        for (const [type, listener, options] of registrations) {
            this.addEventListener(type, listener, options)
        }
        this.#hostInputRegistrations = registrations
    }
    #releaseHostInputHandlers() {
        for (const [type, listener, options] of this.#hostInputRegistrations) {
            this.removeEventListener(type, listener, options)
        }
        this.#hostInputRegistrations = []
        clearTimeout(this.#wheelCooldownTimer)
        this.#wheelCooldownTimer = null
        this.#wheelCooldown = false
        this.#clearWheelGesture()
        this.#touchState = null
        this.#skipTouchEndOpacity = false
        this.#isAdjustingSelectionHandle = false
    }

    #resetSlideAndTurnRuntime() {
        this.setPageTurnStyle('instant')
        this.#cancelSlidePreviewPrewarm()
        this.#cancelChapterLoad()
        this.endSnapshotPeek()
        this.cancelPageTurn()
        this.#pendingEndcapHandoff?.()
        if (this.#pendingNativeSlideTurns.size > 0) {
            const pending = Array.from(this.#pendingNativeSlideTurns.values())
            this.#pendingNativeSlideTurns.clear()
            for (const entry of pending) {
                try { entry.resolveFinish?.(false) } catch {}
            }
        }
        this.#postNativeSlideControl({ action: 'invalidate', reason: 'destroy', reschedule: false })
        this.#settledSlideMetrics = null
        this.#lastDisplaySettlePromise = null
    }

    // NOTE: In this foliate-js fork, currently paginator can only open a book once
    open(book, isCacheWarmer = false) {
        this.#resetSlideAndTurnRuntime()
        const previousLifecycleGeneration = this.#lifecycleGeneration
        this.#cancelLifecycleNavigation(
            previousLifecycleGeneration,
            'rendererReopened'
        )
        this.#releaseHostInputHandlers()
        this.#releaseAllDocumentInputHandlers()
        this.#destroyed = false
        this.#lifecycleGeneration += 1
        // Keep layout measurable; hide visually until first anchor is settled.
        if (isCacheWarmer) {
            this.style.display = 'none'
        } else {
            this.style.display = 'block'
            this.style.visibility = 'hidden'
        }

        this.#isCacheWarmer = isCacheWarmer
        this.#displayedView = null
        this.#displayedIndex = null
        this.#installContainerLifecycle()
        this.bookDir = book.dir
        this.sections = book.sections

        if (!this.#isCacheWarmer) {
            this.#installHostInputHandlers()
        }
    }
    #installDocumentInputHandlers(doc, opts) {
        if (!doc?.addEventListener || this.#documentInputCleanups.has(doc)) return false
        const registrations = [
            ['touchstart', this.#onTouchStart.bind(this), opts],
            ['touchmove', this.#onTouchMove.bind(this), opts],
            ['touchend', this.#onTouchEnd.bind(this), undefined],
            ['wheel', this.#onWheel.bind(this), opts],
        ]
        for (const [type, listener, options] of registrations) {
            doc.addEventListener(type, listener, options)
        }
        this.#documentInputCleanups.set(doc, () => {
            for (const [type, listener, options] of registrations) {
                doc.removeEventListener?.(type, listener, options)
            }
        })
        return true
    }
    #releaseDocumentInputHandlers(doc) {
        const cleanup = doc ? this.#documentInputCleanups.get(doc) : null
        if (!cleanup) return false
        this.#documentInputCleanups.delete(doc)
        try { cleanup() } catch (_error) {}
        return true
    }
    #releaseAllDocumentInputHandlers() {
        for (const [doc, cleanup] of this.#documentInputCleanups) {
            this.#documentInputCleanups.delete(doc)
            try { cleanup() } catch (_error) {}
        }
    }
    #isLifecycleCurrent(generation) {
        return !this.#destroyed && this.#lifecycleGeneration === generation
    }
    #cancelLifecycleNavigation(generation, reason = 'rendererDestroyed') {
        for (const registration of [...this.#lifecycleCancellationListeners]) {
            if (registration.generation !== generation) continue
            this.#lifecycleCancellationListeners.delete(registration)
            try { registration.listener(reason) } catch (_error) {}
        }
    }
    #requireLifecycleCurrent(generation) {
        if (!this.#isLifecycleCurrent(generation)) {
            throw new PaginatorDirectNavigationCancelled('rendererDestroyed')
        }
    }
    setSideNavWidth(widthPx) {
        this.#top?.style?.setProperty('--side-nav-width', typeof widthPx === 'number' ? `${widthPx}px` : widthPx);
    }
    #createView({ replacement = false } = {}) {
        if (this.#view && !replacement) return this.#view
        this.#invalidateVisibleRangeCache()
        const view = new View({
            container: this,
            onBeforeExpand: this.#onBeforeExpand.bind(this),
            onExpand: this.#onExpand.bind(this),
            isCacheWarmer: this.#isCacheWarmer,
            //            onExpand: debounce(() => this.#onExpand.bind(this), 500),
        })
        if (!replacement) this.#view = view
        this.#container.append(view.element)
        return view
    }
    #commitView(view) {
        if (!view) return
        Object.assign(view.element.style, {
            position: 'relative',
            inset: '',
            visibility: '',
            pointerEvents: '',
            zIndex: '',
        })
        this.#view = view
        if (view.layout?.typographySignature) {
            this.#lastTypographyRenderSignature = view.layout.typographySignature
        }
    }
    #rememberViewDocument(view, detail) {
        if (!view || !detail?.doc) return
        const previous = this.#viewDocumentDetails.get(view)
        if (previous?.detail?.doc && previous.detail.doc !== detail.doc) {
            this.#unloadViewDocument(view, 'paginator.view.reused')
        }
        this.#viewDocumentDetails.set(view, {
            detail,
            committed: false,
        })
    }
    #commitViewDocument(view, requireCurrent = null) {
        const state = view ? this.#viewDocumentDetails.get(view) : null
        return manabiCommitPaginatorDocumentState({
            state,
            publishCommit: () => {
                // #index advances when navigation begins, while a replacement
                // iframe is still hidden. Lookup/status consumers may only use
                // the document once this visible commit boundary is crossed.
                this.#displayedView = view
                this.#displayedIndex = state.detail.index
                this.dispatchEvent(new CustomEvent('document-committed', {
                    detail: state.detail,
                }))
            },
            requireCurrent,
            takePendingRelocation: () => {
                if (
                    this.#view !== view
                    || this.#viewDocumentDetails.get(view) !== state
                    || this.#pendingProvisionalRelocation?.view !== view
                ) {
                    return null
                }
                const { detail } = this.#pendingProvisionalRelocation
                this.#pendingProvisionalRelocation = null
                return detail
            },
            publishRelocation: detail => this.#publishRelocation(detail),
        })
    }
    #unloadViewDocument(view, reason = 'paginator.view.unload') {
        const state = view ? this.#viewDocumentDetails.get(view) : null
        if (!state) return false
        this.#viewDocumentDetails.delete(view)
        if (this.#displayedView === view) {
            this.#displayedView = null
            this.#displayedIndex = null
        }
        if (this.#pendingProvisionalRelocation?.view === view) {
            this.#pendingProvisionalRelocation = null
        }
        this.#releaseDocumentInputHandlers(state.detail?.doc)
        this.dispatchEvent(new CustomEvent('document-unload', {
            detail: {
                ...state.detail,
                committed: state.committed === true,
                reason,
            },
        }))
        return true
    }
    #publishRelocation(detail, navigationOwner = null) {
        const endcap = this.bookEndcap
        if (endcap?.visible) {
            // The hidden publication can reanchor behind the endcap. Only
            // the owning navigation's scroll can supply its destination receipt.
            if (navigationOwner?.endcap === endcap) navigationOwner.endcapRelocation = detail
            return false
        }
        const state = this.#view ? this.#viewDocumentDetails.get(this.#view) : null
        if (state && state.committed !== true) {
            this.#pendingProvisionalRelocation = {
                view: this.#view,
                detail,
            }
            return false
        }
        this.dispatchEvent(new CustomEvent('relocate', { detail }))
        return true
    }
    #discardView(view, {
        allowCurrent = false,
        replacementView = null,
        reason = 'paginator.view.discard',
    } = {}) {
        if (!view || (view === this.#view && !allowCurrent)) return false
        if (view === this.#view) this.#view = replacementView
        this.#unloadViewDocument(view, reason)
        view.destroy()
        view.element.remove()
        return true
    }
    #installStyleElementsForDocument(doc) {
        if (!doc?.head) return Promise.resolve()
        const stylesheetReady = this.#applyBookContentStylesToDocument(doc)
        if (this.#styleMap.has(doc) || this.#styles == null) return stylesheetReady
        const $styleBefore = doc.createElement('style')
        doc.head.prepend($styleBefore)
        const $style = doc.createElement('style')
        doc.head.append($style)
        this.#styleMap.set(doc, [$styleBefore, $style])
        return stylesheetReady
    }
    #applyBookContentStylesToDocument(doc, stylesPromise = this.#bookContentStylesPromise) {
        return installBookContentStyles(this.#bookContentStylesReadyMap, doc, stylesPromise)
    }
    #applyStylesToDocument(doc, styles = this.#styles) {
        const $$styles = this.#styleMap.get(doc)
        if (!$$styles) return
        const [$beforeStyle, $style] = $$styles
        if (Array.isArray(styles)) {
            const [beforeStyle, style] = styles
            $beforeStyle.textContent = beforeStyle
            $style.textContent = style
        } else {
            $style.textContent = styles ?? ''
        }
    }
    #setLoading(isLoading, reason = 'unknown') {
        if (this.#isLoading === isLoading) return
        this.#isLoading = isLoading;
        if (isLoading) {
            this.#top.classList.add('reader-loading');
        } else {
            this.#top.classList.remove('reader-loading');
        }
        if (!this.#isCacheWarmer && MANABI_ENABLE_PAGINATOR_DIAGNOSTICS) {
            manabiPaginatorReaderLoadLog('paginator.loading.state', this.#displayLifecycleDiagnostics('loading.state', {
                reason,
                isLoading,
            }))
            const token = ++this.#loadingWatchdogToken
            if (isLoading) {
                for (const delayMs of [5000, 30000]) {
                    setTimeout(() => {
                        if (token !== this.#loadingWatchdogToken || !this.#isLoading) return
                        manabiPaginatorReaderLoadLog('paginator.loading.watchdog', this.#displayLifecycleDiagnostics('loading.watchdog', {
                            reason,
                            delayMs,
                            isLoading: this.#isLoading,
                        }))
                    }, delayMs)
                }
            }
        }
    }
    #cacheNeighborPrefetch(index, promise) {
        const entry = {
            promise: null,
            fulfilled: false,
            rejected: false,
            released: false,
            dropped: false,
        }
        entry.promise = Promise.resolve(promise)
            .then(value => {
                entry.fulfilled = true
                if (entry.dropped) this.#releaseNeighborPrefetch(index, entry, false)
                return value
            })
            .catch(error => {
                entry.rejected = true
                if (this.#prefetchCache.get(index) === entry) {
                    this.#prefetchCache.delete(index)
                }
                throw error
            })
        this.#prefetchCache.set(index, entry)
        return entry
    }
    #releaseNeighborPrefetch(index, entry = this.#prefetchCache.get(index), remove = true) {
        if (!entry || entry.released) return
        if (remove && this.#prefetchCache.get(index) === entry) {
            this.#prefetchCache.delete(index)
        }
        if (!entry.fulfilled) {
            entry.dropped = true
            return
        }
        entry.released = true
        this.sections[index]?.unload?.()
    }
    #consumeNeighborPrefetch(index, entry = this.#prefetchCache.get(index)) {
        if (!entry || entry.released) return
        if (this.#prefetchCache.get(index) === entry) {
            this.#prefetchCache.delete(index)
        }
        entry.released = true
        entry.consumed = true
    }
    async #isWithinNeighborPrefetchWindow() {
        if (!this.#view || this.#isCacheWarmer) return false
        try {
            const metrics = await this.pageMetrics()
            const lastReadablePage = Math.max(1, metrics.pages - 2)
            const remainingPages = Math.max(0, lastReadablePage - metrics.page)
            return remainingPages <= MANABI_NEIGHBOR_PREFETCH_END_PAGE_THRESHOLD
        } catch (_error) {
            return false
        }
    }
    #scheduleNeighborPrefetch(reason = 'unknown', delayMs = MANABI_NEIGHBOR_PREFETCH_DELAY_MS) {
        if ((!MANABI_ENABLE_NEIGHBOR_PREFETCH && globalThis.__manabiEnableNeighborPrefetchForTest !== true) || this.#isCacheWarmer) return
        const index = this.#index
        clearTimeout(this.#prefetchTimer)
        this.#prefetchTimer = setTimeout(() => {
            void this.#refreshNeighborPrefetch(index, reason).catch(() => undefined)
        }, delayMs)
    }
    async #refreshNeighborPrefetch(index, reason = 'unknown') {
        if (this.#index !== index) return

        const nextIndex = this.#adjacentIndex(1)
        const withinPrefetchWindow = await this.#isWithinNeighborPrefetchWindow()
        const wanted = withinPrefetchWindow && nextIndex != null ? [nextIndex] : []
        const keep = new Set([index, ...wanted].filter(i => this.#prefetchCache.has(i)))
        for (const [i, entry] of this.#prefetchCache) {
            if (!keep.has(i)) this.#releaseNeighborPrefetch(i, entry)
        }

        wanted.forEach(i => {
            if (
                i >= 0 &&
                i < this.sections.length &&
                this.sections[i].linear !== 'no'
            ) {
                const entry = this.#prefetchCache.get(i)
                    ?? this.#cacheNeighborPrefetch(i, this.sections[i].load())
                void entry.promise.catch(() => undefined)
            }
        })
    }
    async #waitForNeighborPrefetch(index) {
        const entry = this.#prefetchCache.get(index)
        if (!entry?.promise) return null
        try {
            await entry.promise
        } catch (_error) {
            return null
        }
        return entry.fulfilled ? entry : null
    }
    async #loadOwnedSectionReference(section, navigationOwner = null, signal = null) {
        let ownsReference = false
        const release = () => {
            if (!ownsReference) return false
            ownsReference = false
            section.unload?.()
            return true
        }
        const cleanupLateValue = src => {
            if (src) section.unload?.()
        }
        const src = await this.#waitForNavigationBoundary(
            navigationOwner,
            () => signal?.aborted ? null : section.load(),
            { cleanupLateValue }
        )
        ownsReference = Boolean(src)
        return {
            src,
            release,
            transfer() {
                ownsReference = false
            },
        }
    }
    async #onBeforeExpand() {
        this.#cancelSlideInteraction()
        this.#view.cachedViewSize = null;
        this.#viewSizePromise = null;
        this.#view.cachedSizes = null;
        this.#cachedStart = null;
        this.#invalidateVisibleRangeCache()
    }
    async #onExpand(expandedMetrics = null) {
        this.#view.cachedViewSize = null;
        this.#viewSizePromise = null;
        this.#view.cachedSizes = null;
        this.#cachedStart = null;
        this.#invalidateVisibleRangeCache()
        await this.#rememberExpandedPageMetrics(expandedMetrics)
        if (!this.#suspendOnExpandAnchor) {
            await this.#scrollToAnchor(this.#anchor)
        }

        if (!this.#isLoading || this.#suspendOnExpandAnchor) {
            return
        }
        this.#setLoading(false, 'expand.onExpand')
    }
    async #awaitDirection() {
        if (this.#vertical === null) await this.#directionReady;
    }
    #invalidateVisibleRangeCache() {
        this.#visibleRangeCache = null
        this.#visibleRangeInFlight = null
        this.#visibleRangeCacheVersion += 1
        this.#invalidatePageMetricsCache()
    }
    #invalidatePageMetricsCache() {
        this.#pageMetricsCache = null
        this.#settledSlideMetrics = null
    }
    #metricsWithStart(metrics, start) {
        if (!metrics || !Number.isFinite(start)) return metrics
        const size = metrics.size
        const end = start + size
        const measuredPage = size > 0 ? Math.floor(((start + end) / 2) / size) : 0
        const page = this.#logicalPageFromMeasuredPage({
            measuredPage,
            pages: metrics.pages,
            rawPages: metrics.rawPages,
        })
        return {
            ...metrics,
            start,
            end,
            page,
        }
    }
    #rememberPageMetrics(metrics) {
        if (!metrics) return
        this.#cachedStart = metrics.start
        this.#pageMetricsCache = metrics
        this.#rememberSettledSlideMetrics(metrics)
    }
    #rememberSettledSlideMetrics(metrics) {
        if (
            this.#isCacheWarmer
            || !metrics
            || metrics.scrolled
            || !Number.isFinite(metrics.size)
            || metrics.size <= 0
            || !Number.isFinite(metrics.page)
            || !Number.isFinite(metrics.pages)
            || !this.#view?.document
        ) {
            return
        }
        this.#settledSlideMetrics = {
            index: metrics.index,
            doc: this.#view.document,
            scrolled: false,
            vertical: metrics.vertical,
            rtl: metrics.rtl,
            scrollProp: metrics.scrollProp,
            start: metrics.start,
            size: metrics.size,
            page: metrics.page,
            pages: metrics.pages,
        }
    }
    async #rememberExpandedPageMetrics(expandedMetrics) {
        if (!expandedMetrics || !Number.isFinite(expandedMetrics.size) || expandedMetrics.size <= 0) {
            return
        }
        await this.#awaitDirection()
        const sideProp = expandedMetrics.side ?? await this.sideProp()
        const scrollProp = expandedMetrics.scrollProp ?? await this.scrollProp()
        const size = expandedMetrics.size
        const viewSize = expandedMetrics.column
            ? expandedMetrics.expandedSize + size * 2
            : expandedMetrics.expandedSize
        const rawPages = size > 0 ? Math.round(viewSize / size) : 0
        const pages = this.#normalizePages(rawPages)
        const start = Number.isFinite(expandedMetrics.scrollStart)
            ? expandedMetrics.scrollStart
            : Math.abs(this.#container?.[scrollProp] ?? 0)
        const end = start + size
        const measuredPage = size > 0 ? Math.floor(((start + end) / 2) / size) : 0
        const page = this.#logicalPageFromMeasuredPage({ measuredPage, pages, rawPages })
        this.#rememberPageMetrics({
            index: this.#index,
            scrolled: this.scrolled,
            vertical: this.#vertical,
            rtl: this.#rtl,
            sideProp,
            scrollProp,
            size,
            viewSize,
            start,
            end,
            page,
            pages,
            rawPages,
            source: 'expand',
            inlineProgression: expandedMetrics.inlineProgression === true,
        })
        if (!this.#isCacheWarmer && manabiPaginatorVerbosePageTurns()) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.expand.metrics', this.#layoutMetricDiagnostics(this.#pageMetricsCache, {
                reason: 'expand',
                contentRectWidth: expandedMetrics.contentRectWidth,
                contentRectHeight: expandedMetrics.contentRectHeight,
                contentSize: expandedMetrics.contentSize,
                pageCount: expandedMetrics.pageCount,
                expandedSize: expandedMetrics.expandedSize,
                normalizedPages: pages,
            }))
        }
    }
    #layoutMetricDiagnostics(metrics = null, extra = {}) {
        const container = this.#container
        const viewElement = this.#view?.element ?? null
        const doc = this.#view?.document ?? this.document ?? null
        const documentElement = doc?.documentElement ?? null
        const body = doc?.body ?? null
        const expanded = this.#view?.expandedMetrics ?? null
        const includeLiveLayoutMetrics =
            globalThis.__manabiPaginatorVerboseLayoutMetrics === true
            || globalThis.__manabiTimelineTraceAll === true
        const size = metrics?.size ?? expanded?.size ?? this._size ?? null
        const viewSize = metrics?.viewSize ?? (
            expanded
                ? (expanded.column ? expanded.expandedSize + expanded.size * 2 : expanded.expandedSize)
                : null
        )
        const rawPages = Number.isFinite(size) && size > 0 && Number.isFinite(viewSize)
            ? Math.round(viewSize / size)
            : null
        return {
            ...extra,
            index: this.#index,
            cacheWarmer: this.#isCacheWarmer,
            scrolled: this.scrolled,
            column: this._column,
            vertical: this.#vertical,
            rtl: this.#rtl,
            sideProp: metrics?.sideProp ?? null,
            scrollProp: metrics?.scrollProp ?? null,
            metricsSource: metrics?.metricsSource ?? metrics?.source ?? null,
            page: metrics?.page ?? null,
            pages: metrics?.pages ?? null,
            rawPages,
            size,
            viewSize,
            start: metrics?.start ?? null,
            end: metrics?.end ?? null,
            expandedColumn: expanded?.column ?? null,
            expandedSide: expanded?.side ?? null,
            expandedInlineProgression: expanded?.inlineProgression ?? null,
            inlineProgression: metrics?.inlineProgression ?? expanded?.inlineProgression ?? null,
            expandedContentSize: expanded?.contentSize ?? null,
            expandedSize: expanded?.expandedSize ?? null,
            expandedPageCount: expanded?.pageCount ?? null,
            ...(includeLiveLayoutMetrics ? {
                containerClientWidth: container?.clientWidth ?? null,
                containerClientHeight: container?.clientHeight ?? null,
                containerScrollWidth: container?.scrollWidth ?? null,
                containerScrollHeight: container?.scrollHeight ?? null,
                viewClientWidth: viewElement?.clientWidth ?? null,
                viewClientHeight: viewElement?.clientHeight ?? null,
                docClientWidth: documentElement?.clientWidth ?? null,
                docClientHeight: documentElement?.clientHeight ?? null,
                docScrollWidth: documentElement?.scrollWidth ?? null,
                docScrollHeight: documentElement?.scrollHeight ?? null,
                bodyClientWidth: body?.clientWidth ?? null,
                bodyClientHeight: body?.clientHeight ?? null,
                bodyScrollWidth: body?.scrollWidth ?? null,
                bodyScrollHeight: body?.scrollHeight ?? null,
                bodyTextLength: body?.textContent?.trim?.().length ?? null,
            } : null),
        }
    }
    #readerLoadDocumentSubpath(doc = this.#view?.document ?? null) {
        return manabiReaderLoadSubpathFromURL(doc?.location?.href)
    }
    #displayLifecycleDiagnostics(phase, extra = {}) {
        if (
            globalThis.__manabiReaderLoadVerbose !== true
            && globalThis.__manabiTimelineTraceAll !== true
            && globalThis.__manabiPaginatorVerbosePageTurns !== true
        ) {
            return {
                ...extra,
                phase,
                index: this.#index,
                page: this.#pageMetricsCache?.page ?? null,
                pages: this.#pageMetricsCache?.pages ?? null,
                locked: this.#locked,
                pendingPageTurnDirection: this.#pendingPageTurnDirection,
            };
        }
        const doc = this.#view?.document ?? null
        const body = doc?.body ?? null
        const metrics = this.#pageMetricsCache
        const viewElement = this.#view?.element ?? null
        const mediaCount = body?.querySelectorAll?.('img, svg, image, picture, video, object, canvas')?.length ?? null
        return {
            ...extra,
            phase,
            index: this.#index,
            sectionHref: this.sections?.[this.#index]?.href ?? this.sections?.[this.#index]?.id ?? null,
            documentSubpath: this.#readerLoadDocumentSubpath(doc),
            docReadyState: doc?.readyState ?? null,
            bodyClass: body?.className ?? null,
            bodyTextLength: body?.textContent?.trim?.().length ?? null,
            mediaCount,
            page: metrics?.page ?? null,
            pages: metrics?.pages ?? null,
            start: metrics ? manabiRound(metrics.start, 1) : null,
            pageSize: metrics ? manabiRound(metrics.size, 1) : null,
            viewSize: metrics ? manabiRound(metrics.viewSize, 1) : null,
            metricsSource: metrics?.metricsSource ?? metrics?.source ?? null,
            hasView: !!this.#view,
            viewConnected: viewElement?.isConnected ?? null,
            viewDisplay: viewElement ? getComputedStyle(viewElement).display : null,
            viewVisibility: viewElement ? getComputedStyle(viewElement).visibility : null,
            containerChildCount: this.#container?.children?.length ?? null,
            containerScrollLeft: this.#container ? manabiRound(this.#container.scrollLeft, 1) : null,
            containerScrollTop: this.#container ? manabiRound(this.#container.scrollTop, 1) : null,
            paginatorLoading: this.#isLoading,
            topReaderLoading: this.#top?.classList?.contains?.('reader-loading') === true,
            locked: this.#locked,
            pendingPageTurnDirection: this.#pendingPageTurnDirection,
            pendingPageTurnStep: this.#pendingPageTurnStep,
            inputSource: globalThis.__manabiNavigationIntent?.source ?? null,
        }
    }
    #mediaVisualDiagnostics(metrics = null, extra = {}) {
        if (
            globalThis.__manabiMediaVisualDiagnosticsEnabled !== true
            && globalThis.__manabiReaderLoadVerbose !== true
            && !manabiPaginatorVerbosePageTurns()
        ) {
            return null
        }
        const doc = this.#view?.document ?? null
        const win = doc?.defaultView ?? null
        const body = doc?.body ?? null
        if (!doc || !win || !body) return null

        const mediaElements = Array.from(doc.querySelectorAll('img, svg, image, picture, video, object, canvas'))
        const bodyClass = body.className ?? ''
        const documentURL = String(doc.location?.href ?? '')
        const documentSubpath = this.#readerLoadDocumentSubpath(doc)
        const hasImageBody =
            body.classList?.contains?.('p-image') === true
            || body.classList?.contains?.('p-cover') === true
            || body.classList?.contains?.('reader-is-single-media-element-without-text') === true
        if (!mediaElements.length && !hasImageBody) return null

        const viewportWidth = Number(win.innerWidth) || doc.documentElement?.clientWidth || body.clientWidth || null
        const viewportHeight = Number(win.innerHeight) || doc.documentElement?.clientHeight || body.clientHeight || null
        const viewStyle = this.#view?.element ? getComputedStyle(this.#view.element) : null
        let visibleMediaCount = 0
        let loadedImageCount = 0
        let incompleteImageCount = 0
        let zeroRectMediaCount = 0
        let hiddenMediaCount = 0
        let firstMedia = null
        let firstVisibleMedia = null

        for (const element of mediaElements) {
            const rect = element.getBoundingClientRect?.()
            const width = rect ? Math.max(0, rect.width) : 0
            const height = rect ? Math.max(0, rect.height) : 0
            if (width < 0.5 || height < 0.5) zeroRectMediaCount += 1
            const tag = element.tagName?.toLowerCase?.() ?? 'unknown'
            const isImage = tag === 'img' || tag === 'image'
            if (isImage) {
                if (element.complete === true && ((element.naturalWidth ?? 0) > 0 || tag === 'image')) loadedImageCount += 1
                else incompleteImageCount += 1
            }
            const displayStyle = win.getComputedStyle?.(element) ?? null
            if (
                displayStyle?.display === 'none'
                || displayStyle?.visibility === 'hidden'
                || Number(displayStyle?.opacity ?? 1) === 0
            ) {
                hiddenMediaCount += 1
            }
            const intersectionLeft = rect && viewportWidth != null ? Math.max(rect.left, 0) : null
            const intersectionTop = rect && viewportHeight != null ? Math.max(rect.top, 0) : null
            const intersectionRight = rect && viewportWidth != null ? Math.min(rect.right, viewportWidth) : null
            const intersectionBottom = rect && viewportHeight != null ? Math.min(rect.bottom, viewportHeight) : null
            const intersectionWidth = intersectionLeft != null && intersectionRight != null
                ? Math.max(0, intersectionRight - intersectionLeft)
                : null
            const intersectionHeight = intersectionTop != null && intersectionBottom != null
                ? Math.max(0, intersectionBottom - intersectionTop)
                : null
            const intersectsViewport =
                rect
                && viewportWidth != null
                && viewportHeight != null
                && intersectionWidth > 0
                && intersectionHeight > 0
                && displayStyle?.display !== 'none'
                && displayStyle?.visibility !== 'hidden'
                && Number(displayStyle?.opacity ?? 1) !== 0
            if (intersectsViewport) visibleMediaCount += 1
            const clipEdges = rect && viewportWidth != null && viewportHeight != null
                ? [
                    rect.left < 0 ? 'left' : null,
                    rect.top < 0 ? 'top' : null,
                    rect.right > viewportWidth ? 'right' : null,
                    rect.bottom > viewportHeight ? 'bottom' : null,
                ].filter(Boolean).join(',')
                : null
            const sample = {
                tag,
                complete: isImage ? element.complete === true : null,
                naturalWidth: isImage ? (element.naturalWidth ?? null) : null,
                naturalHeight: isImage ? (element.naturalHeight ?? null) : null,
                currentSrcLength: typeof element.currentSrc === 'string' ? element.currentSrc.length : null,
                srcLength: typeof element.src === 'string' ? element.src.length : null,
                left: rect ? manabiRound(rect.left, 1) : null,
                top: rect ? manabiRound(rect.top, 1) : null,
                right: rect ? manabiRound(rect.right, 1) : null,
                bottom: rect ? manabiRound(rect.bottom, 1) : null,
                width: manabiRound(width, 1),
                height: manabiRound(height, 1),
                intersectsViewport,
                intersectionWidth: intersectionWidth == null ? null : manabiRound(intersectionWidth, 1),
                intersectionHeight: intersectionHeight == null ? null : manabiRound(intersectionHeight, 1),
                clipEdges,
                display: displayStyle?.display ?? null,
                visibility: displayStyle?.visibility ?? null,
                opacity: displayStyle?.opacity ?? null,
                objectFit: displayStyle?.objectFit ?? null,
                position: displayStyle?.position ?? null,
                writingMode: displayStyle?.writingMode ?? null,
                transform: displayStyle?.transform && displayStyle.transform !== 'none'
                    ? displayStyle.transform.slice(0, 96)
                    : null,
                maxInlineSize: displayStyle?.maxInlineSize ?? null,
                maxBlockSize: displayStyle?.maxBlockSize ?? null,
                parentClass: element.parentElement?.className ? String(element.parentElement.className).slice(0, 96) : null,
            }
            if (!firstMedia) firstMedia = sample
            if (intersectsViewport && !firstVisibleMedia) firstVisibleMedia = sample
        }

        const first = firstMedia ?? {}
        const firstVisible = firstVisibleMedia ?? {}
        const hasSuspiciousMediaState =
            mediaElements.length > 0
            && (visibleMediaCount === 0 || zeroRectMediaCount > 0 || incompleteImageCount > 0 || hiddenMediaCount > 0)
        const sectionHref = this.sections?.[this.#index]?.href ?? this.sections?.[this.#index]?.id ?? null
        const staleSnapshotPreviousIndex = extra?.staleDocumentSnapshot === true && Number.isInteger(extra?.previousIndex)
            ? extra.previousIndex
            : null
        const documentMatchSectionHref = staleSnapshotPreviousIndex == null
            ? sectionHref
            : (this.sections?.[staleSnapshotPreviousIndex]?.href ?? this.sections?.[staleSnapshotPreviousIndex]?.id ?? null)
        return {
            ...extra,
            index: this.#index,
            sectionHref,
            documentURLLength: documentURL.length,
            documentSubpath,
            documentMatchesSection: documentSubpath == null
                ? null
                : manabiReaderLoadPathsMatch(documentSubpath, documentMatchSectionHref),
            documentMatchSectionHref,
            page: metrics?.page ?? null,
            pages: metrics?.pages ?? null,
            start: metrics ? manabiRound(metrics.start, 1) : null,
            pageSize: metrics ? manabiRound(metrics.size, 1) : null,
            viewSize: metrics ? manabiRound(metrics.viewSize, 1) : null,
            metricsSource: metrics?.metricsSource ?? metrics?.source ?? null,
            bodyClass,
            hasImageBody,
            mediaCount: mediaElements.length,
            visibleMediaCount,
            loadedImageCount,
            incompleteImageCount,
            zeroRectMediaCount,
            hiddenMediaCount,
            suspiciousMediaState: hasSuspiciousMediaState,
            viewportWidth: viewportWidth == null ? null : manabiRound(viewportWidth, 1),
            viewportHeight: viewportHeight == null ? null : manabiRound(viewportHeight, 1),
            docClientWidth: doc.documentElement?.clientWidth ?? null,
            docClientHeight: doc.documentElement?.clientHeight ?? null,
            docScrollWidth: doc.documentElement?.scrollWidth ?? null,
            docScrollHeight: doc.documentElement?.scrollHeight ?? null,
            bodyClientWidth: body.clientWidth ?? null,
            bodyClientHeight: body.clientHeight ?? null,
            bodyScrollWidth: body.scrollWidth ?? null,
            bodyScrollHeight: body.scrollHeight ?? null,
            containerScrollLeft: this.#container ? manabiRound(this.#container.scrollLeft, 1) : null,
            containerScrollTop: this.#container ? manabiRound(this.#container.scrollTop, 1) : null,
            viewConnected: this.#view?.element?.isConnected ?? null,
            viewDisplay: viewStyle?.display ?? null,
            viewVisibility: viewStyle?.visibility ?? null,
            viewOpacity: viewStyle?.opacity ?? null,
            containerChildCount: this.#container?.children?.length ?? null,
            containerClass: this.#container?.className ?? null,
            isLoading: this.#isLoading,
            locked: this.#locked,
            pendingPageTurnDirection: this.#pendingPageTurnDirection,
            inputSource: globalThis.__manabiNavigationIntent?.source ?? null,
            firstTag: first.tag ?? null,
            firstComplete: first.complete ?? null,
            firstNaturalWidth: first.naturalWidth ?? null,
            firstNaturalHeight: first.naturalHeight ?? null,
            firstCurrentSrcLength: first.currentSrcLength ?? null,
            firstSrcLength: first.srcLength ?? null,
            firstLeft: first.left ?? null,
            firstTop: first.top ?? null,
            firstRight: first.right ?? null,
            firstBottom: first.bottom ?? null,
            firstWidth: first.width ?? null,
            firstHeight: first.height ?? null,
            firstIntersectsViewport: first.intersectsViewport ?? null,
            firstIntersectionWidth: first.intersectionWidth ?? null,
            firstIntersectionHeight: first.intersectionHeight ?? null,
            firstClipEdges: first.clipEdges ?? null,
            firstDisplay: first.display ?? null,
            firstVisibility: first.visibility ?? null,
            firstOpacity: first.opacity ?? null,
            firstObjectFit: first.objectFit ?? null,
            firstPosition: first.position ?? null,
            firstWritingMode: first.writingMode ?? null,
            firstTransform: first.transform ?? null,
            firstMaxInlineSize: first.maxInlineSize ?? null,
            firstMaxBlockSize: first.maxBlockSize ?? null,
            firstParentClass: first.parentClass ?? null,
            firstVisibleTag: firstVisible.tag ?? null,
            firstVisibleLeft: firstVisible.left ?? null,
            firstVisibleTop: firstVisible.top ?? null,
            firstVisibleWidth: firstVisible.width ?? null,
            firstVisibleHeight: firstVisible.height ?? null,
        }
    }
    #mediaVisualSignature(snapshot = null) {
        if (!snapshot) return null
        return [
            snapshot.index,
            snapshot.documentSubpath,
            snapshot.page,
            snapshot.pages,
            snapshot.start,
            snapshot.visibleMediaCount,
            snapshot.loadedImageCount,
            snapshot.incompleteImageCount,
            snapshot.zeroRectMediaCount,
            snapshot.hiddenMediaCount,
            snapshot.firstComplete,
            snapshot.firstLeft,
            snapshot.firstTop,
            snapshot.firstWidth,
            snapshot.firstHeight,
            snapshot.firstIntersectsViewport,
            snapshot.firstClipEdges,
            snapshot.bodyClass,
            snapshot.containerScrollLeft,
            snapshot.containerScrollTop,
            snapshot.isLoading,
            snapshot.locked,
        ].join('|')
    }
    #mediaVisualChangedFields(before = null, after = null) {
        if (!before || !after) return null
        const fields = [
            'index',
            'documentSubpath',
            'page',
            'pages',
            'start',
            'visibleMediaCount',
            'loadedImageCount',
            'incompleteImageCount',
            'zeroRectMediaCount',
            'hiddenMediaCount',
            'firstComplete',
            'firstLeft',
            'firstTop',
            'firstWidth',
            'firstHeight',
            'firstIntersectsViewport',
            'firstClipEdges',
            'bodyClass',
            'containerScrollLeft',
            'containerScrollTop',
            'isLoading',
            'locked',
        ]
        const changed = fields.filter(field => before[field] !== after[field])
        return changed.length ? changed.slice(0, 12).join(',') : null
    }
    #scheduleMediaVisualFollowUp(initialSnapshot = null, {
        reason = null,
        phase = null,
        crossedSection = false,
        displayBoundary = false,
    } = {}) {
        if (!this.#shouldLogMediaVisualDiagnostics(initialSnapshot, { crossedSection, displayBoundary })) return
        const token = ++this.#mediaVisualDiagnosticsToken
        const initialSignature = this.#mediaVisualSignature(initialSnapshot)
        const delays = [50, 250, 1000]
        for (const delayMs of delays) {
            setTimeout(async () => {
                if (token !== this.#mediaVisualDiagnosticsToken && delayMs > 50) return
                const snapshot = this.#mediaVisualDiagnostics(this.#pageMetricsCache, {
                    phase: phase ? `${phase}.followUp` : 'followUp',
                    reason,
                    delayMs,
                })
                if (!snapshot) return
                const signature = this.#mediaVisualSignature(snapshot)
                const changed = signature !== initialSignature
                if (!changed && !snapshot.suspiciousMediaState && delayMs < 1000 && !manabiPaginatorVerbosePageTurns()) return
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.mediaVisual.followUp', {
                    ...snapshot,
                    changed,
                    changedFields: this.#mediaVisualChangedFields(initialSnapshot, snapshot),
                })
            }, delayMs)
        }
    }
    #installMediaVisualEventDiagnostics(reason = null) {
        if (
            globalThis.__manabiMediaVisualDiagnosticsEnabled !== true
            && globalThis.__manabiReaderLoadVerbose !== true
            && !manabiPaginatorVerbosePageTurns()
        ) {
            return
        }
        const doc = this.#view?.document ?? null
        if (!doc || this.#isCacheWarmer) return
        const mediaElements = Array.from(doc.querySelectorAll('img, video')).slice(0, 6)
        if (!mediaElements.length) return
        for (const [mediaIndex, element] of mediaElements.entries()) {
            if (element.dataset?.manabiMediaVisualDiagnostics === '1') continue
            if (element.dataset) element.dataset.manabiMediaVisualDiagnostics = '1'
            const logEvent = eventType => {
                const metrics = this.#pageMetricsCache
                const snapshot = this.#mediaVisualDiagnostics(metrics, {
                    phase: 'mediaEvent',
                    reason,
                    mediaIndex,
                    eventType,
                })
                if (this.#shouldLogMediaVisualDiagnostics(snapshot, { displayBoundary: true })) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.mediaVisual.event', snapshot)
                }
            }
            element.addEventListener?.('load', () => logEvent('load'), { once: true })
            element.addEventListener?.('error', () => logEvent('error'), { once: true })
            element.addEventListener?.('loadedmetadata', () => logEvent('loadedmetadata'), { once: true })
            element.addEventListener?.('loadeddata', () => logEvent('loadeddata'), { once: true })
            if (element.tagName?.toLowerCase?.() === 'img' && element.complete === true) {
                queueMicrotask(() => logEvent('alreadyComplete'))
            }
        }
    }
    #shouldLogMediaVisualDiagnostics(snapshot = null, { crossedSection = false, displayBoundary = false } = {}) {
        if (!snapshot || this.#isCacheWarmer) return false
        if (manabiPaginatorVerbosePageTurns()) return true
        return !!(
            snapshot.suspiciousMediaState
            || (snapshot.hasImageBody && (crossedSection || displayBoundary))
            || (snapshot.mediaCount > 0 && crossedSection)
        )
    }
    async #visibleRangeCacheKey() {
        await this.#awaitDirection()
        const doc = this.#view?.document ?? null
        const container = this.#container
        if (!doc || !container) return null
        const scrollProp = await this.scrollProp()
        const scrollOffset = Math.round(container[scrollProp] || 0)
        return {
            doc,
            key: [
                this.#index,
                this.scrolled ? 'scrolled' : 'paginated',
                this.#vertical ? 'vertical' : 'horizontal',
                this.#rtl ? 'rtl' : 'ltr',
                scrollProp,
                scrollOffset,
                Math.round(container.clientWidth || 0),
                Math.round(container.clientHeight || 0),
                Math.round(container.scrollWidth || 0),
                Math.round(container.scrollHeight || 0),
            ].join('|')
        }
    }
    #cloneRange(range) {
        try {
            return range?.cloneRange?.() ?? range
        } catch {
            return range
        }
    }
    #expandedVisibleSentinelIDs(elements, visibleIDSet) {
        const visibleIndexes = elements
            .map((element, index) => visibleIDSet.has(element.id) ? index : -1)
            .filter(index => index >= 0)
        let expandedSentinelIDs = Array.from(visibleIDSet)
        if (visibleIndexes.length > 0) {
            const firstIndex = Math.min(...visibleIndexes)
            const lastIndex = Math.max(...visibleIndexes)
            const expandedStart = Math.max(0, firstIndex - 1)
            const expandedEnd = Math.min(elements.length - 1, lastIndex + 1)
            expandedSentinelIDs = elements
                .slice(expandedStart, expandedEnd + 1)
                .map(element => element.id)
                .filter(Boolean)
        }
        return expandedSentinelIDs
    }
    #geometryVisibleSentinelIDs() {
        const doc = this.#view?.document
        const body = doc?.body
        const container = this.#container
        const diagnostics = {
            totalSentinelCount: 0,
            measuredSentinelCount: 0,
            zeroAreaSentinelCount: 0,
            visibleSentinelCount: 0,
        }
        this.#lastGeometryVisibleSentinelDiagnostics = diagnostics
        if (!body || !container) return []
        const containerRect = typeof container.getBoundingClientRect === 'function'
            ? container.getBoundingClientRect()
            : null
        const frameElement = doc.defaultView?.frameElement ?? null
        const iframeRect = frameElement && typeof frameElement.getBoundingClientRect === 'function'
            ? frameElement.getBoundingClientRect()
            : null
        if (!containerRect || !iframeRect) return []
        const elements = Array.from(body.getElementsByTagName('reader-sentinel'))
        diagnostics.totalSentinelCount = elements.length
        if (elements.length === 0) return []
        const visibleIDSet = new Set()
        for (const element of elements) {
            const rect = element.getBoundingClientRect?.()
            if (!rect) continue
            diagnostics.measuredSentinelCount += 1
            if (rect.width <= 0 || rect.height <= 0) {
                diagnostics.zeroAreaSentinelCount += 1
            }
            const left = Number.isFinite(rect.left) ? rect.left : 0
            const right = Number.isFinite(rect.right) ? rect.right : left
            const top = Number.isFinite(rect.top) ? rect.top : 0
            const bottom = Number.isFinite(rect.bottom) ? rect.bottom : top
            const epsilon = 0.5
            const translated = {
                left: iframeRect.left + Math.min(left, right) - epsilon,
                right: iframeRect.left + Math.max(left, right) + epsilon,
                top: iframeRect.top + Math.min(top, bottom) - epsilon,
                bottom: iframeRect.top + Math.max(top, bottom) + epsilon,
            }
            if (
                translated.right > containerRect.left
                && translated.left < containerRect.right
                && translated.bottom > containerRect.top
                && translated.top < containerRect.bottom
            ) {
                visibleIDSet.add(element.id)
            }
        }
        const expandedIDs = this.#expandedVisibleSentinelIDs(elements, visibleIDSet)
        diagnostics.visibleSentinelCount = expandedIDs.length
        return expandedIDs
    }
    #rangeForVisibleSentinelIDs(visibleSentinelIDs) {
        const doc = this.#view?.document
        const range = doc?.createRange?.()
        if (!doc || !range) return null
        if (!Array.isArray(visibleSentinelIDs) || visibleSentinelIDs.length === 0) {
            range.selectNodeContents(doc.body);
            range.collapse(true);
            return range
        }

        const isValid = node => {
            return (node &&
                (node.nodeType === Node.TEXT_NODE ||
                    (node.nodeType === Node.ELEMENT_NODE &&
                        node.tagName !== 'reader-sentinel')))
        }

        let firstSentinel = null;
        let lastSentinel = null;
        if (typeof doc.getElementById === 'function') {
            for (let i = 0; i < visibleSentinelIDs.length; i += 1) {
                const candidate = doc.getElementById(visibleSentinelIDs[i]);
                if (candidate) {
                    firstSentinel = candidate;
                    break;
                }
            }
            for (let i = visibleSentinelIDs.length - 1; i >= 0; i -= 1) {
                const candidate = doc.getElementById(visibleSentinelIDs[i]);
                if (candidate) {
                    lastSentinel = candidate;
                    break;
                }
            }
        } else {
            const visibleSentinels = doc.querySelectorAll(
                visibleSentinelIDs
                    .map(id => `#${CSS.escape(id)}`)
                    .join(',')
            );
            firstSentinel = visibleSentinels[0] ?? null;
            lastSentinel = visibleSentinels[visibleSentinels.length - 1] ?? null;
        }

        const findNext = el => {
            let node = el?.nextSibling;
            while (node && !isValid(node)) node = node.nextSibling;
            return node;
        };

        const findPrev = el => {
            let node = el?.previousSibling;
            while (node && !isValid(node)) node = node.previousSibling;
            return node;
        };

        const startNode = firstSentinel ? findNext(firstSentinel) : null;
        const endNode = lastSentinel ? findPrev(lastSentinel) : null;

        if (startNode && endNode) {
            range.setStartBefore(startNode);
            range.setEndAfter(endNode);
        } else {
            range.selectNodeContents(doc.body);
            range.collapse(true);
        }
        return range;
    }
    async #getSentinelVisibilities() {
        //        console.log("trackSentinelVisibilities...")
        await new Promise(r => requestAnimationFrame(r));
        if (this.#destroyed) return []

        const initialBody = this.#view?.document?.body
        if (!initialBody) return []
        const initialElements = initialBody.getElementsByTagName('reader-sentinel')
        if (!initialElements || initialElements.length === 0) return []

        let sentinelVisibilityObserver

        return new Promise(resolve => {
            let settled = false
            const pendingEntry = {
                settle: (ids) => {
                    if (settled) return
                    settled = true
                    this.#pendingSentinelObservations.delete(pendingEntry)
                    sentinelVisibilityObserver?.disconnect()
                    resolve(ids)
                },
            }
            this.#pendingSentinelObservations.add(pendingEntry)
            sentinelVisibilityObserver = new IntersectionObserver(entries => {
                if (settled) return
                const visibleSentinelIDs = []

                for (const entry of entries) {
                    if (entry.intersectionRatio > 0.5) {
                        visibleSentinelIDs.push(entry.target.id)
                    }
                }

                sentinelVisibilityObserver.disconnect()

                const currentBody = this.#view?.document?.body
                if (this.#destroyed || !currentBody || currentBody !== initialBody) {
                    pendingEntry.settle([])
                    return
                }
                const elements = Array.from(currentBody.getElementsByTagName('reader-sentinel'))
                let visibleIDSet = new Set(visibleSentinelIDs)
                let visibleSource = 'observer'
                if (visibleIDSet.size === 0) {
                    const containerRect = this.#container && typeof this.#container.getBoundingClientRect === 'function'
                        ? this.#container.getBoundingClientRect()
                        : null
                    const frameElement = this.#view?.document?.defaultView?.frameElement ?? null
                    const iframeRect = frameElement && typeof frameElement.getBoundingClientRect === 'function'
                        ? frameElement.getBoundingClientRect()
                        : null
                    if (containerRect && iframeRect) {
                        for (const element of elements) {
                            const rect = element.getBoundingClientRect?.()
                            if (!rect || rect.width <= 0 || rect.height <= 0) continue
                            const translated = {
                                left: iframeRect.left + rect.left,
                                right: iframeRect.left + rect.right,
                                top: iframeRect.top + rect.top,
                                bottom: iframeRect.top + rect.bottom,
                            }
                            if (
                                translated.right > containerRect.left
                                && translated.left < containerRect.right
                                && translated.bottom > containerRect.top
                                && translated.top < containerRect.bottom
                            ) {
                                visibleIDSet.add(element.id)
                            }
                        }
                        visibleSource = 'geometry'
                    }
                }
                pendingEntry.settle(this.#expandedVisibleSentinelIDs(elements, visibleIDSet))
            }, {
                root: null,
                threshold: [0],
            });

            for (let i = 0; i < initialElements.length; i++) {
                if (settled) break
                sentinelVisibilityObserver.observe(initialElements[i])
            }
            if (this.#destroyed) {
                pendingEntry.settle([])
            }
        })
    }
    #disconnectElementVisibilityObserver() {
        for (const pendingEntry of Array.from(this.#pendingSentinelObservations)) {
            pendingEntry.settle([])
        }
        if (this.#elementVisibilityObserver) {
            this.#elementVisibilityObserver.disconnect();
            this.#elementVisibilityObserver = null;
        }
        if (this.#elementMutationObserver) {
            this.#elementMutationObserver.disconnect();
            this.#elementMutationObserver = null;
        }
    }
    #isSingleMediaElementWithoutText(view = this.#view) {
        return view?.isSingleMediaElementWithoutText() ?? false
    }
    #typographyMetrics(view = this.#view) {
        const doc = view?.document;
        const inlineBodyStyle = doc?.body?.style ?? null;
        const inlineContainerStyle = this.#container?.style ?? null;
        const cheapBodyFontSize =
            parseFloat(inlineBodyStyle?.fontSize)
            || parseFloat(inlineBodyStyle?.getPropertyValue?.('--mnb-reader-content-font-size'));
        const cheapLineHeight =
            parseFloat(inlineBodyStyle?.lineHeight)
            || parseFloat(inlineBodyStyle?.getPropertyValue?.('--mnb-reader-line-height'));
        const canUseCheapBodyMetrics = Number.isFinite(cheapBodyFontSize);
        const bodyStyle = canUseCheapBodyMetrics
            ? null
            : (doc?.body ? getComputedStyle(doc.body) : null);
        const containerStyle = canUseCheapBodyMetrics
            ? null
            : (this.#container ? getComputedStyle(this.#container) : null);
        const fontSize =
            cheapBodyFontSize
            || parseFloat(bodyStyle?.fontSize)
            || parseFloat(inlineContainerStyle?.fontSize)
            || parseFloat(containerStyle?.fontSize)
            || 20;
        const parsedLineHeight =
            cheapLineHeight
            || parseFloat(bodyStyle?.lineHeight)
            || parseFloat(inlineContainerStyle?.lineHeight)
            || parseFloat(containerStyle?.lineHeight);
        const lineHeight = Number.isFinite(parsedLineHeight)
            ? parsedLineHeight
            : fontSize * 1.5;
        const inlineCharacterAdvance = Math.max(fontSize, Math.min(lineHeight, fontSize * 1.8));
        return {
            fontSize,
            lineHeight,
            inlineCharacterAdvance,
        };
    }
    #typographyRenderSignature({
        width,
        height,
        flow = this.getAttribute('flow'),
        vertical = this.#vertical,
        rtl = this.#rtl,
        fontSize,
        lineHeight,
        inlineCharacterAdvance,
    } = {}) {
        const metrics = fontSize == null || lineHeight == null || inlineCharacterAdvance == null
            ? this.#typographyMetrics()
            : { fontSize, lineHeight, inlineCharacterAdvance };
        return [
            flow ?? '',
            vertical ? 'vertical' : 'horizontal',
            rtl ? 'rtl' : 'ltr',
            Math.round(width ?? this.#container?.clientWidth ?? 0),
            Math.round(height ?? this.#container?.clientHeight ?? 0),
            manabiRound(metrics.fontSize, 2),
            manabiRound(metrics.lineHeight, 2),
            manabiRound(metrics.inlineCharacterAdvance, 2),
        ].join('|');
    }
    // Preserve the text at the viewport's center, not the old page number.
    // A chapter can have very different page counts along the two axes.
    #reflowAnchor(metrics) {
        const doc = this.#view.document
        if (this.#anchor?.startContainer?.nodeType === Node.TEXT_NODE
            && this.#anchor.startContainer.ownerDocument === doc && this.#anchor.startContainer.isConnected) {
            return this.#anchor
        }
        if (metrics.page <= 1) return 0
        const frame = doc.defaultView.frameElement.getBoundingClientRect()
        const bounds = this.#container.getBoundingClientRect()
        const x = bounds.left + bounds.width / 2 - frame.left
        const y = bounds.top + bounds.height / 2 - frame.top
        // A hit in the gap between columns can resolve to a different page.
        // Only keep a range that actually paints on this one.
        for (const offset of [0, -0.12, 0.12]) {
            const caret = doc.caretRangeFromPoint?.(x + bounds.width * offset, y)
            const node = caret?.startContainer
            if (node?.nodeType !== Node.TEXT_NODE || !node.length) continue
            const start = Math.min(caret.startOffset, node.length - 1)
            caret.setStart(node, start)
            caret.setEnd(node, start + 1)
            const rect = caret.getBoundingClientRect()
            if (rect.width > 0 && rect.height > 0
                && rect.right + frame.left > bounds.left && rect.left + frame.left < bounds.right
                && rect.bottom + frame.top > bounds.top && rect.top + frame.top < bounds.bottom) return caret
        }
        return manabiPaginatorAnchorForLocalPage({
            localPage: metrics.page - 1, textPageCount: metrics.pages - 2,
        })
    }

    async refreshWritingDirection(isCurrent) {
        if (this.#destroyed || this.#isCacheWarmer || !this.#view) return
        const lifecycle = this.#lifecycleGeneration
        // Don't replace an in-flight chapter or take ownership of its navigation.
        while (this.navigationInFlight || this.#isLoading || this.#renderInFlightPromise) {
            await (this.#directNavigationOwner?.settled ?? this.#renderInFlightPromise
                ?? new Promise(requestAnimationFrame))
            if (!this.#isLifecycleCurrent(lifecycle) || !isCurrent()) return
        }
        if (!this.#view?.document?.body) return
        this.#cancelSlideInteraction()
        this.#locked = true
        try {
            const metrics = await this.pageMetrics()
            if (!this.#isLifecycleCurrent(lifecycle) || !isCurrent()) return
            const anchor = this.bookEndcap?.visible ? 1 : this.#reflowAnchor(metrics)
            const direction = this.#view.applyWritingDirection()
            if (!direction) return // A replacement chapter will pick up the latest preference on load.
            this.#anchor = anchor
            this.#cachedSizes = this.#cachedVerticalPaginatedSizes = this.#cachedStart = null
            this.#view.cachedViewSize = this.#view.cachedSizes = null
            this.#settledSlideMetrics = null
            this.#invalidateVisibleRangeCache()
            const view = this.#view
            const layout = await this.#beforeRender(direction)
            if (this.#view === view && this.#isLifecycleCurrent(lifecycle)) {
                await view.render(layout)
                if (this.#view === view
                    && this.#isLifecycleCurrent(lifecycle)
                    && layout?.typographySignature) {
                    this.#lastTypographyRenderSignature = layout.typographySignature
                }
            }
        } finally {
            this.#locked = false
        }
    }

    async renderIfTypographyChanged(reason = 'unspecified') {
        if (MANABI_DISABLE_POST_LOAD_RERENDER) {
            return { rendered: false, reason: 'post-load-rerender-disabled' };
        }
        if (!this.#view || this.#isCacheWarmer) {
            return { rendered: false, reason: 'unavailable' };
        }
        const { width, height } = await this.sizes();
        const signature = this.#typographyRenderSignature({ width, height });
        const previousSignature = this.#lastTypographyRenderSignature;
        if (!this.#renderInFlightPromise && signature === previousSignature) {
            return { rendered: false, reason: 'unchanged', signature };
        }
        this.#cachedSizes = null;
        this.#sizesPromise = null;
        this.#cachedStart = null;
        this.#view.cachedViewSize = null;
        this.#viewSizePromise = null;
        this.#view.cachedSizes = null;
        this.#invalidateVisibleRangeCache();
        await this.render();
        return { rendered: true, reason, previousSignature, signature };
    }
    async #beforeRender({
        view,
        document: renderDocument,
        vertical,
        verticalRTL,
        rtl,
        //        background
    }) {
        const beforeRenderStartedAt = manabiPerfNow()
        this.#vertical = vertical
        this.#verticalRTL = verticalRTL
        this.#rtl = rtl
        this.#top.classList.toggle('vertical', vertical)

        // set background to `doc` background
        // this is needed because the iframe does not fill the whole element
        //        this.#background.style.background = background

        const flow = this.getAttribute('flow')
        manabiPreparePaginatorLayoutMeasurement({
            top: this.#top,
            vertical,
            flow,
            invalidateSizes: () => {
                if (vertical && flow !== 'scrolled' && this.#cachedVerticalPaginatedSizes) {
                    this.#cachedSizes = this.#cachedVerticalPaginatedSizes
                } else {
                    this.#cachedSizes = null
                    this.#sizesPromise = null
                }
            },
        })

        const sizesStartedAt = manabiPerfNow()
        const {
            width,
            height
        } = await this.sizes()
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.beforeRender.sizes', sizesStartedAt, {
            width,
            height,
            vertical,
            cacheWarmer: this.#isCacheWarmer,
        }, 0)
        this.#lastRenderContainerSize = { width, height }
        const size = vertical ? height : width
        const renderView = view ?? this.#view
        const doc = renderDocument ?? renderView?.document ?? null
        const typographyStartedAt = manabiPerfNow()
        const typographyMetrics = this.#typographyMetrics(renderView)
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.beforeRender.typography', typographyStartedAt, {
            fontSize: typographyMetrics.fontSize,
            lineHeight: typographyMetrics.lineHeight,
            inlineCharacterAdvance: typographyMetrics.inlineCharacterAdvance,
            usedInlineFontSize: Number.isFinite(parseFloat(doc?.body?.style?.fontSize)),
            vertical,
            cacheWarmer: this.#isCacheWarmer,
        }, 0)
        const typographySignature = this.#typographyRenderSignature({
            width,
            height,
            flow,
            vertical,
            rtl,
            fontSize: typographyMetrics.fontSize,
            lineHeight: typographyMetrics.lineHeight,
            inlineCharacterAdvance: typographyMetrics.inlineCharacterAdvance,
        })

        let maxInlineSize;
        let maxColumnCountSpread;
        let topMargin;
        let bottomMargin;
        let g;

        if (MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS) {
            const {
                maxInlineSizePx,
                maxColumnCount,
                maxColumnCountPortrait,
                topMarginPx,
                bottomMarginPx,
                gapPct,
                verticalPaginatedTopMarginPx,
                verticalPaginatedBottomMarginPx,
            } = CSS_DEFAULTS;
            maxInlineSize = maxInlineSizePx;
            const orientationPortrait = height > width;
            if (orientationPortrait) {
                maxColumnCountSpread = vertical ? maxColumnCount : maxColumnCountPortrait;
            } else {
                maxColumnCountSpread = vertical ? maxColumnCountPortrait : maxColumnCount;
            }
            const isPaginatedVertical = vertical && flow !== 'scrolled';
            topMargin = isPaginatedVertical ? verticalPaginatedTopMarginPx : topMarginPx;
            bottomMargin = isPaginatedVertical ? verticalPaginatedBottomMarginPx : bottomMarginPx;
            g = gapPct / 100;
        } else {
            const style = getComputedStyle(this.#top)
            maxInlineSize = parseFloat(style.getPropertyValue('--_max-inline-size'))
            maxColumnCountSpread = parseInt(style.getPropertyValue('--_max-column-count-spread'))
            topMargin = parseFloat(style.getPropertyValue('--_margin'))
            bottomMargin = topMargin
            g = parseFloat(style.getPropertyValue('--_gap')) / 100
        }

        this.#topMargin = topMargin
        this.#bottomMargin = bottomMargin
        doc?.documentElement?.style?.setProperty('--_max-inline-size', maxInlineSize)

        // The gap will be a percentage of the #container, not the whole view.
        // This means the outer padding will be bigger than the column gap. Let
        // `a` be the gap percentage. The actual percentage for the column gap
        // will be (1 - a) * a. Let us call this `b`.
        //
        // To make them the same, we start by shrinking the outer padding
        // setting to `b`, but keep the column gap setting the same at `a`. Then
        // the actual size for the column gap will be (1 - b) * a. Repeating the
        // process again and again, we get the sequence
        //     x₁ = (1 - b) * a
        //     x₂ = (1 - x₁) * a
        //     ...
        // which converges to x = (1 - x) * a. Solving for x, x = a / (1 + a).
        // So to make the spacing even, we must shrink the outer padding with
        //     f(x) = x / (1 + x).
        // But we want to keep the outer padding, and make the inner gap bigger.
        // So we apply the inverse, f⁻¹ = -x / (x - 1) to the column gap.
        const rawGap = -g / (g - 1) * size
        const gap = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
            ? (vertical && flow !== 'scrolled'
                ? CSS_DEFAULTS.verticalPaginatedGapPx
                : Math.max(rawGap, CSS_DEFAULTS.minGapPx))
            : rawGap

        if (flow === 'scrolled') {
            // FIXME: vertical-rl only, not -lr
            //this.setAttribute('dir', vertical ? 'rtl' : 'ltr')
            this.#top.style.padding = '0'
            //            const columnWidth = maxInlineSize
            const columnWidth = maxInlineSize

            this.heads = null
            this.feet = null
            this.#header.replaceChildren()
            this.#footer.replaceChildren()

            return {
                flow,
                topMargin,
                bottomMargin,
                gap,
                columnWidth,
                typographySignature,
            }
        }

        let divisor;
        let columnWidth;
        const shouldNormalizeSingleMediaPage =
            MANABI_ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION
            && this.#isSingleMediaElementWithoutText(renderView)
        if (shouldNormalizeSingleMediaPage) {
            divisor = 1
            columnWidth = maxInlineSize
            doc?.body?.classList.add('reader-is-single-media-element-without-text')
        } else {
            doc?.body?.classList.remove('reader-is-single-media-element-without-text')
            const shouldForceSpread = MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
                && flow !== 'scrolled'
                && maxColumnCountSpread > 1
                && (vertical || width > height)
            const candidateDivisor = Math.max(1, shouldForceSpread
                ? maxColumnCountSpread
                : Math.min(maxColumnCountSpread, Math.ceil(size / maxInlineSize)))
            const candidateColumnWidth = (size / candidateDivisor) - gap
            const inlineCharsPerColumn = candidateColumnWidth / typographyMetrics.inlineCharacterAdvance
            const shouldDisableMultiColumnForTypography =
                MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS
                && candidateDivisor > 1
                && inlineCharsPerColumn < MANABI_MIN_INLINE_CHARS_FOR_MULTICOLUMN
            divisor = shouldDisableMultiColumnForTypography ? 1 : candidateDivisor
            columnWidth = (size / divisor) - gap
        }

        this.setAttribute('dir', rtl ? 'rtl' : 'ltr')

        const marginalDivisor = vertical ?
            Math.min(2, Math.ceil(width / maxInlineSize)) :
            divisor
        const marginalStyle = {
            gridTemplateColumns: `repeat(${marginalDivisor}, 1fr)`,
            gap: `${gap}px`,
            direction: this.bookDir === 'rtl' ? 'rtl' : 'ltr',
        }
        Object.assign(this.#header.style, marginalStyle)
        Object.assign(this.#footer.style, marginalStyle)
        const heads = makeMarginals(marginalDivisor, 'head')
        const feet = makeMarginals(marginalDivisor, 'foot')
        this.heads = heads.map(el => el.children[0])
        this.feet = feet.map(el => el.children[0])
        this.#header.replaceChildren(...heads)
        this.#footer.replaceChildren(...feet)

        const result = {
            height,
            width,
            topMargin,
            bottomMargin,
            gap,
            columnWidth,
            divisor,
            typographySignature,
        }
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.beforeRender.total', beforeRenderStartedAt, {
            width,
            height,
            vertical,
            divisor,
            columnWidth,
            gap,
            cacheWarmer: this.#isCacheWarmer,
        }, 0)
        return result
    }
    async render() {
        const view = this.#view
        if (!view) return
        const lifecycleGeneration = this.#lifecycleGeneration
        const { width, height } = await this.sizes()
        if (this.#view !== view || !this.#isLifecycleCurrent(lifecycleGeneration)) return
        const flow = this.getAttribute('flow')
        const typographyMetrics = this.#typographyMetrics()
        const signature = this.#typographyRenderSignature({
            width,
            height,
            flow,
            vertical: this.#vertical,
            rtl: this.#rtl,
            fontSize: typographyMetrics.fontSize,
            lineHeight: typographyMetrics.lineHeight,
            inlineCharacterAdvance: typographyMetrics.inlineCharacterAdvance,
        })
        if (!this.#renderInFlightPromise
            && this.#lastTypographyRenderSignature === signature
            && this.#view.layout) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.render.skipSameSignature', {
                index: this.#index,
                signature,
            })
            return
        }
        if (this.#renderInFlightTypographySignature === signature && this.#renderInFlightPromise) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.render.awaitSameSignature', {
                index: this.#index,
                signature,
            })
            await this.#renderInFlightPromise
            return
        }
        // Only retire an active slide interaction when layout actually reflows;
        // no-op render() calls must not abort a user's mid-drag page swipe.
        this.#cancelSlideInteraction()
        this.#invalidatePageMetricsCache()
        this.#invalidateVisibleRangeCache()

        // avoid unwanted triggers
        //        this.#hasResizeObserverTriggered = false
        //        this.#resizeObserver.observe(this.#container);

        const renderGeneration = ++this.#renderGeneration
        const previousRender = this.#renderInFlightPromise
        const renderWork = (async () => {
            if (previousRender) {
                try {
                    await previousRender
                } catch {
                    // Ignore failures from superseded renders; the latest render proceeds cleanly.
                }
            }
            if (this.#view !== view
                || !this.#isLifecycleCurrent(lifecycleGeneration)
                || this.#renderGeneration !== renderGeneration) {
                return
            }
            const layout = await this.#beforeRender({
                vertical: this.#vertical,
                verticalRTL: this.#verticalRTL,
                rtl: this.#rtl,
            })
            if (this.#view !== view
                || !this.#isLifecycleCurrent(lifecycleGeneration)
                || this.#renderGeneration !== renderGeneration) {
                return
            }
            await view.render(layout)
            if (this.#view === view
                && this.#isLifecycleCurrent(lifecycleGeneration)
                && layout?.typographySignature) {
                this.#lastTypographyRenderSignature = layout.typographySignature
            }
        })()
        this.#renderInFlightTypographySignature = signature
        this.#renderInFlightPromise = renderWork
        try {
            await renderWork
        } finally {
            if (this.#renderInFlightPromise === renderWork) {
                this.#renderInFlightTypographySignature = null
                this.#renderInFlightPromise = null
            }
        }
        //            await this.#scrollToAnchor(this.#anchor) // already called via render -> ... -> expand -> onExpand
    }
    async renderIfContainerSizeChanged(reason = 'unspecified') {
        if (MANABI_DISABLE_POST_LOAD_RERENDER) {
            return { rendered: false, reason: 'post-load-rerender-disabled' }
        }
        if (!this.#view || this.#isCacheWarmer) {
            return { rendered: false, reason: 'unavailable' }
        }
        const currentSize = {
            width: Math.round(this.#container?.clientWidth || 0),
            height: Math.round(this.#container?.clientHeight || 0),
        }
        const previousSize = this.#lastRenderContainerSize
        const currentSignature = this.#typographyRenderSignature({
            width: currentSize.width,
            height: currentSize.height,
        })
        const changed =
            !!previousSize &&
            currentSize.width > 0 &&
            currentSize.height > 0 &&
            (currentSize.width !== previousSize.width || currentSize.height !== previousSize.height)
        const inFlightDiffers =
            !!this.#renderInFlightPromise &&
            currentSize.width > 0 &&
            currentSize.height > 0 &&
            this.#renderInFlightTypographySignature !== currentSignature
        if (!changed && !inFlightDiffers) {
            return { rendered: false, reason: 'unchanged', previousSize, currentSize }
        }
        if (!this.#renderInFlightPromise
            && this.#lastTypographyRenderSignature === currentSignature
            && this.#view.layout) {
            this.#lastRenderContainerSize = currentSize
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.renderIfContainerSizeChanged.skipSameSignature', {
                reason,
                previousWidth: previousSize?.width ?? null,
                previousHeight: previousSize?.height ?? null,
                currentWidth: currentSize.width,
                currentHeight: currentSize.height,
                signature: currentSignature,
            })
            return {
                rendered: false,
                reason: 'typography-signature-unchanged',
                previousSize,
                currentSize,
                signature: currentSignature,
            }
        }
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.renderIfContainerSizeChanged.render', {
            reason,
            previousWidth: previousSize?.width ?? null,
            previousHeight: previousSize?.height ?? null,
            currentWidth: currentSize.width,
            currentHeight: currentSize.height,
            previousSignature: this.#lastTypographyRenderSignature,
            currentSignature,
        })
        if (String(reason).includes('initial-paginator-settle') || String(reason).includes('did-display')) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.renderIfContainerSizeChanged.render', {
                reason,
                previousWidth: previousSize?.width ?? null,
                previousHeight: previousSize?.height ?? null,
                currentWidth: currentSize.width,
                currentHeight: currentSize.height,
                previousSignature: this.#lastTypographyRenderSignature,
                currentSignature,
            })
        }
        this.#cachedSizes = null
        this.#sizesPromise = null
        this.#cachedStart = null
        this.#view.cachedViewSize = null
        this.#viewSizePromise = null
        this.#view.cachedSizes = null
        this.#invalidateVisibleRangeCache()
        await this.render()
        return { rendered: true, previousSize, currentSize }
    }
    get scrolled() {
        return this.getAttribute('flow') === 'scrolled'
    }
    async scrollProp() {
        await this.#awaitDirection();
        const {
            scrolled
        } = this
        if (this.#vertical && !scrolled && this.#view?.expandedMetrics?.inlineProgression === true) {
            return 'scrollLeft'
        }
        return this.#vertical ? (scrolled ? 'scrollLeft' : 'scrollTop') :
            scrolled ? 'scrollTop' : 'scrollLeft'
    }
    async sideProp() {
        await this.#awaitDirection();
        const {
            scrolled
        } = this
        if (this.#vertical && !scrolled && this.#view?.expandedMetrics?.inlineProgression === true) {
            return 'width'
        }
        return this.#vertical ? (scrolled ? 'width' : 'height') :
            scrolled ? 'height' : 'width'
    }
    async sizes() {
        //        await this.#awaitDirection();
        if (this.#isCacheWarmer) return 0
        if (/*true || */this.#cachedSizes === null) {
            if (this.#sizesPromise) {
                return this.#sizesPromise
            }
            this.#sizesPromise = new Promise(resolve => {
                requestAnimationFrame(async () => {
                    //                    const r = this.#container.getBoundingClientRect()
                    //                    this.#cachedSizes = {
                    //                        width: r.width,
                    //                        height: r.height,
                    //                    }
                    //                    resolve(this.#cachedSizes)
                    //                    return ;

                    this.#cachedSizes = {
                        width: this.#container.clientWidth,
                        height: this.#container.clientHeight,
                    }
                    this.#cachedVerticalPaginatedSizes = {
                        width: this.#cachedSizes.width,
                        height: this.#top.clientHeight,
                    }
                    this.#sizesPromise = null
                    resolve(this.#cachedSizes)
                })
            })
            return this.#sizesPromise
            //        } else {
            //                                const r = this.#container.getBoundingClientRect()
            //            console.log("sizes() cached/real", this.#cachedSizes, r)
            //            requestAnimationFrame(() => {
            //                                const r = this.#container.getBoundingClientRect()
            //            console.log("sizes() FRAME cached/real", this.#cachedSizes, r)
            //            })

        }
        return this.#cachedSizes
    }
    async size() {
        return await this.#sizeForSide(await this.sideProp())
    }
    async #sizeForSide(sideProp) {
        const sizes = await this.sizes()
        return sizes?.[sideProp] ?? 0
    }
    async viewSize() {
        return await this.#viewSizeForSide(await this.sideProp())
    }
    async #viewSizeForSide(sideProp) {
        if (this.#isCacheWarmer) return 0
        if (!this.#view) return 0
        if (/*true ||*/ this.#view.cachedViewSize === null) {
            if (this.#viewSizePromise) {
                const cachedViewSize = await this.#viewSizePromise
                return cachedViewSize?.[sideProp] ?? 0
            }
            const view = this.#view
            let sizePromise
            sizePromise = new Promise(resolve => {
                requestAnimationFrame(() => {
                    let cachedViewSize = { width: 0, height: 0 }
                    try {
                        const v = view?.element
                        cachedViewSize = {
                            width: v?.clientWidth ?? 0,
                            height: v?.clientHeight ?? 0,
                        }
                        if (this.#view === view && v) {
                            this.#view.cachedViewSize = cachedViewSize
                        }
                    } finally {
                        if (this.#viewSizePromise === sizePromise) {
                            this.#viewSizePromise = null
                        }
                        resolve(cachedViewSize)
                    }
                })
            })
            this.#viewSizePromise = sizePromise
            const cachedViewSize = await sizePromise
            return cachedViewSize?.[sideProp] ?? 0
        }
        return this.#view.cachedViewSize[sideProp] ?? 0
    }
    #expandedMetricSizesForSide(sideProp) {
        const expanded = this.#view?.expandedMetrics ?? null
        if (!expanded || expanded.side !== sideProp) {
            return null
        }
        const size = Number(expanded.size)
        const expandedSize = Number(expanded.expandedSize)
        if (!Number.isFinite(size) || size <= 0 || !Number.isFinite(expandedSize) || expandedSize <= 0) {
            return null
        }
        return {
            size,
            viewSize: expanded.column ? expandedSize + size * 2 : expandedSize,
        }
    }
    async start() {
        return await this.#startForScrollProp(await this.scrollProp())
    }
    async #startForScrollProp(scrollProp) {
        if (this.#cachedStart === null) {
            const cached = this.#pageMetricsCache
            if (MANABI_ENABLE_PAGE_METRICS_CACHE
                && cached
                && cached.index === this.#index
                && cached.scrolled === this.scrolled
                && cached.vertical === this.#vertical
                && cached.rtl === this.#rtl
                && cached.scrollProp === scrollProp
                && Number.isFinite(cached.start)) {
                this.#cachedStart = cached.start
                return this.#cachedStart
            }
            //        return new Promise(resolve => {
            //            requestAnimationFrame(async () => {
            //                    this.#cachedStart = Math.abs(this.#container[await this.scrollProp()])
            const start = Math.abs(this.#container[scrollProp])
            this.#cachedStart = start
            //        return start
            //                resolve(start)
            //            })
            //        })
        }
        return this.#cachedStart
    }
    async end() {
        //        await this.#awaitDirection();
        return (await this.start()) + (await this.size())
    }
    async page() {
        const metrics = await this.pageMetrics()
        return metrics.page
    }
    async pages() {
        const metrics = await this.pageMetrics()
        return metrics.pages
    }
    #normalizePages(rawPages) {
        if (this.#usesSingleMediaLogicalPage(rawPages)) {
            return 1
        }
        return rawPages
    }
    #usesSingleMediaLogicalPage(rawPages) {
        return MANABI_ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION
            && rawPages >= 3
            && this.#isSingleMediaElementWithoutText()
    }
    #logicalPageFromMeasuredPage({ measuredPage, pages, rawPages } = {}) {
        if (this.#usesSingleMediaLogicalPage(rawPages)) {
            return 0
        }
        return Number.isFinite(pages) && pages > 0
            ? Math.max(0, Math.min(pages - 1, measuredPage))
            : measuredPage
    }
    #physicalPageForScrollTarget({ page, metrics } = {}) {
        if (
            MANABI_ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION
            && this.#isSingleMediaElementWithoutText()
            && metrics?.pages === 1
        ) {
            return 1
        }
        return manabiNormalizeSingleMediaPageTarget({
            page,
            pages: metrics?.pages,
            isSingleMedia: this.#isSingleMediaElementWithoutText(),
        })
    }
    async pageMetrics() {
        const startedAt = manabiPerfNow();
        let metrics = null;
        const cached = this.#pageMetricsCache;
        if (MANABI_ENABLE_PAGE_METRICS_CACHE
            && cached
            && cached.index === this.#index
            && cached.scrolled === this.scrolled
            && cached.vertical === this.#vertical
            && cached.rtl === this.#rtl) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.pageMetrics', startedAt, {
                cacheHit: true,
                cacheWarmer: this.#isCacheWarmer,
                index: cached.index,
                scrolled: cached.scrolled,
                vertical: cached.vertical,
                sideProp: cached.sideProp,
                scrollProp: cached.scrollProp,
                start: cached.start,
                end: cached.end,
                page: cached.page,
                pages: cached.pages,
                size: cached.size,
                viewSize: cached.viewSize,
                metricsSource: cached.metricsSource,
            }, 50);
            return cached;
        }
        try {
            await this.#awaitDirection()
            const sideProp = await this.sideProp()
            const scrollProp = await this.scrollProp()
            const expandedSizes = this.#expandedMetricSizesForSide(sideProp)
            let size = null
            let viewSize = null
            let start = null
            let metricsSource = 'layout'
            if (expandedSizes) {
                size = expandedSizes.size
                viewSize = expandedSizes.viewSize
                start = await this.#startForScrollProp(scrollProp)
                metricsSource = 'expanded'
            } else {
                [size, viewSize, start] = await Promise.all([
                    this.#sizeForSide(sideProp),
                    this.#viewSizeForSide(sideProp),
                    this.#startForScrollProp(scrollProp),
                ])
            }
            const end = start + size
            const rawPages = size > 0 ? Math.round(viewSize / size) : 0
            const pages = this.#normalizePages(rawPages)
            const measuredPage = size > 0 ? Math.floor(((start + end) / 2) / size) : 0
            const page = this.#logicalPageFromMeasuredPage({ measuredPage, pages, rawPages })
            metrics = {
                index: this.#index,
                scrolled: this.scrolled,
                vertical: this.#vertical,
                rtl: this.#rtl,
                sideProp,
                scrollProp,
                size,
                viewSize,
                start,
                end,
                page,
                pages,
                rawPages,
                metricsSource,
                inlineProgression: this.#view?.expandedMetrics?.inlineProgression === true,
            }
            if (MANABI_ENABLE_PAGE_METRICS_CACHE) {
                this.#pageMetricsCache = metrics
            }
            this.#rememberSettledSlideMetrics(metrics)
            if (!this.#isCacheWarmer) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageMetrics.compute', this.#layoutMetricDiagnostics(metrics, {
                    cacheHit: false,
                    source: metricsSource,
                    computedSideProp: sideProp,
                    computedScrollProp: scrollProp,
                    normalizedPages: pages,
                }))
            }
            return metrics
        } finally {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.pageMetrics', startedAt, {
                cacheHit: false,
                cacheWarmer: this.#isCacheWarmer,
                index: this.#index,
                scrolled: metrics?.scrolled ?? this.scrolled,
                vertical: metrics?.vertical ?? this.#vertical,
                sideProp: metrics?.sideProp,
                scrollProp: metrics?.scrollProp,
                start: metrics?.start,
                end: metrics?.end,
                page: metrics?.page,
                pages: metrics?.pages,
                size: metrics?.size,
                viewSize: metrics?.viewSize,
                metricsSource: metrics?.metricsSource,
            });
        }
    }
    async scrollBy(dx, dy) {
        //        await this.#awaitDirection()
        await manabiRunAnimationFrameOperation(async () => {
            if (!Array.isArray(this.#scrollBounds)) return
            const element = this.#container
            const scrollProp = await this.scrollProp()
            const delta = scrollProp === 'scrollTop' ? dy : dx
            const [offset, a, b] = this.#scrollBounds
            const rtl = this.#rtl
            const min = rtl ? offset - b : offset - a
            const max = rtl ? offset + a : offset + b
            element[scrollProp] = Math.max(min, Math.min(max,
                element[scrollProp] + delta))
            this.#cachedStart = null; // TODO: Needed here?
            this.#invalidatePageMetricsCache()
        })
    }
    async snap(vx, vy) {
        //        await this.#awaitDirection();
        if (!Array.isArray(this.#scrollBounds)) return
        const velocity = this.#vertical ? vy : vx
        const [offset, a, b] = this.#scrollBounds
        const metrics = await this.pageMetrics()
        const start = metrics.start
        const end = metrics.end
        const pages = metrics.pages
        const size = metrics.size
        if (!Number.isFinite(size) || size <= 0) return
        const min = Math.abs(offset) - a
        const max = Math.abs(offset) + b
        const d = velocity * (this.#rtl ? -size : size)
        const page = Math.floor(
            Math.max(min, Math.min(max, (start + end) / 2 +
                (isNaN(d) ? 0 : d))) / size)
        const targetPage = manabiNormalizeSingleMediaPageTarget({
            page,
            pages,
            isSingleMedia: this.#isSingleMediaElementWithoutText(),
        })

        await this.#scrollToPage(targetPage, 'snap', undefined, metrics).then(async () => {
            const dir = targetPage <= 0 ? -1 : targetPage >= pages - 1 ? 1 : null
            if (dir) return await this.#goTo({
                index: this.#adjacentIndex(dir),
                anchor: dir < 0 ? () => 1 : () => 0,
            })
        })
    }
    #onTouchStart(e) {
        if (this.#slideController) return
        if (isLookupPopoverPresented()) {
            this.#touchState = null
            return
        }
        const touch = e.changedTouches[0];
        // Determine if touch began in host container or inside the iframe’s document
        const target = touch.target;
        const inHost = this.#container.contains(target);
        const inIframe = this.#view?.document && target.ownerDocument === this.#view.document;
        if (!inHost && !inIframe) {
            this.#touchState = null;
            return;
        }
        if (this.#wheelGestureTimer !== null) this.#clearWheelGesture(true);
        this.#touchState = {
            startX: touch?.screenX,
            startY: touch?.screenY,
            x: touch?.screenX,
            y: touch?.screenY,
            t: e.timeStamp,
            vx: 0,
            vy: 0,
            pinched: false,
            triggered: false,
        };
        // Only block in paginated mode (not 'scrolled')
        if (!this.scrolled) {
            const sel = this.#view?.document?.getSelection?.();
            if (sel && !sel.isCollapsed && sel.rangeCount) {
                const range = sel.getRangeAt(0);
                const rect = range.getBoundingClientRect();
                const x = touch.clientX,
                    y = touch.clientY;
                const hitTolerance = 30;
                const nearStart = (
                    Math.abs(x - rect.left) <= hitTolerance &&
                    y >= rect.top - hitTolerance && y <= rect.bottom + hitTolerance
                );
                const nearEnd = (
                    Math.abs(x - rect.right) <= hitTolerance &&
                    y >= rect.top - hitTolerance && y <= rect.bottom + hitTolerance
                );
                if (nearStart || nearEnd) {
                    this.#isAdjustingSelectionHandle = true;
                    return;
                }
            }
        }
        this.#isAdjustingSelectionHandle = false;
    }
    async #onTouchMove(e) {
        if (this.#slideController) return
        // If touchStart was ignored or missing, do nothing
        if (!this.#touchState) return;
        if (isLookupPopoverPresented()) {
            this.#touchState = null
            return
        }
        if (this.#isAdjustingSelectionHandle) return;
        e.preventDefault();
        const touch = e.changedTouches[0];
        const state = this.#touchState;
        if (state.triggered) return;
        state.x = touch.screenX;
        state.y = touch.screenY;
        const dx = state.x - state.startX;
        const dy = state.y - state.startY;
        const minSwipe = 36; // px threshold

        this.#updateSwipeChevron(dx, minSwipe, { input: 'touch' });

        if (!state.triggered && Math.abs(dx) > Math.abs(dy) && Math.abs(dx) > minSwipe) {
            state.triggered = true;
            this.#dispatchForegroundPageTurnActivity(this.#logicalDirectionForSwipeDelta(dx, 'touch'), {
                input: 'touch',
                source: 'paginator.touchmove',
            });

            if (dx < 0) {
                (this.bookDir === 'rtl') ? await this.prev() : await this.next();
            } else {
                (this.bookDir === 'rtl') ? await this.next() : await this.prev();
            }
        }
    }
    #onTouchEnd(e) {
        if (this.#slideController) return
        const touch = e.changedTouches?.[0] ?? null;
        const touchState = this.#touchState;
        this.#touchState = null;
        // If we just loaded a new section, skip the opacity reset
        if (this.#skipTouchEndOpacity) {
            this.#skipTouchEndOpacity = false
            return
        }
        this.dispatchEvent(new CustomEvent('sideNavChevronOpacity', {
            bubbles: true,
            composed: true,
            detail: {
                leftOpacity: '',
                rightOpacity: '',
                source: 'paginator',
                reason: 'paginator.touchEnd',
            }
        }))
    }
    // allows one to process rects as if they were LTR and horizontal
    async #getRectMapper(knownMetrics = null) {
        await this.#awaitDirection();
        const metrics = knownMetrics || await this.pageMetrics()
        if (this.scrolled) {
            const size = metrics.viewSize
            const topMargin = this.#topMargin
            const bottomMargin = this.#bottomMargin
            return this.#vertical ?
                ({
                    left,
                    right
                }) =>
                ({
                    left: size - right - topMargin,
                    right: size - left - bottomMargin
                }) :
                ({
                    top,
                    bottom
                }) => ({
                    left: top + topMargin,
                    right: bottom + bottomMargin
                })
        }
        const pxSize = metrics.pages * metrics.size
        if (metrics.inlineProgression === true) {
            return f => f
        }
        return this.#rtl ?
            ({
                left,
                right
            }) =>
            ({
                left: pxSize - right,
                right: pxSize - left
            }) :
            this.#vertical ?
                ({
                    top,
                    bottom
                }) => ({
                    left: top,
                    right: bottom
                }) :
                f => f
    }
    cancelPageGesturesForLookup() {
        this.#touchState = null
        if (this.#wheelGestureTimer !== null) this.#clearWheelGesture(true)
        this.#slideController?.cancelGestureForLookup()
    }
    #clearWheelGesture(hideChevron = false) {
        clearTimeout(this.#wheelGestureTimer)
        this.#wheelGestureTimer = null
        this.#wheelGestureDelta = 0
        if (hideChevron) this.#updateSwipeChevron(0, 12, { input: 'wheel' })
    }
    #restartWheelGestureTimeout(lifecycleGeneration) {
        clearTimeout(this.#wheelGestureTimer)
        const timer = setTimeout(() => {
            if (this.#wheelGestureTimer !== timer || !this.#isLifecycleCurrent(lifecycleGeneration)) return
            this.#clearWheelGesture(true)
        }, 150)
        this.#wheelGestureTimer = timer
    }
    #restartWheelCooldown(lifecycleGeneration) {
        clearTimeout(this.#wheelCooldownTimer)
        const timer = setTimeout(() => {
            if (this.#wheelCooldownTimer !== timer || !this.#isLifecycleCurrent(lifecycleGeneration)) return
            this.#wheelCooldownTimer = null
            this.#wheelCooldown = false
        }, 100)
        this.#wheelCooldownTimer = timer
    }
    async #onWheel(e) {
        if (this.#slideController || this.#snapshotPeekActive) return
        if (isLookupPopoverPresented()) {
            if (this.#wheelGestureTimer !== null) this.#clearWheelGesture(true)
            return
        }
        const lifecycleGeneration = this.#lifecycleGeneration
        if (!this.#isLifecycleCurrent(lifecycleGeneration)) return
        const hostWindow = this.ownerDocument?.defaultView ?? globalThis.window
        if (this.scrolled || e.defaultPrevented || e.ctrlKey || e.metaKey
            || (hostWindow?.visualViewport?.scale ?? 1) > 1) return

        const deltaMode = e.deltaMode
        const { deltaX, deltaY } = e
        const pageWidth = deltaMode === 2 ? this.getBoundingClientRect().width : 1
        const delta = -wheelPageDistance(deltaX, deltaY, deltaMode, pageWidth)
        if (!Number.isFinite(delta) || delta === 0) return
        const surface = e.currentTarget
        if (surface !== this) {
            // Only the live chapter may hand a wheel gesture off to pagination.
            if (surface !== this.#view?.document || !surface.defaultView) return
            if (nestedScrollOwnsInput(e.composedPath(), surface, deltaX, deltaY)) return
        }
        e.preventDefault()
        if (this.#wheelCooldown) {
            // Wait for a quiet interval after navigation and its trailing wheel events.
            if (this.#wheelCooldownTimer !== null) this.#restartWheelCooldown(lifecycleGeneration)
            return
        }

        const TRIGGER_THRESHOLD = 12
        const REVEAL_CHEVRON_THRESHOLD = 5
        if (Math.sign(this.#wheelGestureDelta) !== Math.sign(delta)) this.#wheelGestureDelta = 0
        this.#wheelGestureDelta += delta
        const distance = this.#wheelGestureDelta
        this.#restartWheelGestureTimeout(lifecycleGeneration)
        this.#updateSwipeChevron(Math.abs(distance) > REVEAL_CHEVRON_THRESHOLD ? distance : 0,
            TRIGGER_THRESHOLD, { input: 'wheel' })
        if (Math.abs(distance) <= TRIGGER_THRESHOLD) return

        this.#clearWheelGesture()
        this.#wheelCooldown = true
        const direction = this.#logicalDirectionForSwipeDelta(distance, 'wheel')
        try {
            this.#dispatchForegroundPageTurnActivity(direction, { input: 'wheel', source: 'paginator.wheel' })
            await (direction === 'forward' ? this.next() : this.prev())
            if (this.#isLifecycleCurrent(lifecycleGeneration)) {
                this.#updateSwipeChevron(distance, TRIGGER_THRESHOLD, { input: 'wheel' })
            }
        } finally {
            if (this.#isLifecycleCurrent(lifecycleGeneration)) this.#restartWheelCooldown(lifecycleGeneration)
        }
    }
    async #scrollToRect(rect, reason, requireCurrent = null) {
        requireCurrent?.()
        const metrics = await this.pageMetrics()
        requireCurrent?.()
        if (this.scrolled) {
            const rectMapper = await this.#getRectMapper(metrics)
            requireCurrent?.()
            const offset = rectMapper(rect).left - this.#topMargin
            return await this.#scrollTo(offset, reason, undefined, metrics, requireCurrent)
        }
        const rectMapper = await this.#getRectMapper(metrics)
        requireCurrent?.()
        const offset = rectMapper(rect).left
        return await this.#scrollToPage(
            Math.floor(offset / metrics.size) + (this.#rtl ? -1 : 1),
            reason,
            undefined,
            metrics,
            requireCurrent
        )
    }
    async #scrollTo(offset, reason, smooth, knownMetrics = null, requireCurrent = null) {
        const startedAt = manabiPerfNow()
        requireCurrent?.()
        await this.#awaitDirection()
        requireCurrent?.()
        let scrollMode = 'raf';
        const effectiveSmooth = false;
        try {
            const scroll = async () => {
                requireCurrent?.()
                const element = this.#container
                const scrollProp = await this.scrollProp()
                requireCurrent?.()
                const metrics = knownMetrics || await this.pageMetrics()
                requireCurrent?.()
                const size = metrics.size
                const atStart = this.#adjacentIndex(-1) == null && metrics.page <= 1
                const atEnd = this.#adjacentIndex(1) == null && metrics.page >= metrics.pages - 2
                const targetStart = Math.abs(offset)
                const liveStart = () => Math.abs(element?.[scrollProp] ?? 0)
                const scrolledMetrics = () => this.#metricsWithStart(metrics, liveStart())
                if (
                    knownMetrics
                    && Math.abs((knownMetrics.start ?? 0) - targetStart) < 0.5
                    && Math.abs(liveStart() - targetStart) < 0.5
                ) {
                    requireCurrent?.()
                    this.#scrollBounds = [offset, atStart ? 0 : size, atEnd ? 0 : size]
                    const actualMetrics = scrolledMetrics()
                    this.#rememberPageMetrics(actualMetrics)
                    await this.#afterScroll(reason, actualMetrics, requireCurrent)
                    requireCurrent?.()
                    return
                }
                if (!knownMetrics && Math.abs(liveStart() - targetStart) < 0.5) {
                    requireCurrent?.()
                    this.#scrollBounds = [offset, atStart ? 0 : size, atEnd ? 0 : size]
                    const actualMetrics = scrolledMetrics()
                    this.#rememberPageMetrics(actualMetrics)
                    await this.#afterScroll(reason, actualMetrics, requireCurrent)
                    requireCurrent?.()
                    return
                }
                if (this.scrolled && this.#vertical && this.#rtl) offset = -Math.abs(offset)
                const rememberScrolledMetrics = () => {
                    requireCurrent?.()
                    const actualStart = liveStart()
                    const actualMetrics = scrolledMetrics()
                    if (!this.#isCacheWarmer && Math.abs(actualStart - targetStart) > 0.5) {
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.scrollTo.actualStartMismatch', {
                            reason,
                            index: this.#index,
                            scrollProp,
                            targetStart: manabiRound(targetStart, 1),
                            actualStart: manabiRound(actualStart, 1),
                            requestedOffset: manabiRound(offset, 1),
                            beforePage: metrics.page ?? null,
                            beforeStart: Number.isFinite(metrics.start) ? manabiRound(metrics.start, 1) : null,
                            actualPage: actualMetrics?.page ?? null,
                            actualPages: actualMetrics?.pages ?? null,
                        })
                    }
                    requireCurrent?.()
                    this.#rememberPageMetrics(actualMetrics)
                    return actualMetrics
                }
                const zeroOrthogonalScrollAxis = () => {
                    const orthoProp = scrollProp === 'scrollLeft' ? 'scrollTop' : 'scrollLeft'
                    if (element[orthoProp] !== 0) element[orthoProp] = 0
                }
                if ((reason === 'snap' || effectiveSmooth) && this.hasAttribute('animated')) return manabiAnimate(
                    element[scrollProp], offset, 300, easeOutQuad,
                    x => {
                        requireCurrent?.()
                        element[scrollProp] = x
                        zeroOrthogonalScrollAxis()
                    },
                ).then(async () => {
                    requireCurrent?.()
                    const actualMetrics = rememberScrolledMetrics()
                    this.#scrollBounds = [offset, atStart ? 0 : size, atEnd ? 0 : size]
                    await this.#afterScroll(reason, actualMetrics, requireCurrent)
                    requireCurrent?.()
                })
                else {
                    requireCurrent?.()
                    element[scrollProp] = offset
                    zeroOrthogonalScrollAxis()
                    // WebKit can defer applying a programmatic paginated
                    // scroll until the next rendering update. Sampling in the
                    // same task then republishes the pre-turn locator even
                    // though the next frame visibly moved. Settle one frame
                    // before deriving the authoritative relocation receipt.
                    if (reason === 'page' && !this.scrolled) {
                        await manabiRunAnimationFrameOperation(() => {})
                        requireCurrent?.()
                    }
                    const actualMetrics = rememberScrolledMetrics()
                    this.#scrollBounds = [offset, atStart ? 0 : size, atEnd ? 0 : size]
                    await this.#afterScroll(reason, actualMetrics, requireCurrent)
                    requireCurrent?.()
                }
            }

            //            // Prevent new transitions while one is running
            //            if (this.#transitioning) {
            //                await scroll();
            //                return;
            //            }

            //            if (
            //                !this.#view ||
            //                document.visibilityState !== 'visible' ||
            //                (reason === 'snap' || reason === 'anchor' || reason === 'selection') ||
            //                typeof document.startViewTransition !== 'function'
            //                ) {
            const shouldUseDirectInitialNavigation =
                (reason === 'navigation'
                    || reason === 'anchor'
                    || reason === 'page'
                    || reason === 'selection'
                    || reason === 'snap'
                    || effectiveSmooth !== smooth)
                && !effectiveSmooth
            if (shouldUseDirectInitialNavigation) {
                scrollMode = 'direct'
                await scroll()
                return
            }
            return await manabiRunAnimationFrameOperation(async () => {
                requireCurrent?.()
                const shouldFade = !(reason === 'page' || reason === 'snap' || reason === 'anchor' || reason === 'selection' || reason === 'navigation')
                if (!shouldFade) {
                    await scroll()
                    requireCurrent?.()
                    return
                }
                requireCurrent?.()
                this.#container.classList.add('view-fade')
                try {
                    await scroll()
                    requireCurrent?.()
                } finally {
                    this.#container.classList.remove('view-faded')
                    this.#container.classList.remove('view-fade')
                }
            })
        } finally {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.scrollTo.raf', startedAt, {
                cacheWarmer: this.#isCacheWarmer,
                index: this.#index,
                reason,
                mode: scrollMode,
                smooth: !!effectiveSmooth,
                scrolled: this.scrolled,
            });
        }
        //                } else {
        //                    let goingForward = offset > this.start;
        //                    let slideFrom, slideTo;
        //
        //                    if (!this.#rtl) {
        //                        if (goingForward) {
        //                            slideFrom = 'slide-from-right';
        //                            slideTo = 'slide-to-left';
        //                        } else {
        //                            slideFrom = 'slide-from-left';
        //                            slideTo = 'slide-to-right';
        //                        }
        //                    } else {
        //                        if (goingForward) {
        //                            slideFrom = 'slide-from-left';
        //                            slideTo = 'slide-to-right';
        //                        } else {
        //                            slideFrom = 'slide-from-right';
        //                            slideTo = 'slide-to-left';
        //                        }
        //                    }
        //
        //                    this.dispatchEvent(new CustomEvent('setViewTransition', {
        //                        bubbles: true,
        //                        composed: true,
        //                        detail: {
        //                            viewTransitionName: 'scroll-to',
        //                            slideFrom,
        //                            slideTo
        //                        }
        //                    }));
        //
        //                    this.#transitioning = true;
        //                    try {
        //                        await document.startViewTransition(scroll);
        //                    } finally {
        //                        this.#transitioning = false;
        //                    }
        //                }
    }
    async #scrollToPage(page, reason, smooth, knownMetrics = null, requireCurrent = null) {
        requireCurrent?.()
        const metrics = knownMetrics || await this.pageMetrics()
        requireCurrent?.()
        const size = metrics.size
        const physicalTargetPage = this.#physicalPageForScrollTarget({ page, metrics })
        const normalizedSingleMedia = physicalTargetPage !== page
        const offset = size * (this.#rtl ? -physicalTargetPage : physicalTargetPage)
        if (
            !this.#isCacheWarmer
            && (
                manabiPaginatorVerbosePageTurns()
                || normalizedSingleMedia
                || page <= 0
                || page >= metrics.pages - 1
            )
        ) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.scrollToPage.target', this.#layoutMetricDiagnostics(metrics, {
                reason,
                requestedPage: page,
                targetPage: physicalTargetPage,
                logicalTargetPage: page,
                normalizedSingleMedia,
                targetOffset: offset,
                smooth: smooth ?? null,
                willBeforeContent: page <= 0,
                willAfterContent: page >= metrics.pages - 1,
            }))
        }
        return await this.#scrollTo(offset, reason, smooth, metrics, requireCurrent)
    }
    async scrollToReadAloudSentence(node, requireCurrent) {
        requireCurrent()
        const { rect } = this.#rectForAnchorNode(node, 'navigation')
        if (!rect) return
        // A cancelled move must never become the destination on resize.
        // Paginated turns already commit their reflow anchor in #afterScroll.
        await this.#scrollToRect(rect, 'page', requireCurrent)
    }
    async scrollToAnchor(anchor, select, requireCurrent = null) {
        //            await new Promise(resolve => requestAnimationFrame(resolve));
        requireCurrent?.()
        await this.#scrollToAnchor(
            anchor,
            select ? 'selection' : 'navigation',
            requireCurrent
        )
        requireCurrent?.()
    }
    #schedulePastContentCorrection({
        index,
        anchor,
        anchorKind,
        logReaderLoad,
        correctionSequence,
        lifecycleGeneration,
    }) {
        if (this.#isCacheWarmer || typeof anchor !== 'number' || this.scrolled) {
            return
        }
        const scheduledView = this.#view
        const scheduledIndex = this.#index
        const isCurrentCorrection = () =>
            this.#pastContentCorrectionSequence === correctionSequence
            && this.#isLifecycleCurrent(lifecycleGeneration)
            && this.#view === scheduledView
            && this.#index === scheduledIndex
            && this.#index === index
        const run = async () => {
            if (!isCurrentCorrection()) return
            const metrics = await manabiRunPaginatorBoundary(
                'paginator.display.pageMetrics.deferred',
                { index, anchorKind },
                () => this.pageMetrics().catch(() => null),
                { logReaderLoad }
            )
            if (!isCurrentCorrection()) return
            const pageCurrent = metrics?.page ?? null
            const pageTotal = metrics?.pages ?? null
            if (typeof pageCurrent !== 'number' || typeof pageTotal !== 'number' || pageTotal <= 2) {
                return
            }
            let landedPastContent = false
            if (pageCurrent < pageTotal - 1) {
                const frameRect = this.#view?.element?.querySelector?.('iframe')?.getBoundingClientRect?.() ?? null
                const rootRect = this.#view?.document?.documentElement?.getBoundingClientRect?.() ?? null
                landedPastContent = !!(frameRect && rootRect && frameRect.bottom <= rootRect.top + 1)
            }
            if (pageCurrent <= 0 || pageCurrent >= pageTotal - 1 || landedPastContent) {
                const correctedPage = pageCurrent <= 0 ? 1 : Math.max(1, pageTotal - 2)
                const requireCurrentCorrection = () => {
                    if (!isCurrentCorrection()) {
                        throw new PaginatorDirectNavigationCancelled(
                            'deferredPastContentCorrectionSuperseded'
                        )
                    }
                }
                try {
                    await manabiRunPaginatorBoundary(
                        'paginator.display.correctPastContentPage.deferred',
                        { index, correctedPage, pageCurrent, pageTotal, landedPastContent },
                        () => this.#scrollToPage(
                            correctedPage,
                            'navigation',
                            undefined,
                            metrics,
                            requireCurrentCorrection
                        ),
                        { logReaderLoad }
                    )
                } catch (error) {
                    if (!(error instanceof PaginatorDirectNavigationCancelled)) {
                        throw error
                    }
                }
            }
        }
        if (typeof requestAnimationFrame === 'function') {
            requestAnimationFrame(() => requestAnimationFrame(() => void run()))
        } else {
            setTimeout(() => void run(), 0)
        }
    }
    #rectForAnchorNode(anchorNode, reason = 'anchor') {
        if (!anchorNode) return { rect: null, source: 'none' }
        if (anchorNode.nodeType === 1) {
            const rect = anchorNode.getBoundingClientRect?.()
            if (rect && rect.width > 0 && rect.height > 0) {
                return { rect, source: 'element-bounding' }
            }
        }
        if (reason !== 'selection' && typeof anchorNode.getBoundingClientRect === 'function') {
            const rect = anchorNode.getBoundingClientRect()
            if (rect && rect.width > 0 && rect.height > 0) {
                return { rect, source: 'range-bounding' }
            }
        }
        const rects = anchorNode.getClientRects?.()
        const rect = Array.from(rects ?? [])
            .find(r => r.width > 0 && r.height > 0) || rects?.[0]
        if (rect) return { rect, source: 'client-rects' }
        // A display:contents wrapper has no box of its own. Its first
        // rendered child can still locate a link or collapsed CFI.
        if (anchorNode.nodeType === 1 && anchorNode.ownerDocument?.createRange) {
            const contents = anchorNode.ownerDocument.createRange()
            contents.selectNodeContents(anchorNode)
            for (const childRect of contents.getClientRects()) {
                if (childRect.width > 0 && childRect.height > 0) {
                    return { rect: childRect, source: 'contents' }
                }
            }
        }
        return { rect: null, source: 'none' }
    }
    async #scrollToAnchor(anchor, reason = 'anchor', requireCurrent = null) {
        const startedAt = manabiPerfNow()
        requireCurrent?.()
        let rectSource = null;
        //        console.log('#scrollToAnchor0...', anchor)
        try {
            requireCurrent?.()
            const anchorNode = uncollapse(anchor)
            // if anchor is an element or a range
            if (anchorNode?.getBoundingClientRect || anchorNode?.getClientRects) {
                const anchorRect = this.#rectForAnchorNode(anchorNode, reason)
                const rect = anchorRect.rect
                rectSource = anchorRect.source
                if (!rect) {
                    // A hidden fragment cannot confirm a navigation. Reject it
                    // before replacing the reflow anchor or the displayed view.
                    if (requireCurrent) throw new PaginatorDirectNavigationCancelled('rendererDestinationUnavailable')
                    return
                }
                this.#anchor = anchor
                await this.#scrollToRect(rect, reason, requireCurrent)
                requireCurrent?.()
                return
            }
            // if anchor is a fraction
            this.#anchor = anchor
            const metrics = await this.pageMetrics()
            requireCurrent?.()
            if (this.scrolled) {
                await this.#scrollTo(
                    anchor * metrics.viewSize,
                    reason,
                    undefined,
                    metrics,
                    requireCurrent
                )
                requireCurrent?.()
                return
            }
            if (!metrics.pages) return
            const clampedAnchor = Math.max(0, Math.min(1, anchor))
            const textPages = Math.max(0, metrics.pages - 2)
            let targetPage
            if (metrics.pages <= 1) {
                targetPage = 0
            } else if (metrics.pages === 2) {
                targetPage = Math.round(clampedAnchor)
            } else {
                targetPage = Math.round(clampedAnchor * (textPages - 1)) + 1
            }
            if (!this.#isCacheWarmer && manabiPaginatorVerbosePageTurns()) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.scrollToAnchor.fractionTarget', this.#layoutMetricDiagnostics(metrics, {
                    reason,
                    anchor,
                    textPages,
                    targetPage,
                }))
            }
            await this.#scrollToPage(
                targetPage,
                reason,
                undefined,
                metrics,
                requireCurrent
            )
            requireCurrent?.()
        } finally {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.scrollToAnchor', startedAt, {
                cacheWarmer: this.#isCacheWarmer,
                index: this.#index,
                reason,
                anchorType: anchor instanceof Range ? 'range' : typeof anchor,
                rectSource,
                scrolled: this.scrolled,
            });
        }
    }
    async getVisibleRange() {
        if (this.#isCacheWarmer || !this.#view?.document) return null
        return await this.#getVisibleRange()
    }
    async #getVisibleRange() {
        //            console.log("getVisibleRange...")
        await this.#awaitDirection();
        const cacheKey = await this.#visibleRangeCacheKey()
        if (cacheKey && this.#visibleRangeCache?.doc === cacheKey.doc && this.#visibleRangeCache?.key === cacheKey.key) {
            return this.#cloneRange(this.#visibleRangeCache.range)
        }
        if (cacheKey && this.#visibleRangeInFlight?.doc === cacheKey.doc && this.#visibleRangeInFlight?.key === cacheKey.key) {
            const range = await this.#visibleRangeInFlight.promise
            return this.#cloneRange(range)
        }
        const cacheVersion = this.#visibleRangeCacheVersion
        const computeVisibleRange = async () => {
        //            console.log("getVisibleRange... await refreshElementVisibilityObserver..")
        return this.#rangeForVisibleSentinelIDs(await this.#getSentinelVisibilities())
        }
        const promise = computeVisibleRange()
        if (cacheKey) {
            this.#visibleRangeInFlight = {
                doc: cacheKey.doc,
                key: cacheKey.key,
                promise
            }
        }
        try {
            const range = await promise
            if (cacheKey && this.#visibleRangeCacheVersion === cacheVersion) {
                this.#visibleRangeCache = {
                    doc: cacheKey.doc,
                    key: cacheKey.key,
                    range
                }
            }
            return this.#cloneRange(range)
        } finally {
            if (cacheKey && this.#visibleRangeInFlight?.promise === promise) {
                this.#visibleRangeInFlight = null
            }
        }
    }
    async #afterScroll(reason, knownMetrics = null, requireCurrent = null) {
        requireCurrent?.()
        if (this.#isCacheWarmer) {
            return;
        }
        const shouldProbePageTurnVisibleSentinels =
            reason === 'page'
            && manabiDocumentIsProcessedEbook(this.#view?.document)
        const pageTurnVisibleSentinelIDs = shouldProbePageTurnVisibleSentinels
            ? this.#geometryVisibleSentinelIDs()
            : []
        const hasPageTurnVisibleSentinelRange = pageTurnVisibleSentinelIDs.length > 0
        const canUseMetricsOnlyRelocate =
            knownMetrics
            && (reason === 'navigation' || reason === 'anchor' || reason === 'page' || reason === 'blank-correction')
            && !hasPageTurnVisibleSentinelRange
        const range = canUseMetricsOnlyRelocate
            ? null
            : (hasPageTurnVisibleSentinelRange
                ? this.#rangeForVisibleSentinelIDs(pageTurnVisibleSentinelIDs)
                : await this.#getVisibleRange())
        requireCurrent?.()
        const visibleRangeRect = range?.getBoundingClientRect?.() ?? null
        const visibleRangeDiagnostics = {
            visibleRangeSource: canUseMetricsOnlyRelocate ? 'metrics-only' : (range ? (hasPageTurnVisibleSentinelRange ? 'page-sentinel-geometry-range' : 'range') : 'none'),
            visibleRangeCollapsed: range?.collapsed ?? null,
            visibleRangeRectLeft: visibleRangeRect ? manabiRound(visibleRangeRect.left, 2) : null,
            visibleRangeRectTop: visibleRangeRect ? manabiRound(visibleRangeRect.top, 2) : null,
            visibleRangeRectWidth: visibleRangeRect ? manabiRound(visibleRangeRect.width, 2) : null,
            visibleRangeRectHeight: visibleRangeRect ? manabiRound(visibleRangeRect.height, 2) : null,
            pageTurnSentinelProbeEnabled: shouldProbePageTurnVisibleSentinels,
            pageTurnSentinelRangeAvailable: hasPageTurnVisibleSentinelRange,
            visibleSentinelCount: pageTurnVisibleSentinelIDs.length,
            firstVisibleSentinelID: pageTurnVisibleSentinelIDs[0] ?? null,
            lastVisibleSentinelID: pageTurnVisibleSentinelIDs[pageTurnVisibleSentinelIDs.length - 1] ?? null,
            totalSentinelCount: this.#lastGeometryVisibleSentinelDiagnostics?.totalSentinelCount ?? null,
            measuredSentinelCount: this.#lastGeometryVisibleSentinelDiagnostics?.measuredSentinelCount ?? null,
            zeroAreaSentinelCount: this.#lastGeometryVisibleSentinelDiagnostics?.zeroAreaSentinelCount ?? null,
        }
        // A metrics-only page turn has no DOM range. A null anchor becomes
        // zero on the next expansion and jumps back to the chapter opening.
        const anchorRange = reason === 'page' && knownMetrics && !this.scrolled
            ? manabiPaginatorAnchorForLocalPage({
                localPage: knownMetrics.page - 1, textPageCount: knownMetrics.pages - 2,
            })
            : range
        // don't set new anchor if relocation was to scroll to anchor
        requireCurrent?.()
        if (reason !== 'selection' && reason !== 'navigation' && reason !== 'anchor')
            this.#anchor = anchorRange
        else this.#justAnchored = true
        if (reason === 'page' && knownMetrics?.page > 1 && !this.scrolled
            && this.#view.document?.caretRangeFromPoint) {
            // Resolve the text while this layout is still on screen. By the
            // resize callback, the iframe's cross-axis size has already changed.
            // Keep hit testing out of the synchronous page-turn path.
            const layout = this.#view.layout
            requestAnimationFrame(() => {
                if (!this.#destroyed && layout && layout === this.#view?.layout
                    && this.#anchor === anchorRange && !this.#snapshotPeekActive) {
                    this.#anchor = this.#reflowAnchor(knownMetrics)
                }
            })
        }

        const index = this.#index
        const logProgressInputs = payload => {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.relocate.progressInputs', payload);
            if (
                manabiPaginatorVerbosePageTurns()
                || payload.fraction < 0
                || payload.fraction > 1
            ) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.relocate.progressInputs', payload);
            }
        };
        const detail = {
            reason,
            range,
            index
        }
        // Layout-driven reanchoring can run while a section request is loading.
        // Only navigation-scoped scroll work may publish that request's receipt.
        const navigationOwner = typeof requireCurrent === 'function'
            ? this.#directNavigationOwner
            : null
        const relocationID = navigationOwner?.relocationID ?? null
        if (
            typeof relocationID === 'string'
            && relocationID.length > 0
            && (reason === 'navigation' || reason === 'selection' || reason === 'anchor')
        ) {
            detail.relocationID = relocationID
        }
        if (hasPageTurnVisibleSentinelRange) {
            detail.visibleSentinelIDs = pageTurnVisibleSentinelIDs
            detail.visibleRangeSource = 'page-sentinel-geometry-range'
        }
        if ((reason === 'page' || reason === 'navigation') && this.#pendingPageTurnDirection) {
            detail.pageTurnDirection = this.#pendingPageTurnDirection;
        }
        const metrics = knownMetrics || await this.pageMetrics()
        requireCurrent?.()
        if (this.scrolled) {
            detail.maxScrollFraction = maxScrollFraction(metrics)
            detail.fraction = metrics.viewSize > 0 ? metrics.start / metrics.viewSize : 0
            logProgressInputs(this.#layoutMetricDiagnostics(metrics, {
                reason,
                mode: 'scrolled',
                fraction: detail.fraction,
                ...visibleRangeDiagnostics,
            }));
        } else {
            const { page, pages } = metrics
            // Keep the page measurement paired with the position it describes.
            // A later renderer query can already be in another chapter.
            if (metrics.index === index && metrics.scrolled === false) {
                detail.pageNumber = page
                detail.pageCount = pages
                detail.scrolled = false
            }
            if (pages <= 2) {
                detail.fraction = 0;
                detail.size = 1;
                logProgressInputs(this.#layoutMetricDiagnostics(metrics, {
                    reason,
                    mode: 'paginated-degenerate',
                    fraction: detail.fraction,
                    size: detail.size,
                    ...visibleRangeDiagnostics,
                }));
                requireCurrent?.()
                this.#publishRelocation(detail, navigationOwner)
                requireCurrent?.()
                return
            }
            const headerVisibility = page > 1 ? 'visible' : 'hidden'
            requireCurrent?.()
            if (this.#header.style.visibility !== headerVisibility) {
                this.#header.style.visibility = headerVisibility
            }
            const contentPageCount = Math.max(1, pages - 2)
            detail.fraction = manabiClamp01((page - 1) / contentPageCount)
            detail.size = 1 / contentPageCount
            logProgressInputs(this.#layoutMetricDiagnostics(metrics, {
                reason,
                mode: 'paginated',
                fraction: detail.fraction,
                size: detail.size,
                ...visibleRangeDiagnostics,
            }));
        }

        const relocateSignature = JSON.stringify({
            index,
            reason,
            fraction: Number.isFinite(detail.fraction) ? Math.round(detail.fraction * 1_000_000) : null,
            size: Number.isFinite(detail.size) ? Math.round(detail.size * 1_000_000) : null,
            page: knownMetrics?.page ?? null,
            pages: knownMetrics?.pages ?? null,
        })
        if (this.#isLoading && this.#lastRelocateDispatchSignature === relocateSignature) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.relocate.skipDuplicate', {
                reason,
                index,
                fraction: detail.fraction,
                size: detail.size,
            })
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.relocate.skipDuplicate', {
                reason,
                index,
                fraction: Number.isFinite(detail.fraction) ? manabiRound(detail.fraction, 6) : null,
                size: Number.isFinite(detail.size) ? manabiRound(detail.size, 6) : null,
                page: knownMetrics?.page ?? null,
                pages: knownMetrics?.pages ?? null,
                pageTurnDirection: detail.pageTurnDirection ?? null,
                signature: relocateSignature,
            })
            return
        }
        requireCurrent?.()
        this.#lastRelocateDispatchSignature = relocateSignature
        this.#publishRelocation(detail, navigationOwner)
        requireCurrent?.()
    }
    #logicalDirectionForSwipeDelta(dx, input = 'touch') {
        if (dx === 0) return null;
        if (input === 'wheel') return horizontalWheelPageDelta(dx) < 0 ? 'backward' : 'forward';
        const swipedLeft = dx < 0;
        return this.bookDir === 'rtl'
            ? (swipedLeft ? 'backward' : 'forward')
            : (swipedLeft ? 'forward' : 'backward');
    }
    #chevronSideForLogicalDirection(logicalDirection) {
        if (logicalDirection === 'forward') {
            return this.bookDir === 'rtl' ? 'left' : 'right';
        }
        if (logicalDirection === 'backward') {
            return this.bookDir === 'rtl' ? 'right' : 'left';
        }
        return null;
    }
    #dispatchForegroundPageTurnActivity(logicalDirection, { input = 'touch', source = 'paginator' } = {}) {
        if (logicalDirection !== 'forward' && logicalDirection !== 'backward') return;
        if (manabiPaginatorVerbosePageTurns()) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.activity', {
                input,
                source,
                logicalDirection,
                chevronSide: this.#chevronSideForLogicalDirection(logicalDirection),
                isRTL: this.bookDir === 'rtl',
                index: this.#index,
                pendingPageTurnDirection: this.#pendingPageTurnDirection,
                isLoading: this.#isLoading,
                locked: this.#locked,
            });
        }
        this.dispatchEvent(new CustomEvent('foregroundPageTurnActivity', {
            bubbles: true,
            composed: true,
            detail: {
                input,
                source,
                logicalDirection,
                chevronSide: this.#chevronSideForLogicalDirection(logicalDirection),
                isRTL: this.bookDir === 'rtl',
            },
        }));
    }
    #readerLoadPageTurnSummary(metrics = null) {
        const container = this.#container;
        return {
            index: this.#index,
            pendingPageTurnDirection: this.#pendingPageTurnDirection,
            vertical: this.#vertical,
            rtl: this.#rtl,
            scrollTop: container ? manabiRound(container.scrollTop, 1) : null,
            page: metrics?.page ?? null,
            pages: metrics?.pages ?? null,
            start: metrics ? manabiRound(metrics.start, 1) : null,
            viewSize: metrics ? manabiRound(metrics.viewSize, 1) : null,
            metricsSource: metrics?.metricsSource ?? null,
        };
    }
    #updateSwipeChevron(dx, minSwipe, { input = 'touch' } = {}) {
        const progress = Math.min(1, Math.abs(dx) / minSwipe);
        const logicalDirection = this.#logicalDirectionForSwipeDelta(dx, input);
        const chevronSide = this.#chevronSideForLogicalDirection(logicalDirection);
        const leftOpacity = chevronSide === 'left' ? progress : 0;
        const rightOpacity = chevronSide === 'right' ? progress : 0;
        this.dispatchEvent(new CustomEvent('sideNavChevronOpacity', {
            bubbles: true,
            composed: true,
            detail: {
                leftOpacity,
                rightOpacity,
                source: 'paginator',
                reason: 'paginator.swipe.progress',
                input,
                dx,
                logicalDirection,
                chevronSide,
                isRTL: this.bookDir === 'rtl',
            }
        }));
        if (Math.abs(dx) > minSwipe) {
            this.dispatchEvent(new CustomEvent('sideNavChevronOpacity', {
                bubbles: true,
                composed: true,
                detail: {
                    leftOpacity: chevronSide === 'left' ? 1 : 0,
                    rightOpacity: chevronSide === 'right' ? 1 : 0,
                    source: 'paginator',
                    reason: 'paginator.swipe.threshold',
                    input,
                    logicalDirection,
                    chevronSide,
                    isRTL: this.bookDir === 'rtl',
                    fadeOutAfterFullOpacity: true,
                }
            }))
        }
    }
    async #reflowAfterRollback(view, lifecycleGeneration) {
        // Loading suppresses observer renders. A second resize can arrive
        // while the first layout is measuring or expanding the restored page.
        while (this.#view === view && this.#isLifecycleCurrent(lifecycleGeneration)) {
            const observed = this.#lastResizerRect
            try {
                // Only teardown can interrupt recovery. Later jumps must wait
                // for the restored chapter to have current page metrics.
                await this.#waitForNavigationBoundary(null,
                    () => this.renderIfContainerSizeChanged('display.rollback'),
                    { lifecycleGeneration })
            } catch (error) {
                // Preserve the navigation's cancellation or failure reason.
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.display.rollbackReflowFailed', {
                    error: error?.message ?? String(error),
                })
                return
            }
            if (observed === this.#lastResizerRect) return
        }
    }
    async #display(promise, navigationOwner = null) {
        const lifecycleGeneration = this.#lifecycleGeneration
        // A newer display attempt owns any deferred visual correction, even when
        // both requests target the same section and reuse the same iframe.
        const correctionSequence = ++this.#pastContentCorrectionSequence
        const requireCurrent = () => this.#requireNavigationCurrent(
            navigationOwner,
            lifecycleGeneration
        )
        requireCurrent()
        this.#suspendOnExpandAnchor = false
        this.#cancelSlidePreviewPrewarm()
        this.#settledSlideMetrics = null
        this.#lastDisplaySettlePromise = null
        this.#setLoading(true, 'display.start')
        const displayStartedAt = manabiPerfNow();
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.display.start', {
            cacheWarmer: this.#isCacheWarmer,
        });
        let displayIndex = null;
        let displayAnchorKind = null;
        let displayError = null
        let previousIndexForRollback = null
        let previousViewForRollback = null
        let previousViewCollapsedStyle = null
        let previousContainerScroll = null
        const previousAnchorForRollback = this.#anchor
        const previousDirectionForRollback = {
            vertical: this.#vertical,
            verticalRTL: this.#verticalRTL,
            rtl: this.#rtl,
            topVerticalClass: this.#top?.classList?.contains?.('vertical') === true,
            verticalGrid: this.#top?.classList?.contains?.('mnb-vertical-paginated') === true,
            hostDir: this.getAttribute('dir'),
            topMargin: this.#topMargin,
            bottomMargin: this.#bottomMargin,
            renderSize: this.#lastRenderContainerSize,
            typographySignature: this.#lastTypographyRenderSignature,
        }
        let stagedView = null
        let visibleCommitCompleted = false
        const shouldLogReaderLoad = manabiShouldLogPaginatorReaderLoad(this.#isCacheWarmer)
        if (!this.#isCacheWarmer) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.start', {
                displayIndex,
            }))
        }
        try {
            requireCurrent()
            const {
                index,
                src,
                anchor,
                localPage,
                onLoad,
                select
            } = await this.#waitForNavigationBoundary(
                navigationOwner,
                () => manabiRunPaginatorBoundary(
                    'paginator.display.input',
                    {
                        cacheWarmer: this.#isCacheWarmer,
                    },
                    () => promise,
                    { logReaderLoad: shouldLogReaderLoad }
                )
            )
        requireCurrent()
        displayIndex = index
        displayAnchorKind = Number.isFinite(localPage)
            ? 'localPage'
            : (typeof anchor === 'function'
            ? 'function'
            : (anchor instanceof Range ? 'range' : typeof anchor))
        if (shouldLogReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.promiseResolved', {
                index,
                hasSrc: !!src,
                anchorKind: displayAnchorKind,
                src,
            });
        }
        if (!this.#isCacheWarmer) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.inputResolved', {
                targetIndex: index,
                currentIndex: this.#index,
                hasSrc: !!src,
                anchorKind: displayAnchorKind,
                localPage: Number.isFinite(localPage) ? localPage : null,
                hasAnchor: !!anchor,
            }))
        }
        const previousIndex = this.#index
        previousIndexForRollback = previousIndex
        previousViewForRollback = this.#view
        requireCurrent()
        this.#index = index
        this.#lastRelocateDispatchSignature = null
        const hasFocus = this.#view?.document?.hasFocus?.()
        let hiddenOldViewForSectionSwap = false
        let previousViewForSectionSwap = null
        if (src) {
            let loadingView = null
            const afterLoad = async (doc) => {
                requireCurrent()
                const detail = {
                    doc,
                    location: doc?.location?.href || src,
                    index,
                }
                if (loadingView) this.#rememberViewDocument(loadingView, detail)
                if (this.#isCacheWarmer) {
                    await onLoad?.(detail)
                } else {
                    if (doc.head) {
                        await this.#installStyleElementsForDocument(doc)
                        this.#applyStylesToDocument(doc)
                    }
                    await onLoad?.(detail)
                }
                requireCurrent()
            }

            if (this.#isCacheWarmer) {
                const response = await this.#waitForNavigationBoundary(
                    navigationOwner,
                    () => manabiRunPaginatorBoundary(
                        'paginator.display.cacheWarmer.fetch',
                        { index, src, cacheWarmer: true },
                        () => fetch(src),
                        { logReaderLoad: shouldLogReaderLoad }
                    ),
                    { lifecycleGeneration }
                )
                requireCurrent()
                const text = await this.#waitForNavigationBoundary(
                    navigationOwner,
                    () => manabiRunPaginatorBoundary(
                        'paginator.display.cacheWarmer.text',
                        { index, src, cacheWarmer: true },
                        () => response.text(),
                        { logReaderLoad: shouldLogReaderLoad }
                    ),
                    { lifecycleGeneration }
                )
                requireCurrent()
                const contentType = response.headers.get('content-type') || ''
                const parserType = /xml|xhtml/i.test(contentType)
                    ? 'application/xhtml+xml'
                    : 'text/html'
                const doc = new DOMParser().parseFromString(text, parserType)
                await this.#waitForNavigationBoundary(
                    navigationOwner,
                    () => manabiRunPaginatorBoundary(
                        'paginator.display.cacheWarmer.afterLoad',
                        { index, src, cacheWarmer: true, parserType },
                        () => afterLoad(doc),
                        { logReaderLoad: shouldLogReaderLoad }
                    ),
                    { lifecycleGeneration }
                )
                requireCurrent()
            } else {
                this.#skipTouchEndOpacity = true
                this.#suspendOnExpandAnchor = true

                this.#cachedSizes = null
                this.#cachedVerticalPaginatedSizes = null
                this.#sizesPromise = null
                this.#viewSizePromise = null
                this.#cachedStart = null
                this.#invalidateVisibleRangeCache()
                const previousView = this.#view
                const replacingLoadedDocument = previousIndex !== index && !!previousView?.document?.body
                const view = this.#createView({ replacement: replacingLoadedDocument })
                loadingView = view
                stagedView = view
                const beforeRender = this.#beforeRender.bind(this)
                if (replacingLoadedDocument) {
                    hiddenOldViewForSectionSwap = true
                    previousViewForSectionSwap = previousView
                    // Loading a different writing mode or collapsing the old
                    // iframe can clamp the container's scroll offset to zero.
                    previousViewCollapsedStyle = previousView.element.getAttribute('style')
                    previousContainerScroll = {
                        left: this.#container.scrollLeft,
                        top: this.#container.scrollTop,
                    }
                    Object.assign(view.element.style, {
                        position: 'absolute',
                        inset: '0',
                        visibility: 'hidden',
                        pointerEvents: 'none',
                        zIndex: '-1',
                    })
                    if (!this.#isCacheWarmer) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.prepareReplacementView', {
                        targetIndex: index,
                        previousIndex,
                        previousDocumentSubpath: manabiReaderLoadSubpathFromURL(previousView?.document?.location?.href),
                        targetHref: this.sections?.[index]?.href ?? this.sections?.[index]?.id ?? null,
                        previousViewVisible: previousView?.element ? getComputedStyle(previousView.element).visibility !== 'hidden' : null,
                        replacementViewHidden: getComputedStyle(view.element).visibility === 'hidden',
                        anchorKind: displayAnchorKind,
                    }))
                    }
                }

                if (shouldLogReaderLoad) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.viewLoad.start', {
                        index,
                        src,
                    });
                }
                if (!this.#isCacheWarmer) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.beforeViewLoad', {
                        targetIndex: index,
                        currentIndex: this.#index,
                        replacingExistingView: !!previousView,
                        previousViewHasBody: !!previousView?.document?.body,
                        anchorKind: displayAnchorKind,
                    }))
                }
                if (previousView?.document?.body) {
                    const beforeLoadVisualSnapshot = this.#mediaVisualDiagnostics(this.#pageMetricsCache, {
                        phase: 'beforeViewLoad',
                        targetIndex: index,
                        targetHref: this.sections?.[index]?.href ?? this.sections?.[index]?.id ?? null,
                        previousIndex,
                        previousDocumentSubpath: manabiReaderLoadSubpathFromURL(previousView?.document?.location?.href),
                        staleDocumentSnapshot: previousIndex !== index,
                        currentIndex: this.#index,
                        anchorKind: displayAnchorKind,
                    })
                    if (this.#shouldLogMediaVisualDiagnostics(beforeLoadVisualSnapshot, { crossedSection: index !== this.#index, displayBoundary: true })) {
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.visualSnapshot', beforeLoadVisualSnapshot)
                        if (!beforeLoadVisualSnapshot?.staleDocumentSnapshot) {
                            this.#scheduleMediaVisualFollowUp(beforeLoadVisualSnapshot, {
                                reason: 'beforeViewLoad',
                                phase: 'display',
                                crossedSection: index !== this.#index,
                                displayBoundary: true,
                            })
                        }
                    }
                }
                globalThis.manabiApplyChromeInsets?.(null, 'paginator.display.beforeViewLoad')
                // Resolve final host dimensions while the processed section and
                // iframe load. This must run after chrome insets are applied;
                // measuring before that point captures the transient shorter stage
                // and is invalidated before #beforeRender.
                const containerSizeWarmupStartedAt = manabiPerfNow()
                void this.sizes().then(size => {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.display.containerSizeWarmup', containerSizeWarmupStartedAt, {
                        width: size?.width ?? null,
                        height: size?.height ?? null,
                        cacheWarmer: this.#isCacheWarmer,
                    }, 0)
                })
                await this.#waitForNavigationBoundary(
                    navigationOwner,
                    () => view.load(src, afterLoad, beforeRender),
                    { lifecycleGeneration }
                )
                requireCurrent()
                if (hiddenOldViewForSectionSwap) {
                    // Collapse the outgoing chapter out of layout flow without
                    // detaching its <iframe> (removing an iframe tears down its
                    // WebKit browsing context and breaks pre-commit rollback).
                    const prevEl = previousViewForSectionSwap?.element
                    if (prevEl) {
                        Object.assign(prevEl.style, {
                            position: 'absolute',
                            inset: '0',
                            width: '0px',
                            height: '0px',
                            overflow: 'hidden',
                            visibility: 'hidden',
                            pointerEvents: 'none',
                            zIndex: '-2',
                        })
                    }
                    if (this.#container) {
                        this.#container.scrollLeft = 0
                        this.#container.scrollTop = 0
                    }
                    this.#commitView(view)
                    // Keep incoming view in normal flow with visibility intact so
                    // scrollToAnchor never clamps and relocate's visibility check
                    // does not treat the newly committed document as hidden.
                    view.element.style.opacity = '0'
                    view.element.style.pointerEvents = 'none'
                } else {
                    this.#commitView(view)
                }
                if (shouldLogReaderLoad) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.viewLoad.finish', {
                        index,
                        src,
                    });
                }
                if (!this.#isCacheWarmer) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.afterViewLoad', {
                        targetIndex: index,
                        currentIndex: this.#index,
                        anchorKind: displayAnchorKind,
                        elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
                    }))
                }
                this.#installMediaVisualEventDiagnostics('display.viewLoad.finish')

                // Reset chevrons when loading new section
                document.dispatchEvent(new CustomEvent('resetSideNavChevrons', {
                    detail: {
                        source: 'paginator',
                        reason: 'paginator.display-new-section',
                    },
                }));
                //            this.dispatchEvent(new CustomEvent('create-overlayer', {
                //            this.dispatchEvent(new CustomEvent('create-overlayer', {
                //                detail: {
                //                    doc: view.document, index,
                //                    attach: overlayer => view.overlayer = overlayer,
                //                },
                //            }))
                //                this.style.display = 'block'
            }
        }
        const scrollToAnchorStartedAt = manabiPerfNow();
        if (shouldLogReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.scrollToAnchor.start', {
                index,
                anchorKind: displayAnchorKind,
            });
        }
        if (!this.#isCacheWarmer) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.beforeScrollToAnchor', {
                targetIndex: index,
                currentIndex: this.#index,
                anchorKind: displayAnchorKind,
                localPage: Number.isFinite(localPage) ? localPage : null,
            }))
        }
        requireCurrent()
        const resolvedAnchor = (typeof anchor === 'function' ?
            anchor(this.#view.document) : anchor) ?? 0
        const normalizedLocalPage = Number.isFinite(localPage)
            ? Math.max(0, Math.round(localPage))
            : null
        if (normalizedLocalPage !== null) {
            const metrics = await this.#waitForNavigationBoundary(
                navigationOwner,
                () => this.pageMetrics(),
                { lifecycleGeneration }
            )
            requireCurrent()
            const textPageCount = Math.max(1, metrics.pages - 2)
            const targetPage = Math.min(textPageCount - 1, normalizedLocalPage) + 1
            const targetLocalPage = Math.max(0, targetPage - 1)
            this.#anchor = manabiPaginatorAnchorForLocalPage({
                localPage: targetLocalPage,
                textPageCount,
            })
            if (shouldLogReaderLoad) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.localPage.anchorStored', {
                    index,
                    localPage: normalizedLocalPage,
                    targetLocalPage,
                    textPageCount,
                    anchor: this.#anchor,
                });
            }
            const targetStart = metrics.size * (this.#rtl ? -targetPage : targetPage)
            const alreadyAtTargetPage =
                Math.abs((metrics.start ?? 0) - Math.abs(targetStart)) < 0.5
                && metrics.page === targetPage
            if (alreadyAtTargetPage) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.display.localPage.skipSamePage', {
                    index,
                    targetPage,
                    currentPage: metrics.page,
                    start: metrics.start,
                    size: metrics.size,
                    pages: metrics.pages,
                })
                await this.#waitForNavigationBoundary(
                    navigationOwner,
                    () => this.#afterScroll('navigation', metrics, requireCurrent),
                    { lifecycleGeneration }
                )
            } else {
                await this.#waitForNavigationBoundary(
                    navigationOwner,
                    () => this.#scrollToPage(
                        targetPage,
                        'navigation',
                        undefined,
                        metrics,
                        requireCurrent
                    ),
                    { lifecycleGeneration }
                )
            }
        } else {
            await this.#waitForNavigationBoundary(
                navigationOwner,
                () => this.scrollToAnchor(resolvedAnchor, select, requireCurrent),
                { lifecycleGeneration }
            )
        }
        requireCurrent()
        if (shouldLogReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.scrollToAnchor.finish', {
                index,
                anchorKind: displayAnchorKind,
                elapsedMs: manabiRound(manabiPerfNow() - scrollToAnchorStartedAt, 1),
            });
        }
        if (!this.#isCacheWarmer) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.afterScrollToAnchor', {
                targetIndex: index,
                currentIndex: this.#index,
                anchorKind: displayAnchorKind,
                scrollElapsedMs: manabiRound(manabiPerfNow() - scrollToAnchorStartedAt, 1),
                elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
            }))
        }
        // An anchor without layout geometry can finish scrolling without
        // relocating. Roll back before revealing or unloading either view.
        if (navigationOwner?.endcap && !navigationOwner.endcapRelocation) {
            throw new PaginatorDirectNavigationCancelled('rendererDestinationUnavailable')
        }
        this.#suspendOnExpandAnchor = false
        if (hasFocus) this.focusView()
        if (hiddenOldViewForSectionSwap && this.#view?.element) {
            requireCurrent()
            Object.assign(this.#view.element.style, {
                position: 'relative',
                inset: '',
                visibility: '',
                opacity: '',
                pointerEvents: '',
                zIndex: '',
            })
            if (previousViewForSectionSwap && previousViewForSectionSwap !== this.#view) {
                this.#unloadViewDocument(
                    previousViewForSectionSwap,
                    'paginator.display.replaced'
                )
                previousViewForSectionSwap.destroy()
                previousViewForSectionSwap.element.remove()
            }
            if (!this.#isCacheWarmer) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.revealNewView', {
                    targetIndex: index,
                    previousIndex,
                    anchorKind: displayAnchorKind,
                    elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
                }))
            }
        }
        if (!this.#isCacheWarmer && this.style.visibility === 'hidden') {
            this.style.visibility = 'visible'
        }
        requireCurrent()
        visibleCommitCompleted = true
        this.#commitViewDocument(this.#view, requireCurrent)
        requireCurrent()
        const endcap = navigationOwner?.endcap
        if (endcap) {
            if (this.bookEndcap !== endcap) throw new PaginatorDirectNavigationCancelled()
            endcap.leave({ restoreFocus: false })
            requireCurrent()
            if (this.bookEndcap?.visible) throw new PaginatorDirectNavigationCancelled()
            this.#publishRelocation(navigationOwner.endcapRelocation)
            requireCurrent()
        }
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.display.didDisplay.dispatch', {
            index,
            anchorKind: displayAnchorKind,
            cacheWarmer: this.#isCacheWarmer,
        });
        if (!this.#isCacheWarmer) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.beforeDidDisplay', {
                targetIndex: index,
                currentIndex: this.#index,
                anchorKind: displayAnchorKind,
                elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
            }))
        }
        const displayVisualSnapshot = this.#mediaVisualDiagnostics(this.#pageMetricsCache, {
            phase: 'afterScrollBeforeDidDisplay',
            targetIndex: index,
            currentIndex: this.#index,
            anchorKind: displayAnchorKind,
            elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
        })
        if (this.#shouldLogMediaVisualDiagnostics(displayVisualSnapshot, { displayBoundary: true })) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.visualSnapshot', displayVisualSnapshot)
            this.#scheduleMediaVisualFollowUp(displayVisualSnapshot, {
                reason: 'afterScrollBeforeDidDisplay',
                phase: 'display',
                displayBoundary: true,
            })
        }
        const settlePromises = []
        this.dispatchEvent(new CustomEvent('didDisplay', {
            detail: {
                waitUntil: promise => {
                    if (promise && typeof promise.then === 'function') {
                        settlePromises.push(Promise.resolve(promise).catch(() => undefined))
                    }
                },
            },
        }))
        if (settlePromises.length > 0) {
            let settleTimer
            this.#lastDisplaySettlePromise = Promise.race([
                Promise.all(settlePromises),
                new Promise(resolve => {
                    settleTimer = setTimeout(resolve, MANABI_DISPLAY_SETTLE_COVER_TIMEOUT_MS)
                    settleTimer?.unref?.()
                }),
            ]).finally(() => clearTimeout(settleTimer))
        } else {
            this.#lastDisplaySettlePromise = null
        }
        requireCurrent()
        this.#scheduleSlidePreviewPrewarm()
        this.#schedulePastContentCorrection({
            index,
            anchor: normalizedLocalPage !== null ? null : resolvedAnchor,
            anchorKind: displayAnchorKind,
            logReaderLoad: shouldLogReaderLoad,
            correctionSequence,
            lifecycleGeneration,
        })
        if (shouldLogReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.didDisplay.dispatched', {
                index,
                anchorKind: displayAnchorKind,
            });
        }
        if (!this.#isCacheWarmer) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.didDisplayDispatched', {
                targetIndex: index,
                currentIndex: this.#index,
                anchorKind: displayAnchorKind,
                elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
            }))
        }
        } catch (error) {
            displayError = error
            if (!visibleCommitCompleted) {
                if (stagedView && stagedView !== previousViewForRollback) {
                    this.#discardView(stagedView, {
                        allowCurrent: true,
                        replacementView: previousViewForRollback,
                        reason: 'paginator.display.precommit-failed',
                    })
                }
                if (previousViewForRollback?.element && previousViewCollapsedStyle !== null) {
                    previousViewForRollback.element.setAttribute('style', previousViewCollapsedStyle)
                } else if (previousViewForRollback?.element && previousContainerScroll !== null) {
                    previousViewForRollback.element.removeAttribute('style')
                }
                if (previousDirectionForRollback && previousViewForRollback) {
                    this.#anchor = previousAnchorForRollback
                    this.#vertical = previousDirectionForRollback.vertical
                    this.#verticalRTL = previousDirectionForRollback.verticalRTL
                    this.#rtl = previousDirectionForRollback.rtl
                    this.#top?.classList?.toggle?.('vertical', previousDirectionForRollback.topVerticalClass)
                    // Restore the grid and host direction first. Otherwise the
                    // destination's scroll axis or RTL sign can clamp the saved offset.
                    this.#top?.classList?.toggle?.('mnb-vertical-paginated', previousDirectionForRollback.verticalGrid)
                    if (previousDirectionForRollback.hostDir != null) {
                        this.setAttribute('dir', previousDirectionForRollback.hostDir)
                    } else {
                        this.removeAttribute('dir')
                    }
                    this.#topMargin = previousDirectionForRollback.topMargin
                    this.#bottomMargin = previousDirectionForRollback.bottomMargin
                    this.#lastRenderContainerSize = previousDirectionForRollback.renderSize
                    this.#lastTypographyRenderSignature = previousDirectionForRollback.typographySignature
                }
                if (previousContainerScroll && this.#container) {
                    this.#cachedSizes = this.#cachedVerticalPaginatedSizes = null
                    this.#sizesPromise = this.#viewSizePromise = null
                    this.#container.scrollLeft = previousContainerScroll.left
                    this.#container.scrollTop = previousContainerScroll.top
                    this.#cachedStart = null
                    this.#invalidateVisibleRangeCache()
                }
                if (
                    Number.isInteger(previousIndexForRollback)
                    && this.#index === displayIndex
                ) {
                    this.#index = previousIndexForRollback
                }
                if (previousViewForRollback && this.#view === previousViewForRollback
                    && this.#isLifecycleCurrent(lifecycleGeneration)) {
                    this.#suspendOnExpandAnchor = false
                    await this.#reflowAfterRollback(previousViewForRollback, lifecycleGeneration)
                }
            }
            if (shouldLogReaderLoad) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.error', {
                    index: displayIndex,
                    anchorKind: displayAnchorKind,
                    error: error?.message || String(error),
                });
            }
            if (!this.#isCacheWarmer) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.error', {
                    targetIndex: displayIndex,
                    anchorKind: displayAnchorKind,
                    error: error?.message || String(error),
                    elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
                }))
            }
            throw error
        } finally {
            this.#suspendOnExpandAnchor = false
            this.#setLoading(false, displayError ? 'display.error.finally' : 'display.complete.finally')
            if (!this.#isCacheWarmer) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.display.lifecycle', this.#displayLifecycleDiagnostics('display.finally', {
                    targetIndex: displayIndex,
                    anchorKind: displayAnchorKind,
                    error: displayError?.message ?? null,
                    elapsedMs: manabiRound(manabiPerfNow() - displayStartedAt, 1),
                }))
            }
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.display', displayStartedAt, {
                cacheWarmer: this.#isCacheWarmer,
                index: displayIndex,
                anchorKind: displayAnchorKind,
                error: displayError?.message,
            });
        }
    }
    #canGoToIndex(index) {
        return index >= 0 && index <= this.sections.length - 1
    }
    async #goTo({
        index,
        anchor,
        localPage,
        select,
        chapterTurn = null,
    }, navigationOwner = null) {
        this.clearLiveSlideJumpTarget()
        if (this.#snapshotPeekActive) {
            this.endSnapshotPeek({ keepSuppressedUntilCleared: false, skipScrollRestore: true })
        }
        const lifecycleGeneration = navigationOwner?.lifecycleGeneration
            ?? this.#lifecycleGeneration
        const goToStartedAt = manabiPerfNow();
        const currentIndex = this.#index;
        const willLoadNewIndex = index !== this.#index;
        const anchorKind = Number.isFinite(localPage)
            ? 'localPage'
            : (typeof anchor === 'function'
            ? 'function'
            : (anchor instanceof Range ? 'range' : typeof anchor));
        const shouldLogReaderLoad = manabiShouldLogPaginatorReaderLoad(this.#isCacheWarmer);
        if (shouldLogReaderLoad) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.goTo.start', {
                fromIndex: currentIndex,
                toIndex: index,
                sectionID: this.sections?.[index]?.id ?? null,
                willLoadNewIndex,
                anchorKind,
            });
        }
        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.goTo.start', {
            cacheWarmer: this.#isCacheWarmer,
            fromIndex: currentIndex,
            toIndex: index,
            willLoadNewIndex,
            anchorKind,
            select: !!select,
        });
        let dispatchedGoTo = false
        try {
            this.#requireNavigationCurrent(navigationOwner, lifecycleGeneration)
            if (!willLoadNewIndex && anchor == null && !Number.isFinite(localPage) && !select
                && !navigationOwner?.endcap) {
                return false
            }
            dispatchedGoTo = true
            this.dispatchEvent(new CustomEvent('goTo', {
                detail: {
                    willLoadNewIndex: willLoadNewIndex,
                    index,
                    currentIndex,
                    anchorKind,
                    select: !!select,
                },
            }))
            if (!willLoadNewIndex) {
                await this.#display({
                    index,
                    anchor,
                    localPage,
                    select
                }, navigationOwner)
            } else {
                if (MANABI_ENABLE_SIMPLIFIED_SECTION_LOADING) {
                    const oldIndex = this.#index
                    const onLoad = async (detail) => {
                        this.dispatchEvent(new CustomEvent('load', {
                            detail
                        }))
                    }
                    if (shouldLogReaderLoad) {
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.section.load.simplified', {
                            index,
                            sectionID: this.sections?.[index]?.id ?? null,
                        });
                    }
                    let loadedReference = null
                    try {
                        const section = this.sections[index]
                        if (chapterTurn) {
                            loadedReference = await this.#claimChapterLoad(chapterTurn, index, section)
                            this.#requireNavigationCurrent(navigationOwner, lifecycleGeneration)
                        }
                        loadedReference ??= await this.#loadOwnedSectionReference(section, navigationOwner)
                        await this.#display({
                            index,
                            src: loadedReference.src,
                            anchor,
                            localPage,
                            onLoad,
                            select,
                        }, navigationOwner)
                        loadedReference.transfer()
                        this.sections[oldIndex]?.unload?.()
                        return true
                    } catch (error) {
                        loadedReference?.release?.()
                        throw error
                    }
                }
                let prefetchEntry = null
                let usedPrefetchPromise = false
                if (MANABI_ENABLE_PREFETCH_WAIT_FOR_IN_FLIGHT) {
                    prefetchEntry = await this.#waitForNavigationBoundary(
                        navigationOwner,
                        () => manabiRunPaginatorBoundary(
                            'paginator.prefetch.wait',
                            {
                                index,
                                sectionID: this.sections?.[index]?.id ?? null,
                            },
                            () => this.#waitForNeighborPrefetch(index),
                            { logReaderLoad: shouldLogReaderLoad }
                        ),
                        { lifecycleGeneration }
                    )
                }

                const oldIndex = this.#index
                const onLoad = async (detail) => {
                    this.dispatchEvent(new CustomEvent('load', {
                        detail
                    }))
                }

                try {
                    let sectionLoadPromise;
                    if (
                        MANABI_ENABLE_PREFETCH_PROMISE_REUSE
                        && prefetchEntry?.promise
                        && this.#prefetchCache.get(index) === prefetchEntry
                    ) {
                        usedPrefetchPromise = true;
                        MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMark('paginator.section.load.prefetchReuse', {
                            index,
                            sectionID: this.sections?.[index]?.id ?? null,
                        });
                        if (shouldLogReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.section.load.prefetchReuse', {
                                index,
                                sectionID: this.sections?.[index]?.id ?? null,
                            });
                        }
                        sectionLoadPromise = prefetchEntry.promise;
                    } else {
                        if (shouldLogReaderLoad) {
                            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.section.load.start', {
                                index,
                                sectionID: this.sections?.[index]?.id ?? null,
                            });
                        }
                        sectionLoadPromise = this.sections[index].load()
                            .then(src => {
                                if (shouldLogReaderLoad) {
                                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.section.load.finish', {
                                        index,
                                        sectionID: this.sections?.[index]?.id ?? null,
                                        src,
                                    });
                                }
                                return src
                            })
                            .catch(error => {
                                if (shouldLogReaderLoad) {
                                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.section.load.error', {
                                        index,
                                        sectionID: this.sections?.[index]?.id ?? null,
                                        error: error?.message || String(error),
                                    });
                                }
                                throw error
                            });
                    }
                    await this.#display(Promise.resolve(sectionLoadPromise)
                        .then(src => ({
                            index,
                            src,
                            anchor,
                            localPage,
                            onLoad,
                            select
                        }))
                        .catch(error => {
                            throw error
                        }), navigationOwner);
                    this.sections[oldIndex]?.unload?.()
                } catch (error) {
                    throw error;
                } finally {
                    if (prefetchEntry) {
                        if (usedPrefetchPromise) this.#consumeNeighborPrefetch(index, prefetchEntry)
                        else this.#releaseNeighborPrefetch(index, prefetchEntry)
                    }
                }
                this.#scheduleNeighborPrefetch(
                    'section-display',
                    MANABI_NEIGHBOR_PREFETCH_AFTER_SECTION_DISPLAY_DELAY_MS
                )
            }
            return true
        } catch (error) {
            if (dispatchedGoTo) {
                this.dispatchEvent(new CustomEvent('goToFailed', {
                    detail: {
                        index,
                        currentIndex,
                        willLoadNewIndex,
                        error,
                        cancelled: error instanceof PaginatorDirectNavigationCancelled,
                        reason: error?.reason ?? error?.message ?? String(error),
                    },
                }))
            }
            throw error
        } finally {
            if (shouldLogReaderLoad) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.goTo.finish', {
                    fromIndex: currentIndex,
                    toIndex: index,
                    sectionID: this.sections?.[index]?.id ?? null,
                    willLoadNewIndex,
                    anchorKind,
                });
            }
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.goTo', goToStartedAt, {
                cacheWarmer: this.#isCacheWarmer,
                fromIndex: currentIndex,
                toIndex: index,
                willLoadNewIndex,
                anchorKind,
                select: !!select,
            });
        }
    }
    #cancelDirectNavigation(owner, reason = 'rendererNavigationSuperseded') {
        if (!owner || owner.cancelled || owner.finished) return false
        owner.cancelled = true
        owner.reason = reason
        for (const listener of [...owner.cancellationListeners]) {
            try { listener(reason) } catch (_error) {}
        }
        owner.cancellationListeners.clear()
        return true
    }
    #beginDirectNavigation(options = {}) {
        const previousOwner = this.#directNavigationOwner
        if (
            options.ignoreIfNavigationInFlight === true
            && previousOwner
        ) {
            return null
        }
        this.#cancelDirectNavigation(previousOwner, 'rendererNavigationSuperseded')
        let resolveSettled
        const settled = new Promise(resolve => { resolveSettled = resolve })
        const relocationID = typeof options.relocationID === 'string'
            && options.relocationID.length > 0
            ? options.relocationID
            : null
        const owner = {
            id: ++this.#directNavigationSequence,
            lifecycleGeneration: this.#lifecycleGeneration,
            relocationID,
            endcap: null,
            endcapRelocation: null,
            predecessorSettled: previousOwner?.settled ?? Promise.resolve(),
            settled,
            resolveSettled,
            cancellationListeners: new Set(),
            cancelled: false,
            finished: false,
            reason: null,
        }
        this.#directNavigationOwner = owner
        return owner
    }
    #finishDirectNavigation(owner) {
        if (!owner || owner.finished) return false
        owner.finished = true
        owner.cancellationListeners.clear()
        // A cancelled request can finish before its predecessor has restored
        // the displayed chapter. Keep later jumps behind that rollback too.
        owner.resolveSettled?.(owner.predecessorSettled)
        owner.resolveSettled = null
        if (this.#directNavigationOwner === owner) {
            this.#directNavigationOwner = null
        }
        return true
    }
    #isDirectNavigationCurrent(owner) {
        return !!owner
            && !owner.cancelled
            && !owner.finished
            && this.#isLifecycleCurrent(owner.lifecycleGeneration)
            && this.#directNavigationOwner === owner
    }
    #requireDirectNavigation(owner) {
        if (owner && !this.#isDirectNavigationCurrent(owner)) {
            throw new PaginatorDirectNavigationCancelled(
                owner.reason ?? 'rendererNavigationSuperseded'
            )
        }
    }
    #requireNavigationCurrent(owner, lifecycleGeneration) {
        this.#requireLifecycleCurrent(lifecycleGeneration)
        this.#requireDirectNavigation(owner)
    }
    async #waitForNavigationBoundary(owner, operation, {
        cleanupLateValue,
        lifecycleGeneration = owner?.lifecycleGeneration ?? this.#lifecycleGeneration,
    } = {}) {
        this.#requireNavigationCurrent(owner, lifecycleGeneration)
        const operationPromise = Promise.resolve().then(() => {
            this.#requireNavigationCurrent(owner, lifecycleGeneration)
            return typeof operation === 'function' ? operation() : operation
        })
        let directCancelListener
        let lifecycleRegistration
        const cancellation = new Promise(resolve => {
            const cancel = reason => resolve({ type: 'cancelled', reason })
            lifecycleRegistration = {
                generation: lifecycleGeneration,
                listener: cancel,
            }
            this.#lifecycleCancellationListeners.add(lifecycleRegistration)
            if (owner) {
                directCancelListener = cancel
                owner.cancellationListeners.add(directCancelListener)
            }
            if (!this.#isLifecycleCurrent(lifecycleGeneration)) {
                cancel('rendererDestroyed')
            } else if (owner?.cancelled) {
                cancel(owner.reason ?? 'rendererNavigationSuperseded')
            }
        })
        const outcomePromise = operationPromise.then(
            value => ({ type: 'value', value }),
            error => ({ type: 'error', error })
        )
        const outcome = await Promise.race([outcomePromise, cancellation])
        if (directCancelListener) {
            owner?.cancellationListeners.delete(directCancelListener)
        }
        if (lifecycleRegistration) {
            this.#lifecycleCancellationListeners.delete(lifecycleRegistration)
        }
        if (outcome.type === 'cancelled') {
            if (typeof cleanupLateValue === 'function') {
                void outcomePromise.then(lateOutcome => {
                    if (lateOutcome.type === 'value') cleanupLateValue(lateOutcome.value)
                }).catch(() => undefined)
            } else {
                void outcomePromise.catch(() => undefined)
            }
            throw new PaginatorDirectNavigationCancelled(outcome.reason)
        }
        if (outcome.type === 'error') throw outcome.error
        try {
            this.#requireNavigationCurrent(owner, lifecycleGeneration)
        } catch (error) {
            cleanupLateValue?.(outcome.value)
            throw error
        }
        return outcome.value
    }
    get navigationInFlight() {
        return this.#locked || this.#directNavigationOwner !== null
    }
    async goTo(target, options = {}) {
        const signal = options?.signal
        if (signal?.aborted) return rendererNavigationNotOwned('rendererNavigationAborted')
        this.#cancelSlideInteraction()
        if (signal?.aborted) return rendererNavigationNotOwned('rendererNavigationAborted')
        if (this.#destroyed || this.#locked) {
            return rendererNavigationNotOwned('rendererNavigationInFlight')
        }
        const owner = this.#beginDirectNavigation(options)
        if (!owner) return rendererNavigationNotOwned('rendererNavigationInFlight')
        const onAbort = () => this.#cancelDirectNavigation(owner, 'rendererNavigationAborted')
        signal?.addEventListener('abort', onAbort, { once: true })
        try {
            // Starting an owner can synchronously cancel a predecessor.
            if (signal?.aborted) onAbort()
            await this.#waitForNavigationBoundary(owner, owner.predecessorSettled)
            const resolved = await this.#waitForNavigationBoundary(owner, target)
            if (!Number.isInteger(resolved?.index) || !this.#canGoToIndex(resolved.index)) {
                return false
            }
            if (resolved.bookAction === true || options?.requireNavigationReceipt === true) {
                if (this.bookEndcap?.visible) owner.endcap = this.bookEndcap
            } else this.bookEndcap?.leave({ restoreFocus: false })
            return await this.#goTo(resolved, owner)
        } catch (error) {
            if (error instanceof PaginatorDirectNavigationCancelled) {
                return rendererNavigationNotOwned(error.reason)
            }
            throw error
        } finally {
            signal?.removeEventListener('abort', onAbort)
            this.#finishDirectNavigation(owner)
        }
    }
    async #scrollPrev(
        distance,
        knownMetrics = null,
        adjacentIndex = this.#adjacentIndex(-1),
        requireCurrent = null
    ) {
        requireCurrent?.()
        if (!this.#view) {
            return Number.isInteger(adjacentIndex)
                ? {
                    shouldGoToAdjacentSection: true,
                    attemptedMovement: false,
                    authoritativeNoMove: false,
                }
                : {
                    shouldGoToAdjacentSection: false,
                    attemptedMovement: false,
                    authoritativeNoMove: true,
                }
        }
        if (this.scrolled) {
            const style = getComputedStyle(this.#container);
            const lineAdvance = this.#vertical ?
                parseFloat(style.fontSize) || 20 :
                parseFloat(style.lineHeight) || 20;
            const metrics = knownMetrics ?? await this.pageMetrics().catch(() => null)
            requireCurrent?.()
            if (!metrics) {
                return {
                    shouldGoToAdjacentSection: false,
                    attemptedMovement: false,
                    authoritativeNoMove: true,
                }
            }
            const scrollDistance = distance ?? (metrics.size - lineAdvance);
            const decision = manabiScrolledPageTurnDecision({
                canScrollWithinSection: metrics.start > 0,
                adjacentIndex,
            });
            if (decision.shouldScrollWithinSection) {
                await this.#scrollTo(
                    Math.max(0, metrics.start - scrollDistance),
                    'page',
                    true,
                    metrics,
                    requireCurrent
                )
                requireCurrent?.()
                return {
                    shouldGoToAdjacentSection: false,
                    attemptedMovement: true,
                    authoritativeNoMove: false,
                }
            }
            return {
                shouldGoToAdjacentSection: decision.shouldGoToAdjacentSection,
                attemptedMovement: false,
                authoritativeNoMove: decision.isTerminal,
            }
        }
        const metrics = knownMetrics ?? await this.pageMetrics().catch(() => null)
        requireCurrent?.()
        if (!metrics) {
            return {
                shouldGoToAdjacentSection: false,
                attemptedMovement: false,
                authoritativeNoMove: true,
            }
        }
        const previousSectionIndex = adjacentIndex
        const blockedAtBookStart = previousSectionIndex == null && metrics.page <= 1
        if (!this.#isCacheWarmer && manabiPaginatorVerbosePageTurns()) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.prev.decision', this.#layoutMetricDiagnostics(metrics, {
                distance: distance ?? null,
                adjacentIndex: previousSectionIndex ?? null,
                blockedAtBookStart,
                willCrossSectionIfPageBeforeContent: metrics.page - 1 <= 0,
            }))
        }
        if (blockedAtBookStart) {
            return {
                shouldGoToAdjacentSection: false,
                attemptedMovement: false,
                authoritativeNoMove: true,
            }
        }
        const boundaryDecision = manabiPageTurnBoundaryDecision({
            currentPage: metrics.page,
            pageCount: metrics.pages,
            step: -1,
            adjacentIndex: previousSectionIndex,
        })
        const page = boundaryDecision.requestedPage
        const textPageCount = Math.max(1, metrics.pages - 2)
        const textPage = Math.max(1, Math.min(textPageCount, metrics.page))
        if (!this.#isCacheWarmer && manabiPaginatorVerbosePageTurns()) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.prev.target', this.#layoutMetricDiagnostics(metrics, {
                requestedPage: metrics.page - 1,
                resolvedPage: page,
                adjacentIndex: previousSectionIndex ?? null,
                willCrossSection: boundaryDecision.crossesSection,
                skipSentinelScroll: boundaryDecision.shouldGoToAdjacentSection,
                textPage,
                textPageCount,
                beforeContentBoundary: metrics.page <= 1,
                afterContentBoundary: metrics.page >= metrics.pages - 2,
            }))
        }
        if (boundaryDecision.shouldGoToAdjacentSection) {
            return {
                shouldGoToAdjacentSection: true,
                attemptedMovement: false,
                authoritativeNoMove: false,
            }
        }
        await this.#scrollToPage(page, 'page', false, metrics, requireCurrent)
        requireCurrent?.()
        return {
            shouldGoToAdjacentSection: false,
            attemptedMovement: true,
            authoritativeNoMove: false,
        }
    }
    async #scrollNext(
        distance,
        knownMetrics = null,
        adjacentIndex = this.#adjacentIndex(1),
        requireCurrent = null
    ) {
        requireCurrent?.()
        if (!this.#view) {
            return Number.isInteger(adjacentIndex)
                ? {
                    shouldGoToAdjacentSection: true,
                    attemptedMovement: false,
                    authoritativeNoMove: false,
                }
                : {
                    shouldGoToAdjacentSection: false,
                    attemptedMovement: false,
                    authoritativeNoMove: true,
                }
        }
        if (this.scrolled) {
            const style = getComputedStyle(this.#container);
            const lineAdvance = this.#vertical ?
                parseFloat(style.fontSize) || 20 :
                parseFloat(style.lineHeight) || 20;
            const metrics = knownMetrics ?? await this.pageMetrics().catch(() => null)
            requireCurrent?.()
            if (!metrics) {
                return {
                    shouldGoToAdjacentSection: false,
                    attemptedMovement: false,
                    authoritativeNoMove: true,
                }
            }
            const scrollDistance = distance ?? (metrics.size - lineAdvance);
            const decision = manabiScrolledPageTurnDecision({
                canScrollWithinSection: metrics.viewSize - metrics.end > 2,
                adjacentIndex,
            });
            if (decision.shouldScrollWithinSection) {
                await this.#scrollTo(
                    Math.min(metrics.viewSize, metrics.start + scrollDistance),
                    'page',
                    true,
                    metrics,
                    requireCurrent
                )
                requireCurrent?.()
                return {
                    shouldGoToAdjacentSection: false,
                    attemptedMovement: true,
                    authoritativeNoMove: false,
                }
            }
            return {
                shouldGoToAdjacentSection: decision.shouldGoToAdjacentSection,
                attemptedMovement: false,
                authoritativeNoMove: decision.isTerminal,
            }
        }
        const metrics = knownMetrics ?? await this.pageMetrics().catch(() => null)
        requireCurrent?.()
        if (!metrics) {
            return {
                shouldGoToAdjacentSection: false,
                attemptedMovement: false,
                authoritativeNoMove: true,
            }
        }
        const nextSectionIndex = adjacentIndex
        const blockedAtBookEnd = nextSectionIndex == null && metrics.page >= metrics.pages - 2
        if (!this.#isCacheWarmer && manabiPaginatorVerbosePageTurns()) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.next.decision', this.#layoutMetricDiagnostics(metrics, {
                distance: distance ?? null,
                adjacentIndex: nextSectionIndex ?? null,
                blockedAtBookEnd,
                willCrossSectionIfPageAfterContent: metrics.page + 1 >= metrics.pages - 1,
            }))
        }
        if (blockedAtBookEnd) {
            return {
                shouldGoToAdjacentSection: false,
                attemptedMovement: false,
                authoritativeNoMove: true,
            }
        }
        const boundaryDecision = manabiPageTurnBoundaryDecision({
            currentPage: metrics.page,
            pageCount: metrics.pages,
            step: 1,
            adjacentIndex: nextSectionIndex,
        })
        const page = boundaryDecision.requestedPage
        const textPageCount = Math.max(1, metrics.pages - 2)
        const textPage = Math.max(1, Math.min(textPageCount, metrics.page))
        if (!this.#isCacheWarmer && manabiPaginatorVerbosePageTurns()) {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.next.target', this.#layoutMetricDiagnostics(metrics, {
                requestedPage: metrics.page + 1,
                resolvedPage: page,
                adjacentIndex: nextSectionIndex ?? null,
                willCrossSection: boundaryDecision.crossesSection,
                skipSentinelScroll: boundaryDecision.shouldGoToAdjacentSection,
                textPage,
                textPageCount,
                beforeContentBoundary: metrics.page <= 1,
                afterContentBoundary: metrics.page >= metrics.pages - 2,
            }))
        }
        if (boundaryDecision.shouldGoToAdjacentSection) {
            return {
                shouldGoToAdjacentSection: true,
                attemptedMovement: false,
                authoritativeNoMove: false,
            }
        }
        await this.#scrollToPage(page, 'page', false, metrics, requireCurrent)
        requireCurrent?.()
        return {
            shouldGoToAdjacentSection: false,
            attemptedMovement: true,
            authoritativeNoMove: false,
        }
    }
    async atStart() {
        const metrics = await this.pageMetrics()
        return this.#adjacentIndex(-1) == null && metrics.page <= 1
    }
    async atEnd() {
        const startedAt = manabiPerfNow();
        let metrics = null;
        try {
            metrics = await this.pageMetrics()
            return this.#adjacentIndex(1) == null && metrics.page >= metrics.pages - 2
        } finally {
            MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiTimelineMeasure('paginator.atEnd', startedAt, {
                cacheWarmer: this.#isCacheWarmer,
                index: this.#index,
                page: metrics?.page,
                pages: metrics?.pages,
            });
        }
    }
    #adjacentIndex(dir) {
        for (let index = this.#index + dir; this.#canGoToIndex(index); index += dir)
            if (this.sections[index]?.linear !== 'no') return index
    }
    #shouldSuppressPostPageTurnDuplicate(dir, distance, navigationSource, now = manabiPerfNow()) {
        const lastPageTurn = this.#lastSettledPageTurn
        if (!lastPageTurn) return false
        return manabiShouldSuppressPostPageTurnDuplicate({
            lastDirection: lastPageTurn.direction,
            direction: dir > 0 ? 'forward' : 'backward',
            distance,
            navigationSource,
            elapsedMs: Number.isFinite(lastPageTurn.settledAt) ? now - lastPageTurn.settledAt : null,
        })
    }
    async #turnPage(dir, distance, options = {}) {
        if (!options.slidePreviewCommit) this.#cancelSlideInteraction()
        // An endcap is a shell location. Back returns to the same last page;
        // forward on it is inert. Neither is evidence of physical movement.
        if (!this.#destroyed && !this.navigationInFlight && this.bookEndcap?.visible) {
            if (options.allowBookEndcap === false) return { authoritativeNoMove: true }
            if (dir < 0) this.bookEndcap.leave({ pageTurnDirection: 'backward' })
            return { authoritativeNoMove: true, endcapNavigation: true }
        }
        if (this.#destroyed) {
            return rendererNavigationNotOwned('rendererDestroyed')
        }
        const lifecycleGeneration = this.#lifecycleGeneration
        if (this.#directNavigationOwner !== null) {
            return rendererNavigationNotOwned('rendererNavigationInFlight')
        }
        const navigationIntent = globalThis.__manabiNavigationIntent ?? null
        const navigationSource =
            options.navigationSource ?? navigationIntent?.source ?? null
        const turnStartedAt = manabiPerfNow()
        if (!options.bypassPostTurnDuplicateSuppression && this.#shouldSuppressPostPageTurnDuplicate(dir, distance, navigationSource, turnStartedAt)) {
            const lastPageTurn = this.#lastSettledPageTurn
            if (!this.#isCacheWarmer) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.dropDuplicate', {
                    index: this.#index,
                    direction: dir > 0 ? 'forward' : 'backward',
                    reason: 'pageTurnDuplicateAfterSettle',
                    elapsedMs: Number.isFinite(lastPageTurn?.settledAt)
                        ? manabiRound(turnStartedAt - lastPageTurn.settledAt, 1)
                        : null,
                    thresholdMs: MANABI_POST_PAGE_TURN_DUPLICATE_SUPPRESSION_MS,
                    previousIndex: lastPageTurn?.index ?? null,
                    previousPage: lastPageTurn?.page ?? null,
                    inputSource: navigationSource,
                })
            }
            return { ignored: true, reason: 'pageTurnDuplicateAfterSettle' }
        }
        if (this.#locked) {
            if (options.ignoreIfPageTurnInFlight === true) {
                return { ignored: true, reason: 'pageTurnInFlight' }
            }
            const lockedElapsedMs = this.#lockedAt == null ? null : manabiRound(manabiPerfNow() - this.#lockedAt, 1)
            const pendingDirection = this.#pendingPageTurnDirection
            const queuedDirection = dir > 0 ? 'forward' : 'backward'
            const queueDecision = manabiLockedPageTurnQueueDecision({
                pendingQueueAllowed: this.#pendingPageTurnQueueAllowed === true,
                pendingRequestedPage: this.#pendingPageTurnRequestedPage,
                pendingPageCount: this.#pendingPageTurnPageCount,
                pendingDirection,
                queuedDirection,
                queuedStep: dir,
                lockedElapsedMs,
                distance,
            })
            if (!queueDecision.shouldQueue) {
                if (!this.#isCacheWarmer) {
                    MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog(
                        queueDecision.reason === 'pageTurnDuplicateDuringLock'
                            ? 'paginator.pageTurn.dropDuplicate'
                            : 'paginator.pageTurn.ignoreLocked',
                        {
                            index: this.#index,
                            direction: queuedDirection,
                            reason: queueDecision.reason,
                            pendingPageTurnDirection: pendingDirection,
                            pendingPageTurnQueueAllowed: this.#pendingPageTurnQueueAllowed === true,
                            pendingRequestedPage: this.#pendingPageTurnRequestedPage,
                            pendingPageCount: this.#pendingPageTurnPageCount,
                            projectedQueuedPage: queueDecision.projectedQueuedPage ?? null,
                            isLoading: this.#isLoading,
                            lockedElapsedMs,
                            thresholdMs: MANABI_LOCKED_PAGE_TURN_DUPLICATE_SUPPRESSION_MS,
                            inputSource: navigationSource,
                        }
                    )
                }
                return { ignored: true, reason: queueDecision.reason }
            }
            const previousQueuedPageTurn = this.#queuedPageTurn
            previousQueuedPageTurn?.resolve?.({ superseded: true })
            const queuedPromise = new Promise((resolve, reject) => {
                this.#queuedPageTurn = {
                    dir,
                    distance,
                    navigationSource,
                    options,
                    resolve,
                    reject,
                }
            })
            if (!this.#isCacheWarmer) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.queued', {
                    index: this.#index,
                    direction: queuedDirection,
                    distance: distance ?? null,
                    queuedDirection,
                    reason: queueDecision.reason,
                    replacedQueuedTurn: !!previousQueuedPageTurn,
                    pendingPageTurnDirection: pendingDirection,
                    pendingRequestedPage: this.#pendingPageTurnRequestedPage,
                    pendingPageCount: this.#pendingPageTurnPageCount,
                    projectedQueuedPage: queueDecision.projectedQueuedPage ?? null,
                    isLoading: this.#isLoading,
                    lockedElapsedMs,
                })
            }
            return await queuedPromise
        }

        this.#locked = true
        // Once a physical turn owns the renderer, an older deferred anchor
        // correction must not observe or mutate the user's resulting page.
        this.#pastContentCorrectionSequence += 1
        let movementResult = false
        try {
            const requireCurrent = () => this.#requireLifecycleCurrent(lifecycleGeneration)
            requireCurrent()
            this.#lockedAt = manabiPerfNow()
            this.#pendingPageTurnDirection = dir > 0 ? 'forward' : 'backward'
            this.#pendingPageTurnStep = dir
            this.#pendingPageTurnQueueAllowed = false
            this.#pendingPageTurnRequestedPage = null
            this.#pendingPageTurnPageCount = null
            let beforeMetrics = null
            const knownBefore = options.knownBeforeMetrics
            if (
                knownBefore
                && knownBefore.index === this.#index
                && knownBefore.doc === this.#view?.document
                && knownBefore.scrolled === this.scrolled
                && knownBefore.vertical === this.#vertical
                && knownBefore.rtl === this.#rtl
                && Number.isFinite(knownBefore.page)
                && Number.isFinite(knownBefore.pages)
                && Number.isFinite(knownBefore.size)
                && knownBefore.size > 0
            ) {
                beforeMetrics = knownBefore
            } else {
                try {
                    beforeMetrics = await this.#waitForNavigationBoundary(
                        null,
                        () => this.pageMetrics(),
                        { lifecycleGeneration }
                    )
                } catch (error) {
                    if (error instanceof PaginatorDirectNavigationCancelled) throw error
                    beforeMetrics = null
                }
            }
            this.#requireLifecycleCurrent(lifecycleGeneration)
            const beforeIndex = this.#index
            const beforeAdjacentIndex = this.#adjacentIndex(dir)
            const requestedPage = Number.isFinite(beforeMetrics?.page)
                ? beforeMetrics.page + dir
                : null
            const expectedCrossSection = Number.isFinite(requestedPage) && Number.isFinite(beforeMetrics?.pages)
                ? (dir < 0 ? requestedPage <= 0 : requestedPage >= beforeMetrics.pages - 1)
                : false
            this.#pendingPageTurnRequestedPage = requestedPage
            this.#pendingPageTurnPageCount = Number.isFinite(beforeMetrics?.pages) ? beforeMetrics.pages : null
            this.#pendingPageTurnQueueAllowed =
                Number.isFinite(requestedPage)
                && Number.isFinite(beforeMetrics?.pages)
                && !expectedCrossSection
            // A failed pre-turn measurement occurs before any scroll or
            // relocation starts, so it is a proved no-op rather than an
            // ambiguous renderer failure.
            if (!beforeMetrics) return false
            const prev = dir === -1
            const scrollDecision = await this.#waitForNavigationBoundary(
                null,
                () => prev
                    ? this.#scrollPrev(distance, beforeMetrics, beforeAdjacentIndex, requireCurrent)
                    : this.#scrollNext(distance, beforeMetrics, beforeAdjacentIndex, requireCurrent),
                { lifecycleGeneration }
            )
            requireCurrent()
            if (scrollDecision?.authoritativeNoMove === true) {
                if (dir > 0 && beforeAdjacentIndex == null && !this.#isCacheWarmer
                    && options.allowBookEndcap !== false && this.bookEndcap?.enter()) {
                    return { authoritativeNoMove: true, endcapNavigation: true }
                }
                return false
            }
            const shouldGo = scrollDecision?.shouldGoToAdjacentSection === true
            let attemptedMovement = scrollDecision?.attemptedMovement === true
            if (shouldGo && Number.isInteger(beforeAdjacentIndex)) {
                attemptedMovement = true
                const slidePreview = options.slidePreview
                const chapterTurn = slidePreview === this.#slidePreview && Number.isSafeInteger(slidePreview?.nativeSeq)
                    ? { seq: slidePreview.nativeSeq, sectionIndex: beforeIndex, direction: dir }
                    : null
                await this.#waitForNavigationBoundary(
                    null,
                    () => this.#goTo({
                        index: beforeAdjacentIndex,
                        anchor: prev ? () => 1 : () => 0,
                        chapterTurn,
                    }),
                    { lifecycleGeneration }
                )
                this.#requireLifecycleCurrent(lifecycleGeneration)
            }
            const cachedFinalMetrics = this.#pageMetricsCache
            const canReuseCachedFinalMetrics =
                !shouldGo
                && !attemptedMovement
                && cachedFinalMetrics
                && cachedFinalMetrics.index === this.#index
                && cachedFinalMetrics.scrolled === this.scrolled
                && cachedFinalMetrics.vertical === this.#vertical
                && cachedFinalMetrics.rtl === this.#rtl
            const finalMetrics = canReuseCachedFinalMetrics
                ? cachedFinalMetrics
                : await this.#waitForNavigationBoundary(
                    null,
                    () => this.pageMetrics().catch(() => null),
                    { lifecycleGeneration }
                )
            this.#requireLifecycleCurrent(lifecycleGeneration)
            const indexChanged =
                Number.isFinite(beforeIndex)
                && Number.isFinite(this.#index)
                && this.#index !== beforeIndex
            const pageChanged =
                Number.isFinite(beforeMetrics?.page)
                && Number.isFinite(finalMetrics?.page)
                && finalMetrics.page !== beforeMetrics.page
            const startChanged =
                Number.isFinite(beforeMetrics?.start)
                && Number.isFinite(finalMetrics?.start)
                && Math.abs(finalMetrics.start - beforeMetrics.start) >= 1
            const hasComparablePosition =
                (
                    Number.isFinite(beforeIndex)
                    && Number.isFinite(this.#index)
                )
                || (
                    Number.isFinite(beforeMetrics?.page)
                    && Number.isFinite(finalMetrics?.page)
                )
                || (
                    Number.isFinite(beforeMetrics?.start)
                    && Number.isFinite(finalMetrics?.start)
                )
            movementResult = manabiPaginatorPageTurnMovementResult({
                indexChanged,
                pageChanged,
                startChanged,
                hasComparablePosition,
                shouldGoToAdjacentSection: shouldGo,
                attemptedMovement,
                finalMetricsAvailable: finalMetrics != null,
            })
            const didMove = movementResult === true
            if (didMove) {
                this.#lastSettledPageTurn = {
                    direction: dir > 0 ? 'forward' : 'backward',
                    settledAt: manabiPerfNow(),
                    index: this.#index,
                    page: finalMetrics?.page ?? null,
                }
            }
            if (!this.#isCacheWarmer && movementResult === false) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.noMove', this.#layoutMetricDiagnostics(finalMetrics ?? beforeMetrics, {
                    direction: dir > 0 ? 'forward' : 'backward',
                    shouldGo,
                    expectedCrossSection,
                    adjacentIndex: beforeAdjacentIndex ?? null,
                    requestedPage,
                    beforeIndex,
                    beforePage: beforeMetrics?.page ?? null,
                    beforePages: beforeMetrics?.pages ?? null,
                    beforeStart: beforeMetrics ? manabiRound(beforeMetrics.start, 1) : null,
                    inputSource: navigationSource,
                    elapsedMs: this.#lockedAt == null ? null : manabiRound(manabiPerfNow() - this.#lockedAt, 1),
                }))
            }
            if (
                !this.#isCacheWarmer
                && (
                    (shouldGo && this.#index === beforeIndex)
                    || (expectedCrossSection && !shouldGo && this.#index === beforeIndex && beforeAdjacentIndex != null)
                    || (Number.isFinite(finalMetrics?.page) && Number.isFinite(finalMetrics?.pages) && (finalMetrics.page < 0 || finalMetrics.page >= finalMetrics.pages))
                )
            ) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.anomaly', this.#layoutMetricDiagnostics(finalMetrics ?? beforeMetrics, {
                    direction: dir > 0 ? 'forward' : 'backward',
                    shouldGo,
                    didMove,
                    expectedCrossSection,
                    crossedSection: this.#index !== beforeIndex,
                    adjacentIndex: beforeAdjacentIndex ?? null,
                    requestedPage,
                    beforeIndex,
                    beforePage: beforeMetrics?.page ?? null,
                    beforePages: beforeMetrics?.pages ?? null,
                    inputSource: navigationSource,
                }))
            }
            if (
                !this.#isCacheWarmer
                && (
                    manabiPaginatorVerbosePageTurns()
                    || shouldGo
                )
            ) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.settled', {
                    ...this.#readerLoadPageTurnSummary(finalMetrics),
                    direction: dir,
                    shouldGo,
                    beforePage: beforeMetrics?.page ?? null,
                    beforePages: beforeMetrics?.pages ?? null,
                    beforeStart: beforeMetrics ? manabiRound(beforeMetrics.start, 1) : null,
                    elapsedMs: this.#lockedAt == null ? null : manabiRound(manabiPerfNow() - this.#lockedAt, 1),
                })
            }
            if (!shouldGo) this.#scheduleNeighborPrefetch('page-turn.within-section')
        } catch (error) {
            if (error instanceof PaginatorDirectNavigationCancelled) {
                movementResult = rendererNavigationNotOwned(error.reason)
            } else {
                throw error
            }
        } finally {
            const queuedPageTurn = this.#queuedPageTurn
            const lockElapsedMs = this.#lockedAt == null
                ? null
                : manabiRound(manabiPerfNow() - this.#lockedAt, 1)
            this.#queuedPageTurn = null
            this.#pendingPageTurnDirection = null
            this.#pendingPageTurnStep = null
            this.#pendingPageTurnQueueAllowed = false
            this.#pendingPageTurnRequestedPage = null
            this.#pendingPageTurnPageCount = null
            this.#locked = false
            this.#lockedAt = null
            if (!this.#isCacheWarmer && queuedPageTurn) {
                MANABI_ENABLE_PAGINATOR_DIAGNOSTICS && manabiPaginatorReaderLoadLog('paginator.pageTurn.dequeue', {
                    index: this.#index,
                    direction: queuedPageTurn.dir > 0 ? 'forward' : 'backward',
                    lockElapsedMs,
                    inputSource: navigationSource,
                })
            }
            if (queuedPageTurn) {
                queueMicrotask(() => {
                    this.#turnPage(queuedPageTurn.dir, queuedPageTurn.distance, {
                        ...queuedPageTurn.options,
                        bypassPostTurnDuplicateSuppression: true,
                        navigationSource: queuedPageTurn.navigationSource,
                    })
                        .then(value => queuedPageTurn.resolve?.(value))
                        .catch(error => queuedPageTurn.reject?.(error))
                })
            }
        }
        return movementResult
    }
    get supportedPageTurnStyles() {
        return this.#isCacheWarmer || this.scrolled ? ['instant'] : ['instant', 'slide']
    }
    setPageTurnStyle(style) {
        const enabled = style === 'slide' && !this.#isCacheWarmer && !this.scrolled && !this.#destroyed
        if (enabled !== !!this.#slideController) {
            this.#cancelSlidePreviewPrewarm()
            this.#slideController?.destroy()
            this.#slideController = null
            this.cancelPageTurn()
            if (enabled) {
                this.#slideController = new LayeredPageTurnController(this)
                this.#slideController.bindEndcap(this.bookEndcap?.element)
                this.#scheduleSlidePreviewPrewarm()
            }
        }
        // Publish the effective mode even when no controller transition was
        // needed. Viewer paper bleed follows this attribute, not preference.
        this.setAttribute('page-turn', enabled ? 'slide' : 'instant')
        if (!enabled) {
            this.#postNativeSlideControl({ action: 'invalidate', reason: 'pageTurnStyleInstant', reschedule: false })
        }
    }
    #nativeSlideBridge() {
        if (this.#isCacheWarmer || typeof window === 'undefined') return null
        return nativeEBookSlideBridge()
    }
    #postNativeSlideControl(message) {
        // Local cleanup must finish if WebKit has already detached its handler.
        try { this.#nativeSlideBridge()?.postMessage?.(message) } catch {}
    }
    get hasNativeSlideBridge() {
        return this.#nativeSlideBridge() !== null
    }
    reportNativeSlideTouchTarget(target) {
        this.#nativeSlideBridge()?.postMessage?.({ action: 'touchTarget', ...target })
    }
    get currentSlideTopTranslateX() {
        return this.#currentSlideTopTranslateX
    }
    get snapshotPeekActive() {
        return this.#snapshotPeekActive
    }
    get settledSlideMetricsSnapshot() {
        const s = this.#settledSlideMetrics
        if (!s || s.index !== this.#index || s.doc !== this.#view?.document || s.scrolled) return null
        return {
            index: s.index,
            page: s.page,
            pages: s.pages,
            size: s.size,
            start: s.start,
            scrollProp: s.scrollProp,
            vertical: s.vertical,
            rtl: s.rtl,
            reading: this.pageTurnDirection,
            hasPrevSection: this.#adjacentIndex(-1) != null,
            hasNextSection: this.#adjacentIndex(1) != null,
        }
    }
    getExpandedSlideMetricsDiag() {
        const s = this.#settledSlideMetrics
        const expanded = this.#view?.expandedMetrics ?? null
        if (!s || !expanded || s.index !== this.#index || s.doc !== this.#view?.document || s.scrolled) return ''
        return `vert=${s.vertical ? 1 : 0} rtl=${s.rtl ? 1 : 0} side=${expanded.side ?? '-'} div=${expanded.divisor ?? '-'} gap=${Number.isFinite(expanded.gap) ? Math.round(expanded.gap * 10) / 10 : '-'} sz=${Number.isFinite(expanded.size) ? Math.round(expanded.size * 10) / 10 : '-'} cStart=${Number.isFinite(expanded.contentStart) ? Math.round(expanded.contentStart * 10) / 10 : '-'} cSize=${Number.isFinite(expanded.contentSize) ? Math.round(expanded.contentSize * 10) / 10 : '-'} cr=${Number.isFinite(expanded.contentRectStart) ? Math.round(expanded.contentRectStart * 10) / 10 : '-'}..${Number.isFinite(expanded.contentRectEnd) ? Math.round(expanded.contentRectEnd * 10) / 10 : '-'} pc=${expanded.pageCount ?? '-'} lastTag=${expanded.lastNodeDiag?.tag ?? '-'} lastP=${expanded.lastNodeDiag?.page ?? '-'} lastEnd=${expanded.lastNodeDiag?.end ?? '-'}`
    }
    get nativeSlideCommitActive() {
        return Boolean(
            (this.#slidePreview?.nativeManaged && this.#slidePreview?.covering)
            || this.#nativeChainedCommitActive
        )
    }
    get pendingSlideInput() {
        return this.#slideController?.pendingSlideInput ?? null
    }
    beginNativeSlideCommit() {
        return this.#slideController?.beginNativeSlideCommit()
    }
    clearDeferredSlideSwipe(options) {
        this.#slideController?.clearDeferredSwipe?.(options)
    }
    isNativeSlideTurnSupersededByLiveJump(seq, kind = 'sameSection') {
        const jump = this.#liveSlideJumpTarget
        if (kind !== 'sameSection' || !jump || jump.sectionIndex !== this.#index
            || jump.seq === null || jump.seq === seq) return false
        // Swift allocates decreasing negative IDs. JS IDs are independent,
        // so compare the jump's lifetime with the pending turn's creation.
        if (seq < 0) return jump.seq < 0 && jump.seq < seq
        const entry = this.#pendingNativeSlideTurns.get(seq)
        return entry
            ? jump.generation > entry.createdAtLiveJumpGeneration
            : seq > 0 && seq <= jump.lastIssuedSlideSequence
    }
    setLiveSlideJumpTarget(seq, page) {
        const normalizedPage = Math.trunc(Number(page))
        if (!Number.isFinite(normalizedPage)) {
            this.#liveSlideJumpTarget = null
            return
        }
        // The viewer also acknowledges the same jump after hydration.
        const active = this.#liveSlideJumpTarget
        if (active && active.seq === seq && active.sectionIndex === this.#index && active.page === normalizedPage) return
        this.#liveSlideJumpTarget = {
            generation: ++this.#liveJumpGeneration,
            lastIssuedSlideSequence: this.#slideSequence,
            seq: seq ?? null,
            sectionIndex: this.#index,
            page: normalizedPage,
        }
    }
    clearLiveSlideJumpTarget(seq = null) {
        if (seq === null || this.#liveSlideJumpTarget?.seq === seq) {
            this.#liveSlideJumpTarget = null
        }
    }
    beginSnapshotPeek(targetPage, { allowDuringCovering = false, liveSlideJumpSeq = null } = {}) {
        const blockedBySlidePreview = !allowDuringCovering && Boolean(
            this.#slidePreview && (!this.#slidePreview.nativeManaged || this.#slidePreview.covering)
        )
        if (this.navigationInFlight) {
            return { ok: false, reason: 'navigationInFlight' }
        }
        if (this.#destroyed || this.scrolled || this.#isLoading
            || blockedBySlidePreview || !this.#view?.document || !this.#container) {
            return { ok: false, reason: 'unavailable' }
        }
        const metrics = this.#snapshotPeekSaved?.metrics ?? this.#settledSlideMetrics
        if (!metrics || metrics.index !== this.#index || metrics.doc !== this.#view.document
            || !metrics.scrollProp || !Number.isFinite(metrics.size) || metrics.size <= 0
            || !Number.isFinite(metrics.pages) || metrics.pages < 3) {
            return { ok: false, reason: 'unsettledMetrics' }
        }
        const normalizedTarget = Math.trunc(Number(targetPage))
        if (!Number.isFinite(normalizedTarget) || normalizedTarget < 1 || normalizedTarget > metrics.pages - 2) {
            return { ok: false, reason: 'outOfBounds' }
        }
        if (!this.#snapshotPeekSaved) {
            this.#snapshotPeekSaved = {
                metrics,
                scrollProp: metrics.scrollProp,
                scrollOffset: this.#container[metrics.scrollProp] ?? 0,
                orthoProp: metrics.scrollProp === 'scrollLeft' ? 'scrollTop' : 'scrollLeft',
                orthoOffset: this.#container[metrics.scrollProp === 'scrollLeft' ? 'scrollTop' : 'scrollLeft'] ?? 0,
                scrollBehavior: this.#container.style?.scrollBehavior ?? '',
                headerHTML: this.#header?.innerHTML ?? '',
                headerVisibility: this.#header?.style?.visibility ?? '',
                footerHTML: this.#footer?.innerHTML ?? '',
                footerVisibility: this.#footer?.style?.visibility ?? '',
                cachedStart: this.#cachedStart,
                pageMetricsCache: this.#pageMetricsCache,
                settledSlideMetrics: this.#settledSlideMetrics,
            }
        }
        this.#snapshotPeekActive = true
        if (this.#container.style) this.#container.style.scrollBehavior = 'auto'
        const negativeScroll = metrics.rtl && metrics.scrollProp === 'scrollLeft'
        const targetOffset = metrics.size * (negativeScroll ? -normalizedTarget : normalizedTarget)
        this.#container[metrics.scrollProp] = targetOffset
        const orthoProp = metrics.scrollProp === 'scrollLeft' ? 'scrollTop' : 'scrollLeft'
        if (this.#container[orthoProp] !== 0) this.#container[orthoProp] = 0
        if (this.#header?.style) {
            this.#header.style.visibility = !this.#vertical && normalizedTarget > 1 ? 'visible' : 'hidden'
        }
        if (liveSlideJumpSeq !== null) {
            this.setLiveSlideJumpTarget(liveSlideJumpSeq, normalizedTarget)
        }
        const saved = this.#snapshotPeekSaved
        const atTarget = () => this.#snapshotPeekSaved === saved
            && this.#view?.document === metrics.doc
            && Math.abs(this.#container?.[metrics.scrollProp] - targetOffset) <= 1
        return { ok: true, page: normalizedTarget, totalPages: metrics.pages, doc: this.#view.document, atTarget }
    }
    endSnapshotPeek({ keepSuppressedUntilCleared = false, skipScrollRestore = false } = {}) {
        if (!skipScrollRestore) {
            this.clearLiveSlideJumpTarget()
        }
        const saved = this.#snapshotPeekSaved
        this.#snapshotPeekSaved = null
        if (!saved) {
            if (!keepSuppressedUntilCleared) {
                const wasActive = this.#snapshotPeekActive
                this.#snapshotPeekActive = false
                if (wasActive) this.dispatchEvent(new Event('snapshotpeekend'))
            }
            return { ok: true, restored: false }
        }
        if (this.#container) {
            if (!skipScrollRestore) {
                if (this.#container.style) this.#container.style.scrollBehavior = 'auto'
                this.#container[saved.scrollProp] = saved.scrollOffset
                if (this.#container[saved.orthoProp] !== saved.orthoOffset) {
                    this.#container[saved.orthoProp] = saved.orthoOffset
                }
            }
            if (this.#container.style) this.#container.style.scrollBehavior = saved.scrollBehavior ?? ''
        }
        if (!skipScrollRestore) {
            if (this.#header) {
                if (this.#header.innerHTML !== saved.headerHTML) this.#header.innerHTML = saved.headerHTML
                this.#header.style.visibility = saved.headerVisibility
            }
            if (this.#footer) {
                if (this.#footer.innerHTML !== saved.footerHTML) this.#footer.innerHTML = saved.footerHTML
                this.#footer.style.visibility = saved.footerVisibility
            }
            this.#cachedStart = saved.cachedStart
            this.#pageMetricsCache = saved.pageMetricsCache
            this.#settledSlideMetrics = saved.settledSlideMetrics
        } else {
            if (!this.#pageMetricsCache && saved.pageMetricsCache) {
                this.#pageMetricsCache = saved.pageMetricsCache
            }
            if (!this.#settledSlideMetrics && saved.settledSlideMetrics) {
                this.#settledSlideMetrics = saved.settledSlideMetrics
            }
        }
        if (!keepSuppressedUntilCleared) {
            const wasActive = this.#snapshotPeekActive
            this.#snapshotPeekActive = false
            if (wasActive) this.dispatchEvent(new Event('snapshotpeekend'))
        }
        return { ok: true, restored: !skipScrollRestore }
    }
    finishSnapshotPeekSuppression() {
        if (!this.#snapshotPeekSaved) {
            const wasActive = this.#snapshotPeekActive
            this.#snapshotPeekActive = false
            if (wasActive) this.dispatchEvent(new Event('snapshotpeekend'))
        }
    }
    #resolvedSlideThemeBackground() {
        try {
            if (typeof getComputedStyle === 'function') {
                const paper = this.#top?.querySelector?.('.mnb-slide-paper') ?? null
                const contentDoc = this.#view?.document ?? null
                for (const el of [document.body, document.documentElement, contentDoc?.body, contentDoc?.documentElement, paper]) {
                    if (!el) continue
                    const view = el.ownerDocument?.defaultView ?? globalThis
                    const bg = (view?.getComputedStyle?.(el)?.backgroundColor || '').trim()
                    if (bg && bg !== 'transparent'
                        && !/^rgba\(\s*[^,]+,\s*[^,]+,\s*[^,]+,\s*0(?:\.0+)?\s*\)$/i.test(bg)
                        && !/\/\s*0(?:\.0+)?%?\s*\)$/.test(bg)) return bg
                }
            }
        } catch {}
        return ''
    }
    #clearCommittedSwipe(maxTouchStartEpochMs) {
        // A later contact may already be waiting for this commit to finish.
        const clear = { suppressActivePointer: false }
        if (Number.isFinite(maxTouchStartEpochMs)) clear.maxTouchStartEpochMs = maxTouchStartEpochMs
        this.clearDeferredSlideSwipe(clear)
    }
    async completeNativeSlideTurn(seq, committed, options = null) {
        const entry = this.#pendingNativeSlideTurns.get(seq)
        if (!entry || entry.completing) {
            return { ok: false, moved: false }
        }
        entry.completing = true
        const { preview, cleanup, commitTurn, kind, beforeMetrics, resolveFinish, rejectFinish, getOptions, onCommitStart } = entry
        try {
            if (!committed || this.#destroyed || this.#slidePreview !== preview) {
                if (options?.clearDeferredSwipe === true) {
                    this.#clearCommittedSwipe(options.maxTouchStartEpochMs)
                }
                preview.nativeCompleted = true
                cleanup(false)
                resolveFinish(false)
                return { ok: true, committed: false, moved: false }
            }
            if (this.isNativeSlideTurnSupersededByLiveJump(seq, kind)) {
                if (options?.clearDeferredSwipe === true) {
                    this.#clearCommittedSwipe(options.maxTouchStartEpochMs)
                }
                preview.nativeCompleted = true
                cleanup(false)
                resolveFinish(false)
                return {
                    ok: true,
                    committed: true,
                    moved: false,
                    supersededByChainedJump: true,
                    sectionIndex: this.#index,
                    pageIndex: this.#liveSlideJumpTarget.page,
                    totalPages: this.#settledSlideMetrics?.pages ?? null,
                    liveNavHidden: document.body?.classList?.contains?.('nav-hidden-due-to-scroll') === true,
                    reading: this.pageTurnDirection,
                    hasPrevSection: this.#adjacentIndex(-1) != null,
                    hasNextSection: this.#adjacentIndex(1) != null,
                }
            }
            this.clearLiveSlideJumpTarget(kind === 'sameSection' ? null : seq)
            onCommitStart?.()
            preview.covering = true
            const turnOptions = {
                ...(getOptions?.() ?? {}),
                ...(kind === 'sameSection' && beforeMetrics ? { knownBeforeMetrics: beforeMetrics } : {}),
            }
            const result = await commitTurn(turnOptions)
            if (kind === 'crossChapter') {
                const settle = this.#lastDisplaySettlePromise
                if (result && settle && !this.#destroyed && this.#slidePreview === preview) {
                    await settle
                }
            }
            if (result && !this.isNativeSlideTurnSupersededByLiveJump(seq, kind) && typeof requestAnimationFrame === 'function') {
                await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
            }
            const settledRaw = this.#settledSlideMetrics
            const settled = (
                settledRaw
                && settledRaw.index === this.#index
                && settledRaw.doc === this.#view?.document
                && !settledRaw.scrolled
            ) ? settledRaw : null
            const liveNavHidden = document.body?.classList?.contains?.('nav-hidden-due-to-scroll') === true
            if (options?.clearDeferredSwipe === true) {
                this.#clearCommittedSwipe(options.maxTouchStartEpochMs)
            }
            preview.nativeCompleted = true
            resolveFinish(result)
            return {
                ok: true,
                committed: true,
                moved: Boolean(result && result?.ignored !== true && result?.owned !== false),
                sectionIndex: this.#index,
                pageIndex: settled?.page ?? null,
                totalPages: settled?.pages ?? null,
                liveNavHidden,
                reading: this.pageTurnDirection,
                hasPrevSection: this.#adjacentIndex(-1) != null,
                hasNextSection: this.#adjacentIndex(1) != null,
            }
        } catch (error) {
            if (options?.clearDeferredSwipe === true) {
                this.#clearCommittedSwipe(options.maxTouchStartEpochMs)
            }
            preview.nativeCompleted = true
            rejectFinish(error)
            return { ok: false, committed: true, moved: false, error: error?.message ?? String(error) }
        } finally {
            this.#pendingNativeSlideTurns.delete(seq)
            if (this.#slidePreview === preview) {
                preview.nativeCompleted = true
                cleanup(false)
            }
        }
    }
    prepareNativeChapterTurn({ seq, sectionIndex, direction } = {}) {
        if (!Number.isSafeInteger(seq) || seq >= 0 || !Number.isInteger(sectionIndex)
            || sectionIndex !== this.#index || (direction !== -1 && direction !== 1)
            || !MANABI_ENABLE_SIMPLIFIED_SECTION_LOADING || !this.#nativeSlideBridge()
            || !this.#slideController || this.#destroyed || this.scrolled || this.#isLoading
            || this.navigationInFlight || this.#nativeChainedCommitActive || this.#snapshotPeekActive
            || this.#slidePreview || this.bookEndcap?.visible) return false

        const doc = this.#view?.document
        const metrics = this.#settledSlideMetrics
        const index = this.#adjacentIndex(direction)
        if (!doc || !metrics || metrics.doc !== doc || metrics.index !== sectionIndex || index == null
            || !metrics.scrollProp || Math.abs(Math.abs(this.#container[metrics.scrollProp]) - metrics.start) >= 1
            || (direction < 0 ? metrics.page > 1 : metrics.page < metrics.pages - 2)) return false

        return this.#prepareChapterLoad({ seq, sectionIndex, direction, index })
    }
    cancelNativeChapterTurn(seq) {
        return Number.isSafeInteger(seq) && seq < 0 && this.#cancelChapterLoad(seq)
    }
    #prepareChapterLoad({ seq, sectionIndex, direction, index }) {
        const doc = this.#view.document
        const section = this.sections[index]
        const existing = this.#chapterLoad
        if (existing) {
            if (manabiPerfNow() >= existing.expiresAt) this.#cancelChapterLoad(existing.seq)
            else return existing.seq === seq && existing.doc === doc && existing.sectionIndex === sectionIndex
                && existing.direction === direction && existing.index === index && existing.section === section
        }

        const abort = new AbortController()
        const cancelled = new Promise(resolve => abort.signal.addEventListener('abort', () => resolve(null), { once: true }))
        const reference = this.#loadOwnedSectionReference(section, null, abort.signal).catch(() => null)
        const preparation = {
            seq, sectionIndex, direction, index, section, doc, abort, cancelled, reference,
            expiresAt: manabiPerfNow() + MANABI_CHAPTER_PREPARATION_TIMEOUT_MS,
            timer: setTimeout(() => {
                if (this.#chapterLoad === preparation) this.#cancelChapterLoad(seq)
            }, MANABI_CHAPTER_PREPARATION_TIMEOUT_MS),
        }
        this.#chapterLoad = preparation
        return true
    }
    #cancelChapterLoad(seq = this.#chapterLoad?.seq) {
        const preparation = this.#chapterLoad
        if (!preparation || preparation.seq !== seq) return false
        this.#chapterLoad = null
        clearTimeout(preparation.timer)
        preparation.abort.abort()
        void preparation.reference.then(reference => reference?.release()).catch(() => undefined)
        return true
    }
    async #claimChapterLoad({ seq, sectionIndex, direction }, index, section) {
        const preparation = this.#chapterLoad
        if (!preparation || preparation.seq !== seq) return null
        if (preparation.sectionIndex !== sectionIndex || preparation.direction !== direction
            || preparation.index !== index || preparation.section !== section || preparation.doc !== this.#view?.document
            || manabiPerfNow() >= preparation.expiresAt) {
            this.#cancelChapterLoad(seq)
            return null
        }
        // A stalled acquisition gives way to ordinary navigation at expiry.
        // Only the pending owner can release a late section reference.
        const reference = await Promise.race([preparation.reference, preparation.cancelled])
        if (this.#chapterLoad !== preparation) return null
        if (manabiPerfNow() >= preparation.expiresAt) {
            this.#cancelChapterLoad(seq)
            return null
        }
        this.#chapterLoad = null
        clearTimeout(preparation.timer)
        return reference?.src ? reference : null
    }
    async commitNativeChainedTurn({
        sectionIndex = null, targetPage = null, direction = 1, kind = 'sameSection', seq = null,
        maxTouchStartEpochMs = null,
    } = {}) {
        const normalizedDir = direction < 0 ? -1 : 1
        this.#clearCommittedSwipe(maxTouchStartEpochMs)
        const buildSnapshotFields = () => {
            const settledRaw = this.#settledSlideMetrics
            const settled = (
                settledRaw
                && settledRaw.index === this.#index
                && settledRaw.doc === this.#view?.document
                && !settledRaw.scrolled
            ) ? settledRaw : null
            const liveNavHidden = typeof document !== 'undefined'
                && document?.body?.classList?.contains?.('nav-hidden-due-to-scroll') === true
            const hasSections = Array.isArray(this.sections) && this.sections.length > 0
            return {
                sectionIndex: this.#index,
                pageIndex: settled?.page ?? null,
                totalPages: settled?.pages ?? null,
                liveNavHidden,
                reading: this.pageTurnDirection,
                hasPrevSection: hasSections && this.#adjacentIndex(-1) != null,
                hasNextSection: hasSections && this.#adjacentIndex(1) != null,
            }
        }
        if (this.#destroyed || this.scrolled || this.#isLoading || !this.#view?.document) {
            return { ok: false, committed: false, moved: false, reason: 'unavailable', ...buildSnapshotFields() }
        }
        if (this.bookEndcap?.visible) {
            return { ok: false, committed: false, moved: false, reason: 'endcap', ...buildSnapshotFields() }
        }
        if (Number.isInteger(sectionIndex) && this.#index !== sectionIndex) {
            return { ok: true, committed: false, moved: false, reason: 'sectionChanged', ...buildSnapshotFields() }
        }
        if (this.isNativeSlideTurnSupersededByLiveJump(seq, kind)) {
            return {
                ok: true,
                committed: true,
                moved: false,
                supersededByChainedJump: true,
                ...buildSnapshotFields(),
                pageIndex: this.#liveSlideJumpTarget.page,
            }
        }
        if (this.#locked || this.#directNavigationOwner !== null || this.#snapshotPeekActive || this.#slidePreview) {
            return { ok: false, committed: false, moved: false, reason: 'busy', ...buildSnapshotFields() }
        }
        const lifecycleGeneration = this.#lifecycleGeneration
        const requireCurrent = () => this.#requireLifecycleCurrent(lifecycleGeneration)
        this.#nativeChainedCommitActive = true
        try {
            if (kind === 'crossChapter') {
                const adjacentIndex = this.#adjacentIndex(normalizedDir)
                if (!Number.isInteger(adjacentIndex)) {
                    return { ok: true, committed: false, moved: false, ...buildSnapshotFields() }
                }
                this.#dispatchForegroundPageTurnActivity(normalizedDir > 0 ? 'forward' : 'backward', {
                    input: 'slide', source: 'paginator.slide',
                })
                this.#locked = true
                this.#pendingPageTurnDirection = normalizedDir > 0 ? 'forward' : 'backward'
                this.#pastContentCorrectionSequence += 1
                const beforeIndex = this.#index
                try {
                    await this.#waitForNavigationBoundary(
                        null,
                        () => this.#goTo({
                            index: adjacentIndex,
                            anchor: normalizedDir < 0 ? () => 1 : () => 0,
                            chapterTurn: { seq, sectionIndex, direction },
                        }),
                        { lifecycleGeneration }
                    )
                    requireCurrent()
                    const moved = this.#index !== beforeIndex
                    if (moved) {
                        const settle = this.#lastDisplaySettlePromise
                        if (settle && !this.#destroyed) {
                            await settle
                        }
                        if (typeof requestAnimationFrame === 'function') {
                            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
                        }
                    }
                    const fields = buildSnapshotFields()
                    if (moved) {
                        this.#lastSettledPageTurn = {
                            direction: normalizedDir > 0 ? 'forward' : 'backward',
                            settledAt: manabiPerfNow(),
                            index: this.#index,
                            page: fields.pageIndex,
                        }
                    }
                    return { ok: true, committed: true, moved, ...fields }
                } finally {
                    this.#pendingPageTurnDirection = null
                    this.#locked = false
                }
            }
            this.#locked = true
            this.#pendingPageTurnDirection = normalizedDir > 0 ? 'forward' : 'backward'
            this.#pastContentCorrectionSequence += 1
            try {
                const cached = this.#settledSlideMetrics
                const metrics = (
                    cached
                    && cached.index === this.#index
                    && cached.doc === this.#view?.document
                    && !cached.scrolled
                    && Number.isFinite(cached.pages)
                    && cached.pages >= 3
                )
                    ? cached
                    : await this.#waitForNavigationBoundary(
                        null,
                        () => this.pageMetrics(),
                        { lifecycleGeneration }
                    )
                requireCurrent()
                if (!metrics || !Number.isFinite(metrics.pages) || metrics.pages < 3) {
                    return { ok: false, committed: false, moved: false, reason: 'unsettledMetrics', ...buildSnapshotFields() }
                }
                const parsedTargetPage = Number(targetPage)
                if (targetPage == null || targetPage === '' || !Number.isFinite(parsedTargetPage)) {
                    return { ok: false, committed: false, moved: false, reason: 'invalidTargetPage', ...buildSnapshotFields() }
                }
                const clampedPage = Math.max(1, Math.min(metrics.pages - 2, Math.trunc(parsedTargetPage)))
                // Even an older jump may have moved the viewport off the settled page.
                const jumped = this.#liveSlideJumpTarget?.sectionIndex === this.#index
                if (jumped) this.clearLiveSlideJumpTarget()
                if (clampedPage === metrics.page && !jumped) {
                    return { ok: true, committed: true, moved: false, ...buildSnapshotFields() }
                }
                this.#dispatchForegroundPageTurnActivity(normalizedDir > 0 ? 'forward' : 'backward', {
                    input: 'slide', source: 'paginator.slide',
                })
                await this.#scrollToPage(clampedPage, 'page', false, metrics, requireCurrent)
                requireCurrent()
                if (!this.isNativeSlideTurnSupersededByLiveJump(seq, 'sameSection') && typeof requestAnimationFrame === 'function') {
                    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)))
                }
                const fields = buildSnapshotFields()
                this.#lastSettledPageTurn = {
                    direction: normalizedDir > 0 ? 'forward' : 'backward',
                    settledAt: manabiPerfNow(),
                    index: this.#index,
                    page: fields.pageIndex ?? clampedPage,
                }
                this.#scheduleNeighborPrefetch('page-turn.within-section')
                return { ok: true, committed: true, moved: true, ...fields }
            } finally {
                this.#pendingPageTurnDirection = null
                this.#locked = false
            }
        } catch (error) {
            return { ok: false, committed: true, moved: false, error: error?.message ?? String(error), ...buildSnapshotFields() }
        } finally {
            this.#nativeChainedCommitActive = false
            if (kind === 'crossChapter') this.cancelNativeChapterTurn(seq)
        }
    }
    #buildNativeSlideTurn({ preview, sequence, direction, activeIndex, currentPage = null, beforeMetrics = null, page, pages, kind, current, cleanup, commitTurn, bridge, meta }) {
        let resolveFinish = () => {}
        let rejectFinish = () => {}
        let finishOptions = {}
        let commitStartHandler = null
        const completionPromise = new Promise((resolve, reject) => {
            resolveFinish = resolve
            rejectFinish = reject
        })
        // Prevent unhandledrejection if native completes and throws before JS awaits completionPromise.
        completionPromise.catch(() => {})
        if (this.#top?.style) {
            this.#top.style.transform = ''
        }
        this.#currentSlideTopTranslateX = 0
        preview.ready = true
        preview.nativeManaged = true
        preview.nativeSeq = sequence
        preview.nativeCompleted = false
        preview.isChapterLoading = kind === 'crossChapter'
        preview.covering = false
        preview.resolveNativeCancelled = () => {
            this.#pendingNativeSlideTurns.delete(sequence)
            resolveFinish(false)
        }
        this.#pendingNativeSlideTurns.set(sequence, {
            createdAtLiveJumpGeneration: this.#liveJumpGeneration,
            preview,
            cleanup,
            commitTurn,
            kind,
            beforeMetrics: beforeMetrics
                ? { ...beforeMetrics, doc: beforeMetrics.doc ?? this.#view?.document ?? null }
                : null,
            resolveFinish,
            rejectFinish,
            completing: false,
            getOptions: () => finishOptions,
            onCommitStart: () => commitStartHandler?.(),
        })
        const isTouch = meta?.isTouch === true
        const initialProgress = Number.isFinite(meta?.progress) ? Math.max(0, Math.min(1, meta.progress)) : 0
        bridge.postMessage({
            action: 'begin',
            seq: sequence,
            sectionIndex: activeIndex,
            page: Number.isFinite(currentPage) ? currentPage : (this.#settledSlideMetrics?.page ?? (page - direction)),
            targetPage: page,
            totalPages: pages,
            direction,
            reading: this.pageTurnDirection,
            kind,
            isTouch,
            deferredTouchFlick: meta?.deferredTouchFlick === true,
            ...(meta?.isSideButton === true ? { isSideButton: true } : {}),
            ...(Number.isFinite(meta?.touchStartEpochMs) ? { touchStartEpochMs: meta.touchStartEpochMs } : {}),
            progress: initialProgress,
            themeBackground: this.#resolvedSlideThemeBackground(),
            hasPrevSection: this.#adjacentIndex(-1) != null,
            hasNextSection: this.#adjacentIndex(1) != null,
        })
        return {
            nativeManaged: true,
            rubberBand: kind === 'rubberBand',
            isChapterLoading: kind === 'crossChapter',
            update: (progress, updateMeta = null) => {
                if (!current()) return false
                const clamped = Number.isFinite(progress) ? Math.max(0, Math.min(1, progress)) : 0
                // Active touch drags are tracked directly at 120Hz in UIKit with zero IPC;
                // avoid dirtying DOM attributes/styles underneath the native overlay every move.
                if (updateMeta?.isTouch !== true) {
                    this.dataset.turnProgress = String(direction * clamped)
                    bridge.postMessage({ action: 'update', seq: sequence, progress: clamped })
                }
                return true
            },
            awaitNativeFinish: async ({ commit, velocity, fromTouch, force = false, options, onCommitStart = null }) => {
                finishOptions = options ?? {}
                commitStartHandler = typeof onCommitStart === 'function' ? onCommitStart : null
                if (commit && kind === 'crossChapter' && current() && MANABI_ENABLE_SIMPLIFIED_SECTION_LOADING) {
                    const index = this.#adjacentIndex(direction)
                    if (index != null) {
                        // Acquire the section during the native settle. The foreground
                        // transaction still owns iframe creation, layout and relocation.
                        this.#prepareChapterLoad({ seq: sequence, sectionIndex: activeIndex, direction, index })
                    }
                }
                if (!fromTouch || force) {
                    bridge.postMessage({
                        action: 'finish',
                        seq: sequence,
                        commit: Boolean(commit),
                        velocity: velocity === null || !Number.isFinite(velocity) ? null : velocity,
                        force: Boolean(force),
                    })
                }
                return await completionPromise
            },
            preemptNativeSettle: () => {
                bridge.postMessage({ action: 'preempt', seq: sequence })
            },
            cancel: () => {
                bridge.postMessage({ action: 'cancel', seq: sequence, force: false })
                cleanup(false)
            },
            commit: async options => {
                finishOptions = options ?? {}
                const outcome = await this.completeNativeSlideTurn(sequence, true)
                return outcome.moved
            },
        }
    }
    get pageTurnDirection() {
        // Spine progression owns horizontal gesture and page-sheet direction.
        // Chapter writing mode controls layout; vertical-lr must not reverse
        // an explicitly LTR book's next-page motion.
        return pageTurnDirectionForSpine(this.bookDir)
    }
    preemptSlideSettle() {
        return this.#slideController?.preemptSettle?.() === true
    }
    #cancelSlideInteraction() {
        if (this.#slideController?.committing) return
        this.#slideController?.cancel()
        this.cancelPageTurn()
    }
    #disposeSlideSurface(preview) {
        const cleanupError = disposePageTurnPreviewSurface(preview)
        if (cleanupError) this.dispatchEvent(new CustomEvent('pageturnerror', { detail: cleanupError }))
    }
    #cancelSlidePreviewPrewarm() {
        clearTimeout(this.#slidePrewarmTimer)
        this.#slidePrewarmTimer = null
        if (this.#slidePrewarmAbort) {
            this.#slidePrewarmAbort.abort()
            this.#slidePrewarmAbort = null
        }
    }
    #drainPreviewMutations(preview) {
        if (!preview?.surfaceState) return false
        if (preview.surfaceState.dirty) return false
        const buffered = preview.surfaceState.pendingMutations
        const live = preview.observer?.takeRecords?.() ?? []
        const hasBuffered = buffered && buffered.length > 0
        if (!hasBuffered && live.length === 0) return true
        const combined = hasBuffered ? buffered.concat(live) : live
        if (preview.ready && preview.view?.document
            && syncPageTurnPreviewSegmentMutations(combined, document, preview.view.document, preview.activeDocument)) {
            if (buffered) buffered.length = 0
            return true
        }
        preview.surfaceState.dirty = true
        if (buffered) buffered.length = 0
        return false
    }
    #scheduleSlidePreviewPrewarm() {
        this.#cancelSlidePreviewPrewarm()
        if (this.#nativeSlideBridge()) return
        if (!this.#slideController || this.#isCacheWarmer || this.scrolled || this.#destroyed) return
        if (typeof window !== 'undefined'
            && window.matchMedia?.('(prefers-reduced-motion: reduce)')?.matches) return
        const timer = setTimeout(() => {
            if (this.#slidePrewarmTimer !== timer) return
            this.#slidePrewarmTimer = null
            void this.#prewarmSlidePreview()
        }, MANABI_SLIDE_PREVIEW_PREWARM_DELAY_MS)
        timer?.unref?.()
        this.#slidePrewarmTimer = timer
    }
    async #prewarmSlidePreview() {
        if (!this.#slideController || this.#isCacheWarmer || this.scrolled || this.#destroyed
            || this.navigationInFlight || this.#isLoading || this.#slidePreview || this.#slideCache
            || this.bookEndcap?.visible || !this.#view?.document?.body) return
        const settled = this.#settledSlideMetrics
        const activeView = this.#view
        const activeIndex = this.#index
        if (!settled || settled.index !== activeIndex || settled.doc !== activeView.document
            || settled.pages < 4) return
        if (!supportsPageTurnPreviewDocument(activeView.document)) return
        if (activeView.document.getElementsByTagName('*').length > MANABI_MAX_SLIDE_PREVIEW_ELEMENTS) return
        const layoutKey = JSON.stringify(activeView.layout)
        const abort = new AbortController()
        this.#slidePrewarmAbort = abort
        const preview = { abort }
        const isStillValid = () => !abort.signal.aborted
            && this.#slidePrewarmAbort === abort
            && !this.#destroyed
            && !!this.#slideController
            && !this.scrolled
            && !this.navigationInFlight
            && !this.#isLoading
            && !this.#slidePreview
            && !this.#slideCache
            && this.#view === activeView
            && this.#index === activeIndex
        const requireStillValid = () => { if (!isStillValid()) throw new Error('slidePreviewPrewarmCancelled') }
        let readyTimer
        const cancelled = new Promise(resolve => {
            abort.signal.addEventListener('abort', resolve, { once: true })
        })
        const deadline = new Promise((_, reject) => {
            readyTimer = setTimeout(() => reject(new Error('slidePreviewPrewarmTimeout')),
                MANABI_SLIDE_PREVIEW_READY_TIMEOUT_MS)
            readyTimer?.unref?.()
        })
        const waitForPrewarm = operation => Promise.race([cancelled, deadline, operation])
        try {
            await this.#populateSameSectionPreviewSurface({
                preview, activeView, index: activeIndex, layoutKey,
                waitForPreview: waitForPrewarm,
                current: isStillValid,
                requireCurrent: requireStillValid,
            })
            if (!isStillValid() || !this.#drainPreviewMutations(preview)) {
                this.#disposeSlideSurface(preview)
                return
            }
            preview.stylesheetKey = pageTurnPreviewStylesheetKey(activeView.document)
            preview.sheet.style.visibility = 'hidden'
            preview.sheet.style.removeProperty('transform')
            preview.surfaceState.reposition = null
            this.#slideCache = preview
        } catch {
            this.#disposeSlideSurface(preview)
        } finally {
            clearTimeout(readyTimer)
            if (this.#slidePrewarmAbort === abort) this.#slidePrewarmAbort = null
        }
    }
    async #populateSameSectionPreviewSurface({
        preview, activeView, index, layoutKey, waitForPreview, requireCurrent,
    }) {
        const sourceDoc = activeView.document
        const baseURL = sourceDoc.baseURI
        const surface = createPageTurnPreviewSurface(this.#top, this.#container, this.#header, this.#footer)
        Object.assign(preview, surface, { index, layoutKey, stylesheetKey: null, activeDocument: sourceDoc })
        const { sheet, container } = surface
        this.#root.append(sheet)
        const surfaceState = preview.surfaceState = { dirty: false, reposition: null, pendingMutations: [] }
        // Observe before copying; native visual hydration can mutate the source
        // while preview styles, fonts or layout are pending. Pure tracking/theme
        // attribute mutations are buffered during clone setup and mirrored into
        // the cached preview once ready so page turns keep the cache hot.
        preview.observer = new MutationObserver(records => {
            if (surfaceState.dirty) {
                const active = this.#slidePreview
                if (active?.surfaceState === surfaceState) {
                    synchronizePageTurnPreviewTheme(document, active.view?.document)
                }
                return
            }
            if (preview.ready && preview.view?.document) {
                const combined = surfaceState.pendingMutations.length > 0
                    ? surfaceState.pendingMutations.concat(records)
                    : records
                if (syncPageTurnPreviewSegmentMutations(combined, document, preview.view.document, sourceDoc)) {
                    surfaceState.pendingMutations.length = 0
                    return
                }
            } else if (records.every(record => canBufferPageTurnPreviewMutation(record, document, sourceDoc))) {
                surfaceState.pendingMutations.push(...records)
                return
            }
            surfaceState.dirty = true
            surfaceState.pendingMutations.length = 0
            const active = this.#slidePreview
            if (active?.surfaceState === surfaceState) {
                synchronizePageTurnPreviewTheme(document, active.view?.document)
            }
        })
        preview.observer.observe(sourceDoc.documentElement, {
            subtree: true, childList: true, attributes: true, characterData: true,
        })
        preview.observer.observe(document.body, {
            attributes: true, attributeFilter: pageTurnPreviewThemeAttributes,
        })
        const view = new View({ container, isCacheWarmer: false, isPreview: true,
            onBeforeExpand: async () => {}, onExpand: async () => surfaceState.reposition?.() })
        preview.view = view
        container.append(view.element)
        await waitForPreview(view.loadPreview(sourceDoc, baseURL, async doc => {
            requireCurrent()
            await this.#installStyleElementsForDocument(doc)
            requireCurrent()
            this.#applyStylesToDocument(doc)
            // Apply the publication's language and current reader paint
            // settings without admitting a live document or sidecars.
            this.dispatchEvent(new CustomEvent('pageturnpreviewload', {
                detail: { doc, index, sameSection: true },
            }))
            requireCurrent()
            synchronizePageTurnPreviewTheme(document, doc)
        }, directionInfo => {
            requireCurrent()
            preview.direction = applySlidePreviewDirection(sheet, directionInfo, {
                flow: activeView.layout.flow,
                enableColumnizationOptimizations: MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS,
                prepareLayoutMeasurement: manabiPreparePaginatorLayoutMeasurement,
            })
            return this.#slidePreviewLayout(view, activeView.layout, preview.direction, container)
        }))
        requireCurrent()
        await waitForPreview(Promise.all([
            view.document.fonts?.ready,
            ...Array.from(view.document.images, image => image.decode?.().catch(() => {})),
        ]))
        requireCurrent()
        await waitForPreview(view.expand())
        requireCurrent()
        preview.ready = true
        this.#drainPreviewMutations(preview)
    }
    cancelPageTurn(keepSurface = false) {
        this.#cancelChapterLoad()
        this.#cancelSlidePreviewPrewarm()
        const sequence = ++this.#slideSequence
        const preview = this.#slidePreview
        this.#slidePreview = null
        if (!keepSurface) {
            this.#disposeSlideSurface(this.#slideCache)
            this.#slideCache = null
        }
        if (!preview) return sequence
        preview.covering = false
        this.#currentSlideTopTranslateX = 0
        for (const property of ['transform', 'z-index', 'will-change']) this.#top.style.removeProperty(property)
        preview.sheet?.style?.removeProperty?.('will-change')
        this.removeAttribute('data-turn-progress')
        if (preview.nativeManaged && Number.isInteger(preview.nativeSeq) && !preview.nativeCompleted) {
            this.#postNativeSlideControl({ action: 'cancel', seq: preview.nativeSeq, force: !keepSurface })
            preview.resolveNativeCancelled?.()
        }
        preview.abort.abort()
        preview.resolveCancelled?.()
        preview.lift?.remove()
        preview.shade?.remove()
        preview.edgeShadow?.remove()
        const isCleanForCache = !this.#nativeSlideBridge() && keepSurface && preview.ready && !preview.isChapterLoading
            && this.#drainPreviewMutations(preview) && !this.#destroyed
        if (isCleanForCache) {
            preview.stylesheetKey ??= preview.activeDocument
                ? pageTurnPreviewStylesheetKey(preview.activeDocument)
                : null
            this.#disposeSlideSurface(this.#slideCache)
            this.#slideCache = preview
            preview.sheet.style.visibility = 'hidden'
            preview.sheet.style.removeProperty('transform')
            preview.surfaceState.reposition = null
        } else this.#disposeSlideSurface(preview)
        this.dispatchEvent(new Event('pageturnpreviewend'))
        if (!this.#slideCache && !this.#slidePreview && this.#slideController
            && !this.#destroyed && !this.#isLoading && !this.navigationInFlight
            && (this.#settledSlideMetrics?.pages ?? 0) >= 4) {
            this.#scheduleSlidePreviewPrewarm()
        }
        return sequence
    }
    get pageTurnPreviewActive() { return this.#slidePreview !== null }
    get pageTurnPreviewCovering() { return this.#slidePreview?.covering === true }
    paintPendingPageTurn(direction, progress) {
        const preview = this.#slidePreview
        if (this.#destroyed || !preview || preview.ready || direction !== 1) return false
        const width = this.getBoundingClientRect().width
        const pose = slideGeometry(progress, direction, this.pageTurnDirection, width)
        this.#currentSlideTopTranslateX = pose.currentX
        this.#top.style.transform = `translate3d(${pose.currentX}px,0,0)`
        this.#top.style.zIndex = '2'
        return true
    }
    #slidePreviewLayout(view, activeLayout, directionInfo = null, container = null) {
        // Match #beforeRender's media and typography decisions without changing
        // the live paginator's direction, marginals, anchor or metric caches.
        view.document?.documentElement?.style?.setProperty('--_max-inline-size', CSS_DEFAULTS.maxInlineSizePx)
        const isSingleMedia = MANABI_ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION
            && this.#isSingleMediaElementWithoutText(view)
        view.document.body.classList.toggle('reader-is-single-media-element-without-text', isSingleMedia)
        return computeSlidePreviewLayout({
            activeLayout,
            directionInfo: directionInfo ?? { vertical: this.#vertical },
            container,
            cssDefaults: CSS_DEFAULTS,
            enableColumnizationOptimizations: MANABI_ENABLE_COLUMNIZATION_OPTIMIZATIONS,
            isSingleMedia,
            inlineCharacterAdvance: this.#typographyMetrics(view).inlineCharacterAdvance,
            minInlineCharsForMulticolumn: MANABI_MIN_INLINE_CHARS_FOR_MULTICOLUMN,
        })
    }
    #buildEdgeRubberBandSlideTurn({ direction, current, cleanup }) {
        const width = this.getBoundingClientRect().width
        this.#top.style.willChange = 'transform'
        return {
            rubberBand: true,
            update: progress => {
                if (!current()) return false
                const offset = edgeRubberBandOffset(progress, direction, this.pageTurnDirection, width)
                this.#currentSlideTopTranslateX = offset
                paintEdgeRubberBand(this.#top, offset)
                this.dataset.turnProgress = String(direction * progress)
                return true
            },
            cancel: () => cleanup(),
            commit: async () => { cleanup(false); return false },
        }
    }
    #buildChapterLoadingSlideTurn({ preview, direction, current, cleanup, commitTurn }) {
        const surface = createPageTurnChapterLoadingSurface(this.#top)
        Object.assign(preview, surface, { ready: true, isChapterLoading: true, covering: false })
        const { sheet, lift, shade, edgeShadow } = surface
        this.#root.append(sheet)
        if (lift) this.#top.append(lift)
        this.#top.append(shade)
        if (edgeShadow) this.#root.append(edgeShadow)
        this.#top.style.willChange = 'transform'
        sheet.style.willChange = 'transform'
        const width = this.getBoundingClientRect().width
        const paperLuma = parseCSSColorLuma(this.#resolvedSlideThemeBackground())
        const paperLiftMax = paperLiftStrength(paperLuma)
        const nearBlack = isNearBlackPaperLuma(paperLuma)
        const update = progress => {
            if (!current()) return false
            const reading = this.pageTurnDirection
            const pose = slideGeometry(progress, direction, reading, width, paperLiftMax)
            this.#currentSlideTopTranslateX = pose.currentX
            paintPageTurnPreview(this.#top, preview, pose, direction, reading, width, { nearBlack })
            this.dataset.turnProgress = String(direction * pose.progress)
            return true
        }
        update(0)
        return {
            isChapterLoading: true,
            update,
            cancel: () => cleanup(false),
            commit: async options => {
                if (!current()) return false
                update(1)
                this.#top.style.zIndex = '1'
                this.#top.style.removeProperty('transform')
                sheet.style.zIndex = '3'
                preview.covering = true
                try {
                    const result = await commitTurn(options)
                    const settle = this.#lastDisplaySettlePromise
                    if (result && settle && !this.#destroyed && this.#slidePreview === preview) {
                        await settle
                    }
                    return result
                } finally {
                    cleanup(false)
                }
            },
        }
    }
    #buildSameSectionSlideTurn({ preview, direction, page, metrics, current, locationIsCurrent, cleanup, commitTurn }) {
        const { sheet, container, header, footer, lift, shade, edgeShadow, view } = preview
        if (lift) this.#top.append(lift)
        this.#top.append(shade)
        if (edgeShadow) this.#root.append(edgeShadow)
        this.#top.style.willChange = 'transform'
        sheet.style.willChange = 'transform'
        header.replaceChildren(...Array.from(this.#header.childNodes, node => node.cloneNode(true)))
        footer.replaceChildren(...Array.from(this.#footer.childNodes, node => node.cloneNode(true)))
        const previewRTL = preview.direction?.rtl ?? metrics.rtl
        const previewVertical = preview.direction?.vertical ?? this.#vertical
        const expanded = view.expandedMetrics
        const pages = Math.round(view.element.getBoundingClientRect()[expanded.side] / expanded.size)
        let targetPage = page
        if (targetPage === -1) targetPage = Math.max(1, pages - 2)
        const negativeScroll = previewRTL && expanded.scrollProp === 'scrollLeft'
        preview.surfaceState.reposition = () => {
            if (!current()) return
            container[expanded.scrollProp] = expanded.size * (negativeScroll ? -targetPage : targetPage)
        }
        preview.surfaceState.reposition()
        header.style.visibility = !previewVertical && targetPage > 1 ? 'visible' : 'hidden'
        const width = this.getBoundingClientRect().width
        const paperLuma = parseCSSColorLuma(this.#resolvedSlideThemeBackground())
        const paperLiftMax = paperLiftStrength(paperLuma)
        const nearBlack = isNearBlackPaperLuma(paperLuma)
        const update = progress => {
            if (!current()) return false
            const reading = this.pageTurnDirection
            const pose = slideGeometry(progress, direction, reading, width, paperLiftMax)
            this.#currentSlideTopTranslateX = pose.currentX
            paintPageTurnPreview(this.#top, preview, pose, direction, reading, width, { nearBlack })
            this.dataset.turnProgress = String(direction * pose.progress)
            return true
        }
        update(0)
        return {
            update,
            cancel: () => cleanup(),
            commit: async options => {
                if (!current()) return false
                // The opaque incoming preview sheet covers the live sheet at
                // z-index 3 while the native transaction measures untransformed
                // geometry and commits. Keep #top visibility intact so WebKit
                // does not inherit visibility:hidden into the new chapter iframe
                // during didDisplay renderability checks.
                update(1)
                this.#top.style.zIndex = '1'
                this.#top.style.removeProperty('transform')
                sheet.style.zIndex = '3'
                preview.covering = true
                try {
                    return await commitTurn(options)
                } finally {
                    cleanup(locationIsCurrent())
                }
            },
        }
    }
    preparePageTurnSync(direction, meta = null) {
        if (direction !== -1 && direction !== 1) return null
        if (this.#slidePreview || this.#destroyed || this.#snapshotPeekActive || this.navigationInFlight || this.scrolled || this.#isLoading
            || this.bookEndcap?.visible || !this.#view?.document?.body) return null
        const activeView = this.#view
        const activeIndex = this.#index
        const settled = this.#settledSlideMetrics
        if (!settled
            || settled.index !== activeIndex
            || settled.doc !== activeView.document
            || settled.scrolled !== false
            || settled.vertical !== this.#vertical
            || settled.rtl !== this.#rtl
            || !settled.scrollProp
            || Math.abs(Math.abs(this.#container?.[settled.scrollProp] ?? 0) - settled.start) >= 1) {
            return null
        }
        let index = activeIndex
        let page = settled.page + direction
        if (page < 1 || page > settled.pages - 2) {
            index = this.#adjacentIndex(direction)
            page = direction > 0 ? 1 : -1
        }
        // End-of-book forward falls through to async preparePageTurn for endcap handoff.
        if (index == null && direction > 0) return null

        const bridge = this.#nativeSlideBridge()
        let reusableCache = null
        if (!bridge && index === activeIndex) {
            if (!supportsPageTurnPreviewDocument(activeView.document)) return null
            const cached = this.#slideCache
            const layoutKey = JSON.stringify(activeView.layout)
            const candidateCacheMatches = cached?.activeDocument === activeView.document
                && cached.index === index && cached.layoutKey === layoutKey
                && this.#drainPreviewMutations(cached)
            if (!candidateCacheMatches) return null
            const stylesheetKey = pageTurnPreviewStylesheetKey(activeView.document)
            if (cached.stylesheetKey !== stylesheetKey) return null
            reusableCache = cached
        }

        this.#cancelChapterLoad()
        this.#cancelSlidePreviewPrewarm()
        if (reusableCache) this.#slideCache = null
        const sequence = ++this.#slideSequence
        const preview = { abort: new AbortController() }
        this.#slidePreview = preview
        const locationIsCurrent = () => !this.#destroyed && this.#view === activeView && this.#index === activeIndex
        const current = () => this.#slideSequence === sequence && this.#slidePreview === preview && locationIsCurrent()
        const cleanup = (keepSurface = true) => { if (this.#slidePreview === preview) this.cancelPageTurn(keepSurface) }
        const commitTurn = options => this.#turnPage(direction, undefined, {
            ...options, navigationSource: options?.navigationSource ?? 'paginator.slide',
            slidePreviewCommit: true,
            slidePreview: preview,
        })
        this.dispatchEvent(new Event('pageturnpreviewstart'))
        if (!current()) {
            this.#disposeSlideSurface(reusableCache)
            return null
        }

        if (bridge) {
            const kind = index == null ? 'rubberBand' : (index !== activeIndex ? 'crossChapter' : 'sameSection')
            const nativeTurn = this.#buildNativeSlideTurn({
                preview, sequence, direction, activeIndex, currentPage: settled.page, beforeMetrics: settled, page, pages: settled.pages,
                kind, current, cleanup, commitTurn, bridge, meta,
            })
            // Dispatch navigation visibility after posting native beginSlide so native
            // captures pre-slide chrome label visibility before any auto-hide arrives.
            this.#dispatchForegroundPageTurnActivity(direction > 0 ? 'forward' : 'backward', {
                input: 'slide', source: 'paginator.slide',
            })
            if (!current()) {
                nativeTurn?.cancel?.()
                return null
            }
            return nativeTurn
        }

        this.#dispatchForegroundPageTurnActivity(direction > 0 ? 'forward' : 'backward', {
            input: 'slide', source: 'paginator.slide',
        })
        if (!current()) {
            this.#disposeSlideSurface(reusableCache)
            return null
        }

        if (index == null) {
            preview.ready = true
            return this.#buildEdgeRubberBandSlideTurn({ direction, current, cleanup })
        }
        if (index !== activeIndex) {
            return this.#buildChapterLoadingSlideTurn({ preview, direction, current, cleanup, commitTurn })
        }
        Object.assign(preview, reusableCache, { abort: preview.abort, resolveCancelled: preview.resolveCancelled })
        preview.covering = false
        return this.#buildSameSectionSlideTurn({
            preview, direction, page, metrics: settled, current, locationIsCurrent, cleanup, commitTurn,
        })
    }
    #pendingEndcapHandoff = null
    #hasPageTrackingSample = false
    pageTrackingDidPublish(hasSample) {
        this.#hasPageTrackingSample = hasSample
        if (hasSample) this.#pendingEndcapHandoff?.()
    }
    // Slide the two live shell siblings. Neither the snapshot ring nor the
    // publication's page metrics have a synthetic page for this location.
    #buildEndcapTurn({ preview, direction, current, cleanup, commitTurn }) {
        const endcap = this.bookEndcap
        this.#pendingEndcapHandoff?.()
        // Only a publication for this return can replace the moving controls.
        if (direction < 0) this.#hasPageTrackingSample = false
        if (preview.abort.signal.aborted) {
            return { update: () => false, cancel: () => cleanup(false), commit: async () => false }
        }
        const { publication, element } = endcap
        const width = this.getBoundingClientRect().width
        const reading = this.pageTurnDirection
        const bridge = this.#nativeSlideBridge()
        const resolvedThemeBackground = this.#resolvedSlideThemeBackground()
        // The native receiver outlives replaced paginator instances.
        const motionIdentity = bridge && {
            action: 'endcapSlide', seq: ++endcapSlideSequence, direction, reading,
            documentStartedAtMs: readerDocumentStartedAtMs(element.ownerDocument.defaultView),
            packageURL: String(globalThis.manabiLoadEBookURL || ''),
            themeBackground: resolvedThemeBackground || null,
        }
        const publishMotion = motion => {
            try { bridge?.postMessage?.({ ...motionIdentity, ...motion }) } catch {}
        }
        let lastProgress = null
        let domCleaned = false
        const shade = element.ownerDocument.createElement('div')
        shade.className = 'manabi-endcap-shade'
        const chapterBackdrop = element.ownerDocument.createElement('div')
        chapterBackdrop.className = 'manabi-endcap-chapter-backdrop'
        // Transfer pending motion from the inner sheet to its ancestor.
        this.#top.style.removeProperty('transform')
        this.#top.style.removeProperty('z-index')
        const originalTransform = publication.style.transform
        const teardownDom = () => {
            if (domCleaned) return
            domCleaned = true
            try { publication.style.transform = originalTransform } catch {}
            try { publication.classList.remove('manabi-endcap-card') } catch {}
            try { chapterBackdrop.remove() } catch {}
            try { element.style.removeProperty('transform') } catch {}
            try { element.removeAttribute('data-endcap-sliding') } catch {}
            try { element.removeAttribute('data-preview') } catch {}
            try { element.removeAttribute('aria-hidden') } catch {}
            try { shade.remove() } catch {}
        }
        const finishTurn = () => {
            if (this.#slidePreview === preview) cleanup(false)
            else {
                teardownDom()
                if (!preview.abort.signal.aborted) preview.abort.abort()
            }
        }
        preview.abort.signal.addEventListener('abort', () => {
            teardownDom()
            if (lastProgress === null) return
            const visible = endcap.visible
            const settle = () => publishMotion({ phase: 'settled', endcapVisible: visible })
            if (this.#destroyed || direction > 0 || visible || this.#hasPageTrackingSample
                || !window.webkit?.messageHandlers?.ebookNativeMarkReadState) {
                settle()
                return
            }
            // Leaving the endcap requests a new chapter projection. The cached
            // card is noninteractive and already at x=0. Retire it after the
            // live page publishes its controls, without delaying navigation.
            const release = () => {
                if (this.#pendingEndcapHandoff !== release) return
                this.#pendingEndcapHandoff = null
                clearTimeout(deadline)
                settle()
            }
            this.#pendingEndcapHandoff = release
            const deadline = setTimeout(release, 500)
        }, { once: true })
        const update = progress => {
            if (!current() || this.bookEndcap !== endcap || endcap.visible !== (direction < 0)) return false
            const pose = slideGeometry(progress, direction, reading, width)
            const forward = direction > 0
            this.#currentSlideTopTranslateX = forward ? pose.currentX : pose.neighborX
            const chapterTransform = `translate3d(${this.#currentSlideTopTranslateX}px,0,0)`
            publication.style.transform = chapterTransform
            chapterBackdrop.style.transform = chapterTransform
            if (pose.progress <= 0 || pose.progress >= 1) chapterBackdrop.setAttribute?.('data-resting', '')
            else chapterBackdrop.removeAttribute?.('data-resting')
            const endcapOffsetX = forward ? pose.neighborX : pose.currentX
            const endcapShade = forward ? pose.neighborShade : pose.currentShade
            element.style.transform = `translate3d(${endcapOffsetX}px,0,0)`
            shade.style.opacity = String(endcapShade)
            if (bridge && pose.progress !== lastProgress) {
                lastProgress = pose.progress
                publishMotion({
                    phase: 'moving', progress: pose.progress, endcapVisible: endcap.visible,
                    chapterOffsetX: this.#currentSlideTopTranslateX, endcapOffsetX, endcapShade,
                })
            }
            return true
        }
        try {
            if (direction > 0) {
                element.setAttribute('aria-hidden', 'true')
                element.setAttribute('data-preview', '')
            }
            element.setAttribute('data-endcap-sliding', '')
            element.append(shade)
            publication.parentNode?.insertBefore(chapterBackdrop, publication)
            publication.classList.add('manabi-endcap-card')
            update(0)
        } catch (error) {
            teardownDom()
            throw error
        }
        return {
            update,
            cancel: finishTurn,
            commit: async options => {
                try {
                    if (!update(1)) return false
                    element.removeAttribute('aria-hidden')
                    return await commitTurn(options)
                } finally { finishTurn() }
            },
        }
    }
    async preparePageTurn(direction, meta = null) {
        if (this.#snapshotPeekActive || (direction !== -1 && direction !== 1)) return null
        this.cancelPageTurn(true)
        this.#cancelSlidePreviewPrewarm()
        if (this.#destroyed || this.navigationInFlight || this.scrolled || this.#isLoading
            || (this.bookEndcap?.visible && direction > 0) || !this.#view?.document?.body) return null
        const sequence = this.#slideSequence
        const activeView = this.#view
        const activeIndex = this.#index
        const preview = { abort: new AbortController() }
        const cancelled = new Promise(resolve => { preview.resolveCancelled = resolve })
        let readyTimer
        const deadline = new Promise((_, reject) => {
            readyTimer = setTimeout(() => reject(new Error('pageTurnPreviewNotReady')),
                MANABI_SLIDE_PREVIEW_READY_TIMEOUT_MS)
        })
        const waitForPreview = operation => Promise.race([cancelled, deadline, operation])
        this.#slidePreview = preview
        this.dispatchEvent(new Event('pageturnpreviewstart'))
        const locationIsCurrent = () => !this.#destroyed && this.#view === activeView && this.#index === activeIndex
        const current = () => this.#slideSequence === sequence && this.#slidePreview === preview && locationIsCurrent()
        const requireCurrent = () => { if (!current()) throw new Error('pageTurnPreviewCancelled') }
        const cleanup = (keepSurface = true) => { if (this.#slidePreview === preview) this.cancelPageTurn(keepSurface) }
        const commitTurn = options => this.#turnPage(direction, undefined, {
            ...options, navigationSource: options?.navigationSource ?? 'paginator.slide',
            slidePreviewCommit: true,
            slidePreview: preview,
        })
        const fallback = (isCurrent = current, cleanUp = cleanup) => {
            this.#top.style.removeProperty('transform')
            this.#top.style.removeProperty('z-index')
            return {
                instant: true,
                update: () => isCurrent(),
                cancel: () => cleanUp(),
                commit: async options => {
                    if (!isCurrent()) return false
                    try {
                        return await commitTurn(options)
                    } finally { cleanUp(false) }
                },
            }
        }
        try {
            const metrics = await waitForPreview(this.pageMetrics())
            requireCurrent()
            if (!Number.isFinite(metrics?.size) || metrics.size <= 0
                || !Number.isFinite(metrics.page) || !Number.isFinite(metrics.pages)) {
                cleanup()
                return null
            }
            let index = activeIndex
            let page = metrics.page + direction
            if (page < 1 || page > metrics.pages - 2) {
                index = this.#adjacentIndex(direction)
                page = direction > 0 ? 1 : -1
            }
            if (this.bookEndcap?.visible || (index == null && direction > 0)) {
                const turn = this.bookEndcap?.element && meta?.allowBookEndcap !== false
                    ? this.#buildEndcapTurn({ preview, direction, current, cleanup, commitTurn })
                    : fallback()
                this.#dispatchForegroundPageTurnActivity(direction > 0 ? 'forward' : 'backward', {
                    input: 'slide', source: 'paginator.slide',
                })
                if (!current()) {
                    turn?.cancel?.()
                    return null
                }
                return turn
            }
            const bridge = this.#nativeSlideBridge()
            if (bridge) {
                const kind = index == null ? 'rubberBand' : (index !== activeIndex ? 'crossChapter' : 'sameSection')
                const nativeTurn = this.#buildNativeSlideTurn({
                    preview, sequence, direction, activeIndex, currentPage: metrics.page, beforeMetrics: metrics, page, pages: metrics.pages,
                    kind, current, cleanup, commitTurn, bridge, meta,
                })
                this.#dispatchForegroundPageTurnActivity(direction > 0 ? 'forward' : 'backward', {
                    input: 'slide', source: 'paginator.slide',
                })
                if (!current()) {
                    nativeTurn?.cancel?.()
                    return null
                }
                return nativeTurn
            }
            this.#dispatchForegroundPageTurnActivity(direction > 0 ? 'forward' : 'backward', {
                input: 'slide', source: 'paginator.slide',
            })
            requireCurrent()
            // At the very start of the book, provide subtle rubber-band
            // resistance instead of a frozen screen.
            if (index == null) {
                if (direction < 0) {
                    preview.ready = true
                    return this.#buildEdgeRubberBandSlideTurn({ direction, current, cleanup })
                }
                return fallback()
            }
            // Cross-chapter turns peek a themed page with a centered progress
            // spinner and only load the destination chapter after slide commit.
            if (index !== activeIndex) {
                return this.#buildChapterLoadingSlideTurn({ preview, direction, current, cleanup, commitTurn })
            }
            // Check before cache reuse too: adopted sheets and canvas pixels
            // can change without notifying the source mutation observer.
            if (!supportsPageTurnPreviewDocument(activeView.document)) return fallback()
            // Reuse only a fully prepared surface for this exact document,
            // section and layout. Source mutations make the visual cache stale.
            const layoutKey = JSON.stringify(activeView.layout)
            const cached = this.#slideCache
            this.#slideCache = null
            const candidateCacheMatches = cached?.activeDocument === activeView.document
                && cached.index === index && cached.layoutKey === layoutKey
                && this.#drainPreviewMutations(cached)
            const stylesheetKey = candidateCacheMatches
                ? pageTurnPreviewStylesheetKey(activeView.document)
                : null
            const reuse = candidateCacheMatches && cached.stylesheetKey === stylesheetKey
            if (reuse) {
                Object.assign(preview, cached, { abort: preview.abort, resolveCancelled: preview.resolveCancelled })
                preview.covering = false
            } else this.#disposeSlideSurface(cached)
            if (!reuse) {
                if (activeView.document.getElementsByTagName('*').length > MANABI_MAX_SLIDE_PREVIEW_ELEMENTS) {
                    return fallback()
                }
                await this.#populateSameSectionPreviewSurface({
                    preview, activeView, index, layoutKey, waitForPreview, requireCurrent,
                })
            }
            return this.#buildSameSectionSlideTurn({
                preview, direction, page, metrics, current, locationIsCurrent, cleanup, commitTurn,
            })
        } catch (error) {
            if (!current()) return null
            const fallbackSequence = this.cancelPageTurn()
            this.dispatchEvent(new CustomEvent('pageturnerror', { detail: error }))
            // A preview is optional paint. Failure must not disable page turns;
            // the normal renderer still owns navigation and its error result.
            return fallback(
                () => this.#slideSequence === fallbackSequence && locationIsCurrent(),
                () => { if (this.#slideSequence === fallbackSequence) this.cancelPageTurn() },
            )
        } finally {
            clearTimeout(readyTimer)
        }
    }
    async prev(distance, options = {}) {
        return this.#slideController && !this.scrolled && distance == null && (!this.bookEndcap?.visible || options?.allowBookEndcap !== false)
            ? this.#slideController.turn(-1, options, () => this.#turnPage(-1, distance, options))
            : this.#turnPage(-1, distance, options)
    }
    async next(distance, options = {}) {
        return this.#slideController && !this.scrolled && distance == null && !this.bookEndcap?.visible
            ? this.#slideController.turn(1, options, () => this.#turnPage(1, distance, options))
            : this.#turnPage(1, distance, options)
    }
    async prevSection() {
        return await this.goTo({
            index: this.#adjacentIndex(-1)
        })
    }
    async nextSection(options = {}) {
        if (this.#adjacentIndex(1) == null && this.bookEndcap) {
            return options.allowBookEndcap === false ? false : await this.next(undefined, options)
        }
        return await this.goTo({
            index: this.#adjacentIndex(1)
        })
    }
    async firstSection() {
        const index = this.sections.findIndex(section => section.linear !== 'no')
        return await this.goTo({
            index
        })
    }
    async lastSection() {
        let index = -1
        for (let candidate = this.sections.length - 1; candidate >= 0; candidate--) {
            if (this.sections[candidate].linear !== 'no') {
                index = candidate
                break
            }
        }
        return await this.goTo({
            index
        })
    }
    getPageContentViewportRect() {
        if (this.scrolled) return null
        const { left, top } = this.getBoundingClientRect()
        const { offsetLeft, offsetTop, offsetWidth, offsetHeight } = this.#container
        // The grid insets the container by the page margins. Its layout
        // offsets stay fixed while the live page is translated during a turn.
        return {
            left: left + offsetLeft,
            top: top + offsetTop,
            width: offsetWidth,
            height: offsetHeight,
        }
    }
    getContents() {
        const view = this.#displayedView
        const state = view ? this.#viewDocumentDetails.get(view) : null
        // A staged view, or an iframe that has since navigated away from its
        // committed document, must not masquerade as displayed content.
        if (
            view
            && state?.committed === true
            && state.detail?.doc === view.document
            && Number.isInteger(state.detail?.index)
        ) return [{
            index: state.detail.index,
            overlayer: view.overlayer,
            doc: state.detail.doc,
            element: view.element,
            iframe: view.element?.querySelector?.('iframe') ?? null,
            isDisplayed: true,
        }]
        return []
    }
    get stagingDifferentSection() {
        return this.#displayedView != null && this.#displayedIndex !== this.#index
    }
    get displayedIndex() {
        return this.#displayedIndex
    }
    setStyles(styles) {
        if (styles == null) return
        if (styles !== this.#styles) this.#cancelSlideInteraction()
        this.#styles = styles
        this.#installStyleElementsForDocument(this.#view?.document)
        this.#applyStylesToDocument(this.#view?.document, styles)

        //        // NOTE: needs `requestAnimationFrame` in Chromium
        //        requestAnimationFrame(() =>
        //            this.#background.style.background = getBackground(this.#view.document))

        // needed because the resize observer doesn't work in Firefox
        //            this.#view?.document?.fonts?.ready?.then(async () => { await this.#view.expand() })
    }
    setBookContentStyles(stylesPromise) {
        this.#cancelSlideInteraction()
        this.#bookContentStylesPromise = Promise.resolve(stylesPromise)
        this.#applyBookContentStylesToDocument(
            this.#view?.document,
            this.#bookContentStylesPromise
        )
    }
    focusView() {
        this.#view?.document?.defaultView?.focus?.()
    }
    destroy() {
        if (this.#destroyed) return
        const lifecycleGeneration = this.#lifecycleGeneration
        this.#destroyed = true
        this.#resetSlideAndTurnRuntime()
        this.#lifecycleGeneration += 1
        this.#cancelLifecycleNavigation(lifecycleGeneration, 'rendererDestroyed')
        const directNavigationOwner = this.#directNavigationOwner
        this.#cancelDirectNavigation(directNavigationOwner, 'rendererDestroyed')
        this.#finishDirectNavigation(directNavigationOwner)
        const queuedPageTurn = this.#queuedPageTurn
        this.#queuedPageTurn = null
        queuedPageTurn?.resolve?.(rendererNavigationNotOwned('rendererDestroyed'))
        this.#pendingProvisionalRelocation = null
        this.#disconnectElementVisibilityObserver()
        this.#releaseContainerLifecycle()
        this.#releaseHostInputHandlers()
        this.#setLoading(false, 'paginator.destroy')
        clearTimeout(this.#prefetchTimer)
        this.#prefetchTimer = null
        for (const [index, entry] of this.#prefetchCache) {
            this.#releaseNeighborPrefetch(index, entry)
        }
        this.#prefetchCache = new Map()
        this.#unloadViewDocument(this.#view, 'paginator.destroy')
        this.#view?.destroy?.()
        this.#view = null
        this.#displayedView = null
        this.#displayedIndex = null
        this.#releaseAllDocumentInputHandlers()
        this.sections?.[this.#index]?.unload?.()
    }
    // Public navigation edge detection methods
    async canTurnPrev() {
        if (!this.#view) return false;
        if (this.bookEndcap?.visible) return true;
        if (this.scrolled) {
            return (await this.pageMetrics()).start > 0;
        }
        // If at the start page and no previous section, cannot turn
        const metrics = await this.pageMetrics()
        if (metrics.page <= 1 && this.#adjacentIndex(-1) == null) return false;
        return true;
    }
    async canTurnNext() {
        if (!this.#view) return false;
        if (this.bookEndcap) return !this.bookEndcap.visible;
        if (this.scrolled) {
            const metrics = await this.pageMetrics()
            return metrics.viewSize - metrics.end > 2;
        }
        // If at the end page and no next section, cannot turn
        const metrics = await this.pageMetrics()
        if (metrics.page >= metrics.pages - 2 && this.#adjacentIndex(1) == null) return false;
        return true;
    }

    // Public helpers for adjacent sections
    getHasPrevSection() {
        return this.#adjacentIndex(-1) != null;
    }
    getHasNextSection() {
        return this.#adjacentIndex(1) != null;
    }

    // Public: At first page of current section
    async isAtSectionStart() {
        return (await this.pageMetrics()).page <= 1;
    }
    // Public: At last page of current section
    async isAtSectionEnd() {
        const metrics = await this.pageMetrics()
        return metrics.page >= metrics.pages - 2;
    }
}

customElements.define('foliate-paginator', Paginator)
