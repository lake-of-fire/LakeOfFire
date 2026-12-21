import {
    getPrimaryRendererContent,
    getPrimaryRendererContentIndex,
} from './renderer-content.js'
import { paginatorAnchorForLocalPage } from './paginator-decisions.js'
import { parseSpineOnlyEpubCFI } from './ebook-restore-coordination.js'

const hasHistoryTextCFI = descriptor => typeof descriptor?.cfi === 'string'
    && descriptor.cfi.startsWith('epubcfi(') && parseSpineOnlyEpubCFI(descriptor.cfi) == null;

// History navigation and button availability must use the same anchor.
// A spine-only CFI cannot restore a scroll offset. Keep the text locator
// when available and the chapter-relative fraction otherwise.
export const historyPageAnchor = (descriptor, scrolled = descriptor?.scrolled) => {
    if (!Number.isInteger(descriptor?.sectionIndex)) return null;
    const hasTextCFI = hasHistoryTextCFI(descriptor);
    if (scrolled || descriptor.scrolled === true) {
        return !hasTextCFI && Number.isFinite(descriptor.fractionInSection)
            ? descriptor.fractionInSection : null;
    }
    if (!Number.isInteger(descriptor.localSectionIndex)
        || !Number.isInteger(descriptor.rendererTotal)
        || descriptor.rendererTotal < 1
        || (descriptor.rendererTotal === 1 && hasTextCFI)) return null;
    return paginatorAnchorForLocalPage({
        localPage: descriptor.localSectionIndex,
        textPageCount: descriptor.rendererTotal,
    });
};

// A chapter's page ratio can move past a passage after an image expands.
// Resolve the saved range in the destination document under the same renderer
// navigation. Never dispatch a second jump over a superseding user action.
export const historyRendererTarget = (descriptor, view, scrolled, current) => {
    const index = descriptor.sectionIndex;
    if (!Number.isInteger(index) || index < 0) return null;
    const fraction = historyPageAnchor(descriptor, scrolled);
    const samePagination = current?.sectionIndex === index && !scrolled && !descriptor.scrolled
        && Number.isInteger(current.rendererTotal) && current.rendererTotal === descriptor.rendererTotal;
    if (!hasHistoryTextCFI(descriptor) || (samePagination && fraction != null)) {
        return fraction == null ? null : { index, anchor: fraction };
    }
    const fallback = scrolled || descriptor.scrolled ? descriptor.fractionInSection
        : historyPageAnchor({ ...descriptor, cfi: null }, false);
    if (!Number.isFinite(fallback)) return null;
    let resolved;
    try { resolved = view.resolveCFI(descriptor.cfi); } catch { /* Use the saved chapter. */ }
    if (resolved?.index !== index || typeof resolved.anchor !== 'function') return { index, anchor: fallback };
    return { index, anchor: doc => {
        try { return resolved.anchor(doc) ?? fallback; } catch { return fallback; }
    } };
};

const MAX_RELOCATE_STACK = 50;
const FRACTION_EPSILON = 0.000001;
const EXPLICIT_RELOCATE_HISTORY_SOURCES = new Set([
    'bridge.goToReaderPage',
    'bridge.goToReaderLocation',
    'bridge.goToReaderPercent',
    'bridge.goToReaderHref',
    'goToPercent',
    'goToLocation',
    'goToHref',
    'relocate-button',
    'scrub-release',
]);

const MANABI_NAV_SENTINEL_ADJUST_ENABLED = true;

const normalizeSpineHrefForPageNum = (href) => {
    if (typeof href !== 'string') return null;
    const trimmed = href.trim();
    if (!trimmed) return null;
    const hashIndex = trimmed.indexOf('#');
    return hashIndex >= 0 ? trimmed.slice(0, hashIndex) : trimmed;
};

const getRendererContentHref = (renderer) => {
    const content = getPrimaryRendererContent(renderer);
    const datasetHref = content?.doc?.body?.dataset?.mnbSourceHref;
    if (typeof datasetHref === 'string' && datasetHref.trim()) {
        return datasetHref;
    }
    const locationHref = content?.doc?.location?.href;
    if (typeof locationHref !== 'string' || !locationHref.trim()) return null;
    try {
        const url = new URL(locationHref);
        const subpath = url.searchParams.get('subpath');
        return subpath && subpath.trim() ? subpath : null;
    } catch (_error) {
        return null;
    }
};

const deriveLocationIndexFromFraction = (fraction, total) => {
    if (typeof fraction !== 'number' || !isFinite(fraction)) return null;
    if (typeof total !== 'number' || !isFinite(total) || total <= 0) return null;
    const clampedFraction = Math.max(0, Math.min(1, fraction));
    const clampedTotal = Math.max(1, Math.round(total));
    if (clampedTotal <= 1) return 0;
    return Math.max(0, Math.min(clampedTotal - 1, Math.round(clampedFraction * (clampedTotal - 1))));
};

const flattenPageTargets = (items, collector = []) => {
    if (!Array.isArray(items)) return collector;
    for (const item of items) {
        if (!item) continue;
        collector.push(item);
        if (Array.isArray(item.subitems) && item.subitems.length) {
            flattenPageTargets(item.subitems, collector);
        }
    }
    return collector;
};

const ensurePageKey = (item, fallbackIndex = 0) => {
    if (!item) return null;
    if (item.__manabiPageKey) return item.__manabiPageKey;
    const key = item.href ?? `${item.label ?? 'page'}-${fallbackIndex}`;
    try {
        Object.defineProperty(item, '__manabiPageKey', {
            value: key,
            enumerable: false,
            configurable: false,
            writable: false,
        });
    } catch (_error) {
        // ignore inability to define property
    }
    return key;
};

const safeRound = (value, digits = 1) =>
    globalThis.__manabiSafeRound?.(value, digits)
        ?? (typeof value === 'number' && Number.isFinite(value)
            ? Number(value.toFixed(digits))
            : null);

export class NavigationHUD {
    constructor({ onJumpRequest, getRenderer, formatPercent, onHideNavigationDueToScrollChange } = {}) {
        this.onJumpRequest = onJumpRequest;
        this.getRenderer = getRenderer;
        this.formatPercent = formatPercent ?? (value => `${Math.round(value * 100)}%`);
        this.onHideNavigationDueToScrollChange = onHideNavigationDueToScrollChange;
        
        this.navBar = document.getElementById('nav-bar');
        this.navPrimaryText = document.getElementById('nav-primary-text');
        this.navPrimaryTextFull = document.getElementById('nav-primary-text-full');
        this.navPrimaryTextCompact = document.getElementById('nav-primary-text-compact');
        this.navHiddenOverlay = {
            text: document.getElementById('nav-hidden-primary-text'),
            percent: document.getElementById('nav-hidden-primary-percent'),
        };
        this.navTitleLocationLabel = document.getElementById('nav-title-location-label');
        this.navSectionProgress = {
            leading: document.getElementById('nav-section-progress-leading'),
            trailing: document.getElementById('nav-section-progress-trailing'),
        };
        this.progressWrapper = document.getElementById('progress-wrapper');
        this.progressSlider = document.getElementById('progress-slider');
        this.pageTrackingContainer = document.getElementById('page-tracking-container');
        this.pageTrackingButtons = document.getElementById('page-tracking-buttons');
        
        this.hideNavigationDueToScroll = false;
        this.isRTL = false;
        this.navContext = null;
        this.totalPageCount = 0;
        this.pageTargets = [];
        this.pageTargetIndexByKey = new Map();
        this.sectionIndexByHref = new Map();
        this.sectionPageCounts = new Map();
        this.lastSectionIndexSeen = null;
        this.currentLocationDescriptor = null;
        this.lastRelocateDetail = null;
        this.isProcessingRelocateJump = false;
        this.relocateStacks = {
            back: [],
            forward: [],
        };
        this._explicitRelocateHistoryMutations = new Map();
        this._explicitRelocateHistoryMutationSequence = 0;
        this.relocateSequence = 0;
        this.samePageSwipeSequence = 0;
        this.navigationPaintID = null;
        this.webNavigationVisibilityID = null;
        this.navigationPaintSequence = 0;
        this.scrubSession = null;
        this.pendingReleasedScrubDescriptor = null;
        this.pendingRelocateJump = null;
        this.primaryLineRequestToken = 0;
        this.rendererPageSnapshot = null;
        this.nativeOverlayPageSnapshot = null;
        this.rendererSnapshotRefreshHandle = null;
        this.rendererSnapshotRequestToken = 0;
        this.lastTerminalPagesLeftSection = null;
        this.lastTerminalPagesLeftPageNumber = null;
        this.sectionProgressRequestToken = 0;
        this.latestPrimaryLabel = '';
        this.previousRelocateVisibility = {
            back: null,
            forward: null,
        };
        this.lastPrimaryLabelDiagnostics = null;
        this.fallbackTotalPageCount = null;
        this.lastTotalSource = null;
        this.lastScrubberFraction = null;
        this.lastKnownLocationTotal = null;
        this.navHidden = false;
        this.destroyed = false;
        this.titleLocationFadeTimer = null;
        this.bookTitle = '';
        this.lastPagesLeftLabel = '';
        this.auxiliaryInsetsFrame = 0;
        this.lastAuxiliaryInsetsState = null;
        this._applyLabelVariant();
        if (this.pendingScrubCommit) {
            this.pendingScrubCommit = null;
        }

        this._updateRelocateButtons();
        this._applyRelocateButtonEdges();
    }

    destroy() {
        if (this.destroyed) return false;
        this.destroyed = true;
        this.relocateSequence += 1;
        this.primaryLineRequestToken += 1;
        this.rendererSnapshotRequestToken += 1;
        this.sectionProgressRequestToken += 1;
        if (this.rendererSnapshotRefreshHandle) {
            cancelAnimationFrame(this.rendererSnapshotRefreshHandle);
            this.rendererSnapshotRefreshHandle = null;
        }
        if (this.auxiliaryInsetsFrame) {
            cancelAnimationFrame(this.auxiliaryInsetsFrame);
            this.auxiliaryInsetsFrame = 0;
        }
        if (this.titleLocationFadeTimer) {
            clearTimeout(this.titleLocationFadeTimer);
            this.titleLocationFadeTimer = null;
        }
        this.#linkAwaitingMetrics = null;
        this._explicitRelocateHistoryMutations.clear();
        this.pendingScrubCommit = null;
        this.pendingReleasedScrubDescriptor = null;
        this.pendingRelocateJump = null;
        this.scrubSession = null;
        this.isProcessingRelocateJump = false;
        this.onJumpRequest = null;
        this.getRenderer = null;
        this.onHideNavigationDueToScrollChange = null;
        return true;
    }

    requestExplicitRelocateHistoryMutation(source = 'unknown', relocationID = null, signal = null) {
        if (this.destroyed || signal?.aborted) return null;
        const resolvedRelocationID = typeof relocationID === 'string'
            && relocationID.length > 0
            ? relocationID
            : `nav-relocate-${++this._explicitRelocateHistoryMutationSequence}`;
        const ownership = { source, relocationID: resolvedRelocationID };
        if (signal) ownership.signal = signal;
        this._explicitRelocateHistoryMutations.set(resolvedRelocationID, ownership);
        return ownership;
    }

    cancelExplicitRelocateHistoryMutation(ownership) {
        const relocationID = ownership?.relocationID ?? null;
        if (
            typeof relocationID !== 'string'
            || this._explicitRelocateHistoryMutations.get(relocationID) !== ownership
        ) {
            return false;
        }
        this._explicitRelocateHistoryMutations.delete(relocationID);
        return true;
    }

    #explicitRelocateOwnershipForDetail(detail) {
        const relocationID = typeof detail?.relocationID === 'string'
            && detail.relocationID.length > 0
            ? detail.relocationID
            : null;
        return relocationID
            ? (this._explicitRelocateHistoryMutations.get(relocationID) ?? null)
            : null;
    }

    #consumeExplicitRelocateHistoryMutation(detail) {
        const ownership = this.#explicitRelocateOwnershipForDetail(detail);
        if (!ownership) return null;
        this._explicitRelocateHistoryMutations.delete(ownership.relocationID);
        return ownership.source;
    }

    linearSectionCount = null;
    linearSectionIndexes = new Set();
    pageTargetSectionPageCounts = new Map();
    pageTargetSectionOffsets = new Map();

    setIsRTL(isRTL) {
        if (this.destroyed) return;
        this.isRTL = !!isRTL;
        this._applyRelocateButtonEdges();
        this._updateSectionProgress({ source: 'rtl' });
        this._requestAuxiliaryInsetsUpdate();
    }

    setSectionPageCountsFromCache() {
        // Cache-warmer page counts are intentionally ignored. The visible label is location-driven.
        return;
    }

    setPageTargets(pageList) {
        if (this.destroyed) return;
        this.sectionPageCounts.clear?.();
        this.lastSectionIndexSeen = null;
        this.lastScrubberFraction = null;
        this.pageTargets = flattenPageTargets(pageList ?? []);
        this.pageTargetIndexByKey = new Map();
        this.pageTargets.forEach((item, index) => {
            const key = ensurePageKey(item, index);
            if (key) {
                this.pageTargetIndexByKey.set(key, index);
            }
        });
        this.totalPageCount = this.pageTargets.length;
        if (this.totalPageCount > 0) {
            this.fallbackTotalPageCount = this.totalPageCount;
            this.fallbackTotalPageCountSource = 'page-targets';
        }
        this._rebuildPageTargetSectionMetrics();
        if (this.lastRelocateDetail) {
            this._updatePrimaryLine(this.lastRelocateDetail);
        }
    }
    
    setNavContext(context) {
        if (this.destroyed) return;
        this.navContext = context ?? null;
        this.linearSectionIndexes = new Set();
        this.sectionIndexByHref = new Map();
        if (Array.isArray(this.navContext?.sections)) {
            this.navContext.sections.forEach((section, idx) => {
                if (section?.linear !== 'no') this.linearSectionIndexes.add(idx);
                const normalizedHref = normalizeSpineHrefForPageNum(section?.href ?? section?.id ?? null);
                if (normalizedHref) {
                    this.sectionIndexByHref.set(normalizedHref, idx);
                }
            });
        }
        this.linearSectionCount = this.linearSectionIndexes.size || null;
        this._rebuildPageTargetSectionMetrics();
        if (this.lastRelocateDetail && this.pendingSnapshotRelocate == null) {
            this._updateRendererSnapshotFromDetail(this.lastRelocateDetail);
            this._updatePrimaryLine(this.lastRelocateDetail);
        }
        // Keep completion button visibility controlled by navigation state rather than scroll visibility.
        // This prevents finish/restart controls from disappearing when the nav is hidden during scroll.
        const showingCompletion = !!(this.navContext?.showingFinish || this.navContext?.showingRestart);
        this._toggleCompletionStack(showingCompletion);
        this._updateSectionProgress({ source: 'nav-context' });
        this._updateRelocateButtons();
    }
    
    setHideNavigationDueToScroll(shouldHide, source = 'unknown', context = null) {
        if (this.destroyed) return this.hideNavigationDueToScroll;
        const previous = this.hideNavigationDueToScroll;
        const next = !!shouldHide;
        const previousClass = this.navBar?.classList?.contains?.('nav-hidden-due-to-scroll') ?? false;
        // A fresh relocation owns fresh paint even when the logical
        // visibility is unchanged. Only web decisions advance echo ownership.
        if ((source === 'relocate.page-turn' && !context?.bridgeSource)
            || (previous !== next && (next || globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay !== true))) {
            this.navigationPaintID = globalThis.crypto?.randomUUID?.()
                ?? String(++this.navigationPaintSequence);
            if (!context?.bridgeSource) this.webNavigationVisibilityID = this.navigationPaintID;
        }
        if (!next && globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay === true) {
            this.onHideNavigationDueToScrollChange?.(this.hideNavigationDueToScroll, {
                source,
                previous,
                context: {
                    ...(context || {}),
                    resyncReason: 'preservedHiddenNavigation',
                },
            });
            return this.hideNavigationDueToScroll;
        }
        if (previous === next && previousClass === next) {
            this.onHideNavigationDueToScrollChange?.(this.hideNavigationDueToScroll, {
                source,
                previous,
                context: {
                    ...(context || {}),
                    resyncReason: 'noop',
                },
            });
            return this.hideNavigationDueToScroll;
        }
        this.hideNavigationDueToScroll = next;
        this.navBar?.classList.toggle('nav-hidden-due-to-scroll', this.hideNavigationDueToScroll);
        this.onHideNavigationDueToScrollChange?.(this.hideNavigationDueToScroll, {
            source,
            previous,
            context,
        });
        this._applyLabelVariant();
        if (this.progressWrapper) {
            this.progressWrapper.setAttribute('aria-hidden', this.hideNavigationDueToScroll ? 'true' : 'false');
        }
        if (this.progressSlider) {
            if (this.hideNavigationDueToScroll) {
                this.progressSlider.setAttribute('tabindex', '-1');
            } else {
                this.progressSlider.removeAttribute('tabindex');
            }
        }
        if (this.lastRelocateDetail) {
            this._updatePrimaryLine(this.lastRelocateDetail);
        }
        // Keep completion stack state untouched while animating scroll-hide to avoid dropping finish/restart.
        this._updateRelocateButtons(`setHide:${source}`);
        this.syncPageTrackingButtonsNavigationDisabled();
        this.refreshTitleLocationVisibility(`setHide:${source}`);
        if (!this.hideNavigationDueToScroll) {
            void this._updateSectionProgress({ refreshSnapshot: false, source: `setHide:${source}` });
        }
        this._postNativeOverlayState(`setHide:${source}`);
        this._requestAuxiliaryInsetsUpdate();
    }

    // External toggle for full nav hide (not the scroll HUD hide).
    setNavHiddenState(shouldHide) {
        if (this.destroyed) return;
        this.navHidden = !!shouldHide;
        this._applyLabelVariant();
        const descriptor = this.lastRelocateDetail || this.currentLocationDescriptor;
        if (descriptor) {
            this._updatePrimaryLine(descriptor);
        }
        this.refreshTitleLocationVisibility('nav-hidden-state');
        this._postNativeOverlayState('nav-hidden-state');
    }

    setBookTitle(title) {
        if (this.destroyed) return;
        const normalized = typeof title === 'string' ? title.replace(/\s+/g, ' ').trim() : '';
        this.bookTitle = normalized;
        this.refreshTitleLocationVisibility('book-title');
    }

    refreshTitleLocationVisibility(source = 'refresh') {
        if (this.destroyed) return;
        this._updateTitleLocationLabel({ source });
    }

    syncPageTrackingButtonsNavigationDisabled() {
        const shouldDisable =
            document.body?.dataset?.mnbMarkReadButtonsHideWithNavigation === 'true'
            && (this.hideNavigationDueToScroll || this.navHidden);
        const buttons = this.pageTrackingButtons?.querySelectorAll?.('button.page-read-button') ?? [];
        for (const button of buttons) {
            if (!(button instanceof HTMLButtonElement)) continue;
            if (shouldDisable) {
                if (!button.disabled) {
                    button.dataset.mnbDisabledForHiddenNavigation = 'true';
                    button.disabled = true;
                }
            } else if (button.dataset.mnbDisabledForHiddenNavigation === 'true') {
                delete button.dataset.mnbDisabledForHiddenNavigation;
                button.disabled = false;
            }
        }
    }

    _titleLocationVisibilityMode() {
        const raw = document.body?.dataset?.mnbEbookTitleLocationVisibility;
        return raw === 'automatic' ? 'automatic' : 'alwaysVisible';
    }

    _applyTitleLocationUIFont() {
        const target = this.navTitleLocationLabel;
        if (!target?.style) return;
        target.style.setProperty('font-family', '-apple-system, BlinkMacSystemFont, system-ui, sans-serif', 'important');
        target.style.setProperty('font-size', '10px', 'important');
        target.style.setProperty('font-weight', '600', 'important');
        target.style.setProperty('line-height', '12px', 'important');
    }

    _titleLocationTextLayers() {
        const target = this.navTitleLocationLabel;
        if (!target) return null;
        let layers = Array.from(target.querySelectorAll(':scope > .nav-title-location-text'));
        if (layers.length === 2) {
            return layers;
        }
        const existingText = target.textContent ?? '';
        target.textContent = '';
        layers = [document.createElement('span'), document.createElement('span')];
        for (const layer of layers) {
            layer.className = 'nav-title-location-text';
            layer.setAttribute('aria-hidden', 'true');
            target.append(layer);
        }
        if (existingText) {
            layers[0].textContent = existingText;
            layers[0].dataset.active = 'true';
            target.dataset.activeTitleLocationLayer = '0';
        }
        return layers;
    }

    _setTitleLocationLabel(visible, label = '') {
        const target = this.navTitleLocationLabel;
        if (!target) return;
        this._applyTitleLocationUIFont();
        const layers = this._titleLocationTextLayers();
        if (!layers) return;
        if (this.titleLocationFadeTimer) {
            clearTimeout(this.titleLocationFadeTimer);
            this.titleLocationFadeTimer = null;
        }
        if (visible && label) {
            target.hidden = false;
            const activeIndex = target.dataset.activeTitleLocationLayer === '1' ? 1 : 0;
            const activeLayer = layers[activeIndex];
            if (target.dataset.visible === 'true' && activeLayer?.textContent === label) {
                target.removeAttribute('aria-hidden');
                return;
            }
            const nextIndex = activeLayer?.textContent ? 1 - activeIndex : activeIndex;
            const nextLayer = layers[nextIndex];
            nextLayer.textContent = label;
            nextLayer.dataset.active = 'true';
            if (nextLayer !== activeLayer) {
                activeLayer.dataset.active = 'false';
            }
            target.dataset.activeTitleLocationLayer = `${nextIndex}`;
            target.dataset.titleLocationText = label;
            target.dataset.visible = 'true';
            target.removeAttribute('aria-hidden');
            return;
        }
        target.dataset.visible = 'false';
        target.setAttribute('aria-hidden', 'true');
        for (const layer of layers) {
            layer.dataset.active = 'false';
        }
        this.titleLocationFadeTimer = setTimeout(() => {
            if (!this.destroyed && target.dataset.visible === 'false') {
                for (const layer of layers) {
                    layer.textContent = '';
                }
                target.dataset.titleLocationText = '';
                target.hidden = true;
            }
            this.titleLocationFadeTimer = null;
        }, 260);
    }

    _updateTitleLocationLabel({ pagesLeftLabel = null, pagesLeftVisible = null, source = 'refresh' } = {}) {
        if (typeof pagesLeftLabel === 'string') {
            this.lastPagesLeftLabel = pagesLeftLabel;
        }
        const mode = this._titleLocationVisibilityMode();
        const isHidden = this.hideNavigationDueToScroll || this.navHidden;
        if (isHidden) {
            if (mode === 'automatic') {
                this._setTitleLocationLabel(false);
                this._postNativeOverlayState(`title-location:${source}`);
                return;
            }
            this._setTitleLocationLabel(!!this.bookTitle, this.bookTitle);
            this._postNativeOverlayState(`title-location:${source}`);
            return;
        }
        const shouldShowPagesLeft = pagesLeftVisible === null
            ? !!this.lastPagesLeftLabel
            : !!pagesLeftVisible;
        this._setTitleLocationLabel(shouldShowPagesLeft, shouldShowPagesLeft ? this.lastPagesLeftLabel : '');
        this._postNativeOverlayState(`title-location:${source}`);
    }

    getCurrentDescriptor() {
        return this._cloneDescriptor(this.#pendingLink()?.descriptor ?? this.currentLocationDescriptor);
    }

    getCurrentLocationDescriptor() {
        return this.getCurrentDescriptor();
    }

    beginProgressScrubSession(originDescriptor) {
        this.#finishLinkBeforeNavigation();
        if (this.pendingScrubCommit) {
            const fallbackDescriptor = this._cloneDescriptor(this.currentLocationDescriptor);
            if (fallbackDescriptor) {
                this._maybeCommitPendingScrub({
                    reason: 'scrub-begin-flush',
                    liveScrollPhase: 'settled',
                }, fallbackDescriptor);
            }
        }
        const baselineDescriptor = this._cloneDescriptor(originDescriptor)
            || this._cloneDescriptor(this.currentLocationDescriptor)
            || null;
        const originFraction = typeof baselineDescriptor?.fraction === 'number'
            ? baselineDescriptor.fraction
            : null;
        const frozenLabel = this.getPrimaryDisplayLabel(baselineDescriptor)
            || this.navPrimaryText?.textContent
            || this.latestPrimaryLabel
            || '';
        this.scrubSession = {
            active: true,
            originDescriptor: baselineDescriptor,
            originFraction,
            frozenLabel,
        };
        if (frozenLabel && this.navPrimaryText) {
            const fullLabelTarget = this.navPrimaryTextFull ?? this.navPrimaryText;
            const compactLabelTarget = this.navPrimaryTextCompact ?? this.navPrimaryText;
            fullLabelTarget.textContent = frozenLabel;
            compactLabelTarget.textContent = frozenLabel;
        }
        this._updateRelocateButtons();
    }

    endProgressScrubSession(finalDescriptor, { cancel, releaseFraction } = {}) {
        if (!this.scrubSession) return;
        const session = this.scrubSession;
        const comparisonDescriptor = this._cloneDescriptor(cancel
            ? this.currentLocationDescriptor ?? session.originDescriptor
            : finalDescriptor ?? this.currentLocationDescriptor);
        const releaseValue = typeof releaseFraction === 'number' ? releaseFraction : (comparisonDescriptor?.fraction ?? null);
        // A fixed page's completion is also the start of the next page.
        // A confirmed destination distinguishes that jump from a stationary scrub.
        const hasPageAnchors = Number.isInteger(session.originDescriptor?.sectionIndex)
            && Number.isInteger(finalDescriptor?.sectionIndex);
        const releaseMoved = hasPageAnchors
            ? !this._isSameDescriptor(session.originDescriptor, finalDescriptor)
            : typeof releaseValue === 'number' && typeof session.originFraction === 'number'
                && Math.abs(releaseValue - session.originFraction) > FRACTION_EPSILON;
        if (!cancel && session.originDescriptor && releaseMoved) {
            this.pendingScrubCommit = {
                origin: this._cloneDescriptor(session.originDescriptor),
                releaseFraction: releaseValue,
                releaseDescriptor: comparisonDescriptor,
            };
        } else {
            this.pendingScrubCommit = null;
        }
        const releaseDescriptor = cancel ? null : comparisonDescriptor ?? this._descriptorFromFraction(releaseValue);
        if (this.pendingScrubCommit && releaseDescriptor) {
            const pushedNow = this._maybeCommitPendingScrub({
                reason: 'scrub-finalize',
                liveScrollPhase: 'settled',
            }, releaseDescriptor, { updateButtons: false });
            if (pushedNow) {
                this._updateRelocateButtons();
            }
        }
        this.pendingReleasedScrubDescriptor = releaseDescriptor
            ? this._cloneDescriptor(releaseDescriptor)
            : null;
        this.scrubSession = null;
        this._updateRelocateButtons();
        if (comparisonDescriptor || this.currentLocationDescriptor) {
            this._updatePrimaryLine(comparisonDescriptor || this.currentLocationDescriptor);
        }
    }
    
    #linkAwaitingMetrics = null;

    #pendingLink() {
        if (this.#linkAwaitingMetrics?.signal?.aborted) this.#linkAwaitingMetrics = null;
        return this.#linkAwaitingMetrics;
    }

    // A confirmed link must become the origin of the next action even if
    // the renderer hasn't measured its page yet. Consume it exactly once.
    #finishLinkBeforeNavigation() {
        const link = this.#pendingLink();
        if (!link) return;
        this.#linkAwaitingMetrics = null;
        this._handleRelocateHistory(link.detail, link.source, link.descriptor);
    }

    #linkForRelocation(detail, source, signal) {
        const previous = this.#pendingLink();
        const hasPosition = !!detail.cfi || Number.isFinite(detail.fraction);
        // A passive reanchor can refine the same visit. It has no authority
        // to reveal controls or to confirm a different navigation request.
        if (previous && detail.reason === 'anchor' && !detail.relocationID
            && !detail.pageTurnDirection && Number.isInteger(detail.sectionIndex)
            && detail.sectionIndex === previous.descriptor.sectionIndex) {
            if (!hasPosition) return previous;
            source = previous.source;
            signal = previous.signal;
        } else {
            this.#finishLinkBeforeNavigation();
        }
        if (!hasPosition || this.scrubSession || source === 'relocate-button' || source === 'scrub-release'
            || !EXPLICIT_RELOCATE_HISTORY_SOURCES.has(source)) return null;
        // Never use the previous page's coordinates for an unmeasured link.
        return { detail, source, signal, descriptor: this._makeLocationDescriptor(detail, { usePageSnapshot: false }) };
    }

    handleSamePageSwipe(direction) {
        if (this.destroyed || (direction !== 'forward' && direction !== 'backward')) return;
        // Retire only the earlier visibility decision. Its measured location
        // and any explicit history receipt still need to be published.
        this.samePageSwipeSequence += 1;
        this._applyPageTurnNavigationVisibility({ pageTurnDirection: direction, reason: 'same-page-swipe' });
    }

    async handleRelocate(detail) {
        if (this.destroyed || !detail) return;
        const relocateSequence = ++this.relocateSequence;
        const swipeSequence = this.samePageSwipeSequence;
        // A relocation is a new renderer-snapshot publication boundary. Cancel a
        // callback that has not started and invalidate any older refresh already
        // awaiting renderer metrics before it can publish over this relocation.
        this.rendererSnapshotRequestToken += 1;
        if (this.rendererSnapshotRefreshHandle) {
            cancelAnimationFrame(this.rendererSnapshotRefreshHandle);
            this.rendererSnapshotRefreshHandle = null;
        }
        const explicitRelocateOwnership = this.#explicitRelocateOwnershipForDetail(detail);
        const explicitRelocateSource = this.#consumeExplicitRelocateHistoryMutation(detail);
        // Accept the exact receipt before awaiting metrics. A later reflow
        // can replace these measurements while the jump stays confirmed.
        const jump = this.pendingRelocateJump;
        if (!explicitRelocateOwnership?.signal?.aborted
            && jump?.relocationID && jump.relocationID === detail.relocationID) {
            jump.confirmed = true;
        }
        // Invalidate any older section-progress calculation immediately. A newer
        // relocation can await its renderer snapshot before reaching the normal
        // progress refresh, which must not leave the older request able to commit.
        this.sectionProgressRequestToken += 1;
        const isCurrentRelocate = () => !this.destroyed && relocateSequence === this.relocateSequence
            && !explicitRelocateOwnership?.signal?.aborted;
        const locTotal = typeof detail?.location?.total === 'number' ? detail.location.total : null;
        if (locTotal != null && locTotal > 0) {
            this.lastKnownLocationTotal = locTotal;
        }
        // Ensure section index is preserved for per-section totals/offsets
        const rendererIndex = (() => {
            try {
                const r = this.getRenderer?.();
                return typeof r?.currentIndex === 'number' ? r.currentIndex : null;
            } catch (_) { return null }
        })();
        const inferredSectionIndex = (() => {
            if (typeof detail.sectionIndex === 'number') return detail.sectionIndex;
            if (typeof detail.index === 'number') return detail.index;
            if (typeof rendererIndex === 'number') return rendererIndex;
            if (typeof this.lastRelocateDetail?.sectionIndex === 'number') return this.lastRelocateDetail.sectionIndex;
            if (typeof this.lastRelocateDetail?.index === 'number') return this.lastRelocateDetail.index;
            if (typeof this.lastSectionIndexSeen === 'number') return this.lastSectionIndexSeen;
            return null;
        })();
        if (typeof inferredSectionIndex === 'number') {
            detail.sectionIndex = inferredSectionIndex;
            this.lastSectionIndexSeen = inferredSectionIndex;
        }
        if (typeof detail.sectionIndex === 'number' && typeof detail.pageCount === 'number' && detail.pageCount > 0) {
            this.sectionPageCounts.set(detail.sectionIndex, detail.pageCount);
        }
        this.pendingSnapshotRelocate = null;
        const link = this.#linkForRelocation(detail, explicitRelocateSource, explicitRelocateOwnership?.signal);
        this.#linkAwaitingMetrics = link;
        let snapshot = this._updateRendererSnapshotFromDetail(detail);
        if (snapshot) {
            this._scheduleRendererSnapshotRefresh('relocate-detail');
        } else {
            // Keep same-section reflow anchors, but never carry a page into another chapter.
            const previousSection = this.rendererPageSnapshot?.sectionIndex;
            if (Number.isInteger(previousSection) && previousSection !== inferredSectionIndex) {
                this.rendererPageSnapshot = null;
                this.nativeOverlayPageSnapshot = null;
            }
            this.pendingSnapshotRelocate = relocateSequence;
            try {
                const metrics = this._refreshRendererSnapshot(null, inferredSectionIndex);
                if (link) link.metrics = metrics;
                snapshot = await metrics;
            } finally {
                if (this.pendingSnapshotRelocate === relocateSequence) this.pendingSnapshotRelocate = null;
            }
        }
        if (!isCurrentRelocate()) return;
        // Starting a scrub or Back can consume history without relocating.
        // Still publish the latest measurements and chapter label.
        const historyConsumed = this.#pendingLink() !== link;
        this.#linkAwaitingMetrics = null;
        if (swipeSequence === this.samePageSwipeSequence) {
            this._applyPageTurnNavigationVisibility(detail, explicitRelocateSource);
        }
        const detailHasPosition = !!detail.cfi || Number.isFinite(detail.fraction);
        const effectiveDetail = (link?.detail && link.detail !== detail && !detailHasPosition)
            ? {
                ...detail,
                cfi: link.detail.cfi,
                fraction: link.detail.fraction,
                fractionInSection: Number.isFinite(detail.fractionInSection)
                    ? detail.fractionInSection
                    : link.detail.fractionInSection,
                location: detail.location ?? link.detail.location,
                pageItem: detail.pageItem ?? link.detail.pageItem,
                tocItem: detail.tocItem ?? link.detail.tocItem,
            }
            : detail;
        this.lastRelocateDetail = effectiveDetail;
        if (!historyConsumed) {
            this._handleRelocateHistory(effectiveDetail, link?.source ?? explicitRelocateSource,
                snapshot ? undefined : link?.descriptor);
        } else if (snapshot && this.currentLocationDescriptor === link.descriptor) {
            this.currentLocationDescriptor = this._makeLocationDescriptor(effectiveDetail);
        }
        this._updatePrimaryLine(effectiveDetail);
        this._toggleCompletionStack();
        await this._updateSectionProgress({ refreshSnapshot: false, source: 'relocate' });
        if (!isCurrentRelocate()) return;
        this._updateRelocateButtons();
        this._pruneBackStackIfReturnedToOrigin(effectiveDetail);
    }

    _applyPageTurnNavigationVisibility(detail, explicitRelocateSource = undefined) {
        const reportedDirection = typeof detail?.pageTurnDirection === 'string'
            ? detail.pageTurnDirection.toLowerCase()
            : null;
        if (reportedDirection !== 'forward' && reportedDirection !== 'backward') {
            const resolvedExplicitRelocateSource = explicitRelocateSource === undefined
                ? (this.#explicitRelocateOwnershipForDetail(detail)?.source ?? null)
                : explicitRelocateSource;
            const shouldRevealForExplicitRelocate = !!(
                EXPLICIT_RELOCATE_HISTORY_SOURCES.has(resolvedExplicitRelocateSource)
                // A scrub session records its own origin at release. A late
                // relocation may reveal the controls but must not push it again.
                || resolvedExplicitRelocateSource === 'scrub-session-release'
                || this.isProcessingRelocateJump
                || this.pendingRelocateJump
            );
            if (shouldRevealForExplicitRelocate) {
                globalThis.__manabiPreserveHiddenNavigationThroughNextDisplay = false;
                globalThis.__manabiIgnoreNextIncomingRevealNavigationCount = 0;
                this.setHideNavigationDueToScroll(false, 'relocate.explicit', {
                    reason: detail?.reason ?? null,
                    explicitRelocateSource: resolvedExplicitRelocateSource,
                    sectionIndex: typeof detail?.sectionIndex === 'number' ? detail.sectionIndex : null,
                    pageNumber: this.rendererPageSnapshot?.current ?? null,
                    pageCount: this.rendererPageSnapshot?.total ?? null,
                });
                try {
                    window.webkit?.messageHandlers?.ebookNavigationVisibility?.postMessage?.({
                        hideNavigationDueToScroll: false,
                        source: 'relocate.explicit',
                        reason: detail?.reason ?? null,
                        explicitRelocateSource: resolvedExplicitRelocateSource,
                    });
                } catch (error) {
                }
            }
            return;
        }

        const direction = detail.swipeDirection === 'forward' || detail.swipeDirection === 'backward'
            ? detail.swipeDirection : reportedDirection;
        this.applyPageTurnNavigationVisibility(direction, {
            reportedDirection,
            reason: detail?.reason ?? null,
            sectionIndex: typeof detail?.sectionIndex === 'number' ? detail.sectionIndex : null,
        });
    }

    applyPageTurnNavigationVisibility(direction, {
        source = 'relocate.page-turn', reportedDirection = direction, reason = null, sectionIndex = null,
    } = {}) {
        const shouldHide = direction === 'forward';
        const now = Date.now();
        if (shouldHide) {
            const lastExplicitRevealAtMs = Number(globalThis.__manabiLastExplicitNavigationRevealAtMs || 0);
            const explicitRevealAgeMs = lastExplicitRevealAtMs > 0 ? now - lastExplicitRevealAtMs : Number.POSITIVE_INFINITY;
            if (explicitRevealAgeMs >= 0 && explicitRevealAgeMs < 900) {
                return;
            }
        }
        if (direction === 'forward') {
            globalThis.__manabiLastForwardPageTurnHideAtMs = now;
        } else if (direction === 'backward') {
            globalThis.__manabiLastBackwardPageTurnRevealAtMs = now;
        }
        this.setHideNavigationDueToScroll(shouldHide, source, {
            direction,
            reportedDirection,
            isRTL: this.isRTL,
            reason,
            sectionIndex,
            pageNumber: this.rendererPageSnapshot?.current ?? null,
            pageCount: this.rendererPageSnapshot?.total ?? null,
        });
        try {
            window.webkit?.messageHandlers?.ebookNavigationVisibility?.postMessage?.({
                hideNavigationDueToScroll: this.hideNavigationDueToScroll,
                source,
                navigationPaintID: this.navigationPaintID,
                webNavigationVisibilityID: this.webNavigationVisibilityID,
                direction,
                reportedDirection,
                isRTL: this.isRTL,
            });
        } catch (_error) {}
    }

    _updateRendererSnapshotFromDetail(detail) {
        const scrolled = detail?.scrolled;
        const pageNumber = typeof detail?.pageNumber === 'number' ? detail.pageNumber : null;
        const pageCount = typeof detail?.pageCount === 'number' ? detail.pageCount : null;
        // Only trust detail counts when renderer is paginated (scrolled === false) and counts are positive.
        if (scrolled === false && pageNumber != null && pageNumber > 0 && pageCount != null && pageCount > 0) {
            const normalized = this._normalizeRendererPageInfo(pageNumber, pageCount, this.getRenderer?.());
            normalized.sectionIndex = detail.sectionIndex;
            this.rendererPageSnapshot = normalized;
            this.nativeOverlayPageSnapshot = {
                current: normalized.current,
                total: normalized.total,
                source: 'detail',
            };
            this._updateFallbackTotalPages(normalized.total);
            return normalized;
        }
        return null;
    }

    _fractionFromRendererSnapshot() {
        const snapshot = this.rendererPageSnapshot;
        if (snapshot?.scrolled !== false) return null;
        const current = typeof snapshot.current === 'number'
            ? Math.max(1, Math.round(snapshot.current))
            : null;
        const total = typeof snapshot.total === 'number'
            ? Math.max(1, Math.round(snapshot.total))
            : null;
        return this._scrubberFractionFromMetrics({
            current,
            total,
            fallbackFraction: null,
        });
    }
    
    _updatePrimaryLine(detail) {
        const fullLabelTarget = this.navPrimaryTextFull ?? this.navPrimaryText;
        const compactLabelTarget = this.navPrimaryTextCompact ?? this.navPrimaryText;
        const overlayLabelTarget = this.navHiddenOverlay?.text;
        if (!fullLabelTarget || !compactLabelTarget) return;

        // Ensure our label variant reflects the current hidden state (body/nav classes or flags).
        this._syncLabelVariantFromDOM();

        const scrubFrozenLabel = this.scrubSession?.active ? this.scrubSession.frozenLabel : null;
        const fullLabelCandidate = this.formatPrimaryLabel(detail, { allowRendererFallback: false });
        const rawLabel = fullLabelCandidate || scrubFrozenLabel || '';
        const normalizedRaw = typeof rawLabel === 'string'
            ? rawLabel.replace(/\s+/g, ' ').trim()
            : '';
        const condensed = normalizedRaw ? this._condensePrimaryLabel(normalizedRaw) : '';

        // Full/compact/hidden all show percent-only progress.
        fullLabelTarget.textContent = normalizedRaw || condensed;
        compactLabelTarget.textContent = condensed || normalizedRaw;
        if (overlayLabelTarget) {
            overlayLabelTarget.textContent = normalizedRaw || condensed;
        }

        if (fullLabelCandidate) {
            this.latestPrimaryLabel = fullLabelCandidate;
        }

        this._updateCompactPercent(detail);

        // UI surface logging: what the user actually sees on the nav bar.
    }

    _applyLabelVariant() {
        if (!this.navPrimaryText?.dataset) return;
        const hide = this.hideNavigationDueToScroll || this.navHidden;
        this.navPrimaryText.dataset.labelVariant = hide ? 'compact' : 'full';
    }

    _syncLabelVariantFromDOM() {
        const barHidden = this.navBar?.classList?.contains?.('nav-hidden-due-to-scroll') ?? false;
        const desiredHide = barHidden || this.hideNavigationDueToScroll || this.navHidden;
        if (this.navPrimaryText?.dataset) {
            const next = desiredHide ? 'compact' : 'full';
            const previousVariant = this.navPrimaryText.dataset.labelVariant ?? null;
            if (previousVariant !== next) {
                this.navPrimaryText.dataset.labelVariant = next;
            }
        }
    }

    _postNativeOverlayState(source = 'refresh') {
        if (this.destroyed) return;
        const percentLabel = this.navHiddenOverlay?.percent?.textContent
            || this.navPrimaryTextCompact?.textContent
            || this.navPrimaryTextFull?.textContent
            || this.latestPrimaryLabel
            || '';
        const hideNavigationDueToScroll = this.hideNavigationDueToScroll || this.navHidden;
        const titleLocationLabel = this.navTitleLocationLabel?.dataset?.titleLocationText || '';
        const titleLocationVisible = this.navTitleLocationLabel?.dataset?.visible === 'true' && !!titleLocationLabel;
        const bookTitleLabel = this.bookTitle || '';
        const pagesLeftLabel = this.lastPagesLeftLabel || '';
        const relocateBackEnabled = this._relocateButtonEnabled('back');
        const relocateForwardEnabled = this._relocateButtonEnabled('forward');
        const pageSnapshot = this.nativeOverlayPageSnapshot || this.rendererPageSnapshot || null;
        const currentPageNumber = typeof pageSnapshot?.current === 'number'
            ? pageSnapshot.current
            : null;
        const totalPages = typeof pageSnapshot?.total === 'number'
            ? pageSnapshot.total
            : null;
        try {
            window.webkit?.messageHandlers?.ebookNativeOverlayState?.postMessage?.({
                isLoading: document.body?.classList?.contains?.('loading') === true,
                percentLabel,
                hideNavigationDueToScroll,
                navigationPaintID: this.navigationPaintID,
                titleLocationLabel,
                titleLocationVisible,
                bookTitleLabel,
                pagesLeftLabel,
                relocateBackEnabled,
                relocateForwardEnabled,
                currentPageNumber,
                totalPages,
                source,
            });
        } catch (_error) {}
    }

    _relocateButtonEnabled(direction) {
        if (this.hideNavigationDueToScroll || this.isProcessingRelocateJump) return false;
        return this._relocateTargetIndex(direction) >= 0;
    }

    _relocateTargetIndex(direction) {
        const stack = this.relocateStacks?.[direction];
        let index = (stack?.length ?? 0) - 1;
        const current = this.currentLocationDescriptor;
        // A cancelled preview can leave the displayed page on either stack.
        // Skip only exact page matches, never a coincident completion fraction.
        if (this.rendererPageSnapshot?.scrolled === true || current?.scrolled === true
            || !Number.isInteger(current?.sectionIndex)
            || !Number.isInteger(current.localSectionIndex)
            || !Number.isInteger(current.rendererTotal) || current.rendererTotal < 1) return index;
        while (index >= 0 && stack[index].sectionIndex === current.sectionIndex) {
            const entry = stack[index];
            if (entry.scrolled === true) break;
            if (entry.rendererTotal === current.rendererTotal) {
                if (entry.localSectionIndex !== current.localSectionIndex) break;
            } else {
                // An approximate ratio cannot prove a text locator is on this page.
                if (hasHistoryTextCFI(entry)) break;
                const anchor = historyPageAnchor(entry);
                if (anchor == null || Math.round(anchor * (current.rendererTotal - 1)) !== current.localSectionIndex) break;
            }
            index--;
        }
        return index;
    }

    _updateCompactPercent(detail) {
        const overlay = this.navHiddenOverlay?.percent;
        const fraction = this._fractionForPercent(detail);
        const hasValue = typeof fraction === 'number' && Number.isFinite(fraction);
        const percentText = hasValue ? this.formatPercent(Math.max(0, Math.min(1, fraction))) : '';
        if (overlay) {
            overlay.textContent = percentText;
            overlay.hidden = !hasValue;
            if (hasValue) overlay.removeAttribute('aria-hidden');
            else overlay.setAttribute('aria-hidden', 'true');
        }
        this._postNativeOverlayState('compact-percent');
    }

    refreshSpreadProgress(detail) {
        if (this.destroyed || this.lastRelocateDetail !== detail) return;
        this.currentLocationDescriptor = this._makeLocationDescriptor(detail);
        this._updatePrimaryLine(detail);
    }

    _fractionForPercent(detail) {
        // Estimated text locations describe the start of a fixed page, not
        // how far the visible spread extends through the book.
        if (this.getRenderer?.()?.localName === 'foliate-fxl' && Number.isFinite(detail?.fraction)) {
            return Math.max(0, Math.min(1, detail.fraction));
        }
        const snapshotFraction = this._fractionFromRendererSnapshot();
        const descriptor = this._makeLocationDescriptor(detail)
            ?? this._cloneDescriptor(this.currentLocationDescriptor)
            ?? this._makeLocationDescriptor(this.lastRelocateDetail);
        const derived = this._scrubberFractionFromMetrics({
            current: typeof descriptor?.location?.current === 'number'
                ? Math.max(1, Math.round(descriptor.location.current) + 1)
                : null,
            total: typeof descriptor?.location?.total === 'number'
                ? Math.max(1, Math.round(descriptor.location.total))
                : null,
            fallbackFraction: null,
        });
        const candidates = [
            derived,
            detail?.fraction,
            this.currentLocationDescriptor?.fraction,
            globalThis.reader?.view?.lastLocation?.fraction,
            this.lastRelocateDetail?.fraction,
            this.lastScrubberFraction,
            globalThis.__manabiRequestedRestoreFraction,
            snapshotFraction,
        ];
        for (const candidate of candidates) {
            if (typeof candidate === 'number' && isFinite(candidate)) {
                return Math.max(0, Math.min(1, candidate));
            }
        }
        return null;
    }

    refreshAuxiliaryLayout() {
        this._requestAuxiliaryInsetsUpdate();
    }

    _applyRelocateButtonEdges() {
        this._requestAuxiliaryInsetsUpdate();
    }

    _requestAuxiliaryInsetsUpdate() {
        if (this.destroyed) return;
        if (this.auxiliaryInsetsFrame) {
            return;
        }
        this.auxiliaryInsetsFrame = requestAnimationFrame(() => {
            this.auxiliaryInsetsFrame = 0;
            if (this.destroyed) return;
            this._updateAuxiliaryInsets();
        });
    }

    _updateAuxiliaryInsets() {
        const styleTarget = document.body ?? document.documentElement;
        if (!styleTarget?.style) return;
        const leftInset = 0;
        const rightInset = 0;
        const nextState = {
            leftInset,
            rightInset,
        };
        const previousState = this.lastAuxiliaryInsetsState;
        const changed = !previousState
            || previousState.leftInset !== nextState.leftInset
            || previousState.rightInset !== nextState.rightInset;
        if (!changed) return;
        this.lastAuxiliaryInsetsState = nextState;
        styleTarget.style.setProperty('--nav-left-aux-inset', `${leftInset}px`);
        styleTarget.style.setProperty('--nav-right-aux-inset', `${rightInset}px`);
    }

    formatPrimaryLabel(detail, { condensedOnly = false } = {}) {
        const derived = this._derivePrimaryLabel(detail);
        if (derived) {
            const label = condensedOnly ? this._condensePrimaryLabel(derived) : derived;
            if (!condensedOnly) {
                this.latestPrimaryLabel = label;
            }
            return label;
        }
        return '';
    }

    getPrimaryDisplayLabel(detail) {
        const label = this.formatPrimaryLabel(detail, { allowRendererFallback: false });
        return label ?? '';
    }

    getPageEstimate(detail) {
        const descriptor = this._makeLocationDescriptor(detail);
        const current = typeof descriptor?.location?.current === 'number'
            ? Math.max(1, Math.round(descriptor.location.current) + 1)
            : null;
        const total = typeof descriptor?.location?.total === 'number'
            ? Math.max(1, Math.round(descriptor.location.total))
            : null;
        if (current == null && total == null) return null;
        return { current, total };
    }

    getLocationTotalHint() {
        return this.lastKnownLocationTotal
            ?? this.lastPrimaryLabelDiagnostics?.locationTotal
            ?? null;
    }

    getScrubberFraction(detail = null) {
        if (this.getRenderer?.()?.localName === 'foliate-fxl') {
            return this._fractionForPercent(detail ?? this.lastRelocateDetail);
        }
        if (detail) {
            const computed = this._scrubberFractionFromMetrics({
                ...this.getPageEstimate(detail),
                fallbackFraction: detail.fraction,
            });
            if (computed != null) this.lastScrubberFraction = computed;
        }
        return this.lastScrubberFraction;
    }

    _scrubberFractionFromMetrics({ current, total, fallbackFraction }) {
        if (Number.isFinite(total) && total > 1 && Number.isFinite(current)) {
            const clampedCurrent = Math.max(1, Math.min(total, current));
            const numerator = clampedCurrent - 1;
            return Math.max(0, Math.min(1, numerator / (total - 1)));
        }
        if (typeof fallbackFraction === 'number' && isFinite(fallbackFraction)) {
            return Math.max(0, Math.min(1, fallbackFraction));
        }
        return null;
    }

    _derivePrimaryLabel(detail) {
        if (!detail) {
            this.lastPrimaryLabelDiagnostics = {
                source: 'no-detail',
                label: '',
                totalPageCount: this.totalPageCount,
            };
            return null;
        }

        const {
            index: sectionIndex,
            source: sectionIndexSource,
            resolvedHref: resolvedSectionHref,
        } = this._resolveSectionIndex(detail);
        const fraction = this._fractionForPercent(detail);
        if (typeof fraction === 'number' && Number.isFinite(fraction)) {
            const clampedFraction = Math.max(0, Math.min(1, fraction));
            const currentPercent = safeRound(clampedFraction * 100, 1);
            const label = this.formatPercent(clampedFraction);
            const source = 'percent';
            this.lastPrimaryLabelDiagnostics = {
                source,
                label,
                sectionIndex,
                totalPageCount: this.totalPageCount,
                currentPercent,
                fraction: safeRound(clampedFraction, 6),
            };
            this.latestPrimaryLabel = label;
            return label;
        }

        // Do not show guessed or fallback labels in the progress slot.
        this.latestPrimaryLabel = '';
        this.lastPrimaryLabelDiagnostics = {
            source: 'percent-pending',
            label: '',
            totalPageCount: this.totalPageCount,
            sectionIndex,
            sectionIndexSource,
            resolvedSectionHref,
        };
        return null;
    }

    _condensePrimaryLabel(label) {
        if (typeof label !== 'string') return '';
        return label.replace(/\s+/g, ' ').trim();
    }

    _resolveSectionIndex(detail) {
        const renderer = this.getRenderer?.() ?? null;
        const rendererContent = getPrimaryRendererContent(renderer);
        const candidates = [
            { source: 'detail.sectionIndex', value: detail?.sectionIndex },
            { source: 'detail.index', value: detail?.index },
            { source: 'renderer.primaryContent.index', value: rendererContent?.index },
            { source: 'renderer.currentIndex', value: renderer?.currentIndex },
            { source: 'last-relocate.sectionIndex', value: this.lastRelocateDetail?.sectionIndex },
            { source: 'last-relocate.index', value: this.lastRelocateDetail?.index },
            { source: 'last-section-seen', value: this.lastSectionIndexSeen },
        ];
        for (const candidate of candidates) {
            if (typeof candidate.value === 'number' && candidate.value >= 0) {
                return { index: candidate.value, source: candidate.source, resolvedHref: null };
            }
        }
        const hrefCandidates = [
            { source: 'renderer.primaryContent.doc.body.dataset.mnbSourceHref', value: getRendererContentHref(renderer) },
            { source: 'detail.tocItem.href', value: detail?.tocItem?.href },
            { source: 'renderer.tocItem.href', value: renderer?.tocItem?.href },
            { source: 'last-location.tocItem.href', value: globalThis.reader?.view?.lastLocation?.tocItem?.href },
        ];
        for (const candidate of hrefCandidates) {
            const normalizedHref = normalizeSpineHrefForPageNum(candidate.value);
            const indexFromHref = normalizedHref != null ? (this.sectionIndexByHref?.get(normalizedHref) ?? null) : null;
            if (typeof indexFromHref === 'number' && indexFromHref >= 0) {
                return { index: indexFromHref, source: candidate.source, resolvedHref: normalizedHref };
            }
        }
        const hasSectionMetadata = (this.sectionIndexByHref?.size ?? 0) > 0
            || (Array.isArray(this.navContext?.sections) && this.navContext.sections.length > 0);
        if (!hasSectionMetadata) {
            return { index: null, source: 'none', resolvedHref: null };
        }
        return { index: null, source: 'none', resolvedHref: null };
    }

    _isLastLinearSection(sectionIndex) {
        if (typeof sectionIndex !== 'number' || sectionIndex < 0) {
            return false;
        }
        const linearIndexes = Array.from(this.linearSectionIndexes ?? [])
            .filter(index => typeof index === 'number' && index >= 0)
            .sort((a, b) => a - b);
        if (linearIndexes.length > 0) {
            return !linearIndexes.some(index => index > sectionIndex);
        }
        const sections = Array.isArray(this.navContext?.sections) ? this.navContext.sections : [];
        if (sections.length === 0) {
            return false;
        }
        for (let index = sectionIndex + 1; index < sections.length; index += 1) {
            if (sections[index]?.linear !== 'no') {
                return false;
            }
        }
        return true;
    }
    
    _toggleCompletionStack(forceShow) {
        const shouldShow = typeof forceShow === 'boolean'
            ? forceShow
            : !!(this.navContext?.showingFinish || this.navContext?.showingRestart);
        const fadeTargets = [
            this.navSectionProgress?.leading,
            this.navSectionProgress?.trailing,
        ].filter(Boolean);
        fadeTargets.forEach(el => {
            if (shouldShow) {
                el.classList.add('nav-fade-out');
            } else {
                el.classList.remove('nav-fade-out');
            }
        });
        this.navPrimaryText?.removeAttribute?.('aria-hidden');
        if (this.navPrimaryText) this.navPrimaryText.hidden = false;
        const descriptor = this.lastRelocateDetail || this.currentLocationDescriptor;
        this._updateCompactPercent(descriptor);
        this._requestAuxiliaryInsetsUpdate();
    }

    async _updateSectionProgress({ refreshSnapshot = true, source = 'refresh' } = {}) {
        if (this.destroyed) return;
        const requestToken = ++this.sectionProgressRequestToken;
        const leading = this.navSectionProgress?.leading;
        const trailing = this.navSectionProgress?.trailing;
        if (leading) leading.hidden = true;
        if (trailing) trailing.hidden = true;
        try {
            const sectionResolution = this._resolveSectionIndex(this.lastRelocateDetail ?? this.currentLocationDescriptor ?? null);
            const result = await this._calculatePagesLeftInSection({ refreshSnapshot });
            const pagesLeft = result?.pagesLeft ?? null;
            if (this.destroyed || requestToken !== this.sectionProgressRequestToken) {
                return;
            }
            if (
                typeof result?.currentPageNumber === 'number'
                && result.currentPageNumber > 0
                && typeof result?.totalPages === 'number'
                && result.totalPages > 0
            ) {
                this.nativeOverlayPageSnapshot = {
                    current: result.currentPageNumber,
                    total: result.totalPages,
                    source: `section-progress:${result.source ?? source}`,
                };
            }
            const showingCompletion = this.navContext?.showingFinish || this.navContext?.showingRestart;
            if (this.hideNavigationDueToScroll || showingCompletion) {
                this._updateTitleLocationLabel({
                    pagesLeftVisible: false,
                    pagesLeftLabel: '',
                    source,
                });
                return;
            }
            if (sectionResolution.index == null) {
                this._updateTitleLocationLabel({
                    pagesLeftVisible: false,
                    pagesLeftLabel: '',
                    source,
                });
                return;
            }
            if (!pagesLeft || pagesLeft <= 0) {
                this.lastTerminalPagesLeftSection = sectionResolution.index;
                this.lastTerminalPagesLeftPageNumber = result?.currentPageNumber ?? null;
                this._updateTitleLocationLabel({
                    pagesLeftVisible: false,
                    pagesLeftLabel: '',
                    source,
                });
                return;
            }
            const isExplicitBackwardRelocate =
                source === 'relocate'
                && typeof this.lastRelocateDetail?.pageTurnDirection === 'string'
                && this.lastRelocateDetail.pageTurnDirection.toLowerCase() === 'backward';
            const movedBeforeTerminalPage =
                this.lastTerminalPagesLeftSection === sectionResolution.index
                && typeof this.lastTerminalPagesLeftPageNumber === 'number'
                && typeof result?.currentPageNumber === 'number'
                && result.currentPageNumber < this.lastTerminalPagesLeftPageNumber;
            if (
                this.lastTerminalPagesLeftSection === sectionResolution.index
                && !isExplicitBackwardRelocate
                && !movedBeforeTerminalPage
            ) {
                this._updateTitleLocationLabel({
                    pagesLeftVisible: false,
                    pagesLeftLabel: '',
                    source,
                });
                return;
            }
            if (
                isExplicitBackwardRelocate
                || movedBeforeTerminalPage
                || this.lastTerminalPagesLeftSection !== sectionResolution.index
            ) {
                this.lastTerminalPagesLeftSection = null;
                this.lastTerminalPagesLeftPageNumber = null;
            }
            const progressScope = this._isLastLinearSection(sectionResolution.index) ? 'book' : 'chapter';
            const label = pagesLeft === 1
                ? `1 page left in ${progressScope}`
                : `${pagesLeft} pages left in ${progressScope}`;
            this._updateTitleLocationLabel({
                pagesLeftVisible: true,
                pagesLeftLabel: label,
                source,
            });
        } catch (error) {
            console.error('Failed to update section progress', error);
        }
    }

    
    async _calculatePagesLeftInSection({ refreshSnapshot = true } = {}) {
        const detail = this.lastRelocateDetail;
        const sectionResolution = this._resolveSectionIndex(detail ?? this.currentLocationDescriptor ?? null);
        if (sectionResolution.index == null) {
            return null;
        }
        if (this.pendingSnapshotRelocate != null) return null;
        if (refreshSnapshot) {
            await this._refreshRendererSnapshot(null, sectionResolution.index);
            if (this.lastRelocateDetail !== detail || this.pendingSnapshotRelocate != null) return null;
        }
        const localCurrentIndex = this._rendererSnapshotIndex();
        if (!(typeof localCurrentIndex === 'number' && localCurrentIndex >= 0)) {
            return null;
        }
        const currentPageNumber = localCurrentIndex + 1;
        const liveSectionTotal = typeof this.rendererPageSnapshot?.total === 'number'
            ? this.rendererPageSnapshot.total
            : null;
        if (typeof liveSectionTotal === 'number' && liveSectionTotal > 0) {
            const pagesLeft = Math.max(0, liveSectionTotal - currentPageNumber);
            return {
                pagesLeft,
                source: 'snapshot',
                currentPageNumber,
                totalPages: liveSectionTotal,
                sectionIndex: sectionResolution.index,
            };
        }
        // Fallback to relocate detail when renderer snapshot is not currently available.
        if (detail?.scrolled === false) {
            const current = typeof detail.pageNumber === 'number' ? detail.pageNumber : null;
            const total = typeof detail.pageCount === 'number' ? detail.pageCount : null;
            if (current != null && current > 0 && total != null && total > 0) {
                const pagesLeft = Math.max(0, total - current);
                return {
                    pagesLeft,
                    source: 'detail',
                    currentPageNumber: current,
                    totalPages: total,
                    sectionIndex: sectionResolution.index,
                };
            }
        }
        const cachedSectionTotal = this.sectionPageCounts.get(sectionResolution.index);
        if (!(typeof cachedSectionTotal === 'number' && cachedSectionTotal > 0)) {
            return null;
        }
        const pagesLeft = Math.max(0, cachedSectionTotal - currentPageNumber);
        return {
            pagesLeft,
            source: 'cache',
            currentPageNumber,
            totalPages: cachedSectionTotal,
            sectionIndex: sectionResolution.index,
        };
    }
    
    _handleRelocateHistory(detail, explicitMutationSource, descriptor = this._makeLocationDescriptor(detail)) {
        if (!descriptor) return;
        const reason = (detail?.reason || '').toLowerCase();
        const resolvedExplicitMutationSource = explicitMutationSource === undefined
            ? this.#consumeExplicitRelocateHistoryMutation(detail)
            : explicitMutationSource;
        const explicitMutate = EXPLICIT_RELOCATE_HISTORY_SOURCES.has(
            resolvedExplicitMutationSource
        );
        const isImplicitProgressEvent = !reason || reason === 'page' || reason === 'navigation' || reason === 'live-scroll';
        const shouldMutateRelocateHistory = !!(
            (explicitMutate && !this.pendingScrubCommit)
            || this.isProcessingRelocateJump
            || this.pendingRelocateJump
        );
        if (!shouldMutateRelocateHistory && isImplicitProgressEvent) {
            this.currentLocationDescriptor = descriptor;
            this.pendingReleasedScrubDescriptor = null;
            this._maybeCommitPendingScrub(detail, descriptor);
            return;
        }
        const lastOrigin = this.scrubSession?.originDescriptor;
        // If the relocate matches the scrub origin immediately after a jump, don't clobber history yet.
        if (this.scrubSession?.pendingCommit && lastOrigin && this._isSameDescriptor(lastOrigin, descriptor)) {
            this.scrubSession.pendingCommit = false;
            this.currentLocationDescriptor = descriptor;
            return;
        }
        if (this.isProcessingRelocateJump) {
            const jump = this.pendingRelocateJump;
            // An explicit link can overtake a confirmed Back/Forward while
            // its metrics are pending. Its history starts at the visited page.
            const branched = jump?.confirmed && explicitMutate && detail.relocationID !== jump.relocationID;
            this.currentLocationDescriptor = branched ? jump.targetDescriptor : descriptor;
            this._finalizePendingRelocateJump();
            if (this.isProcessingRelocateJump || this.pendingRelocateJump) {
                return;
            }
            // fall through to normal handling to capture subsequent movement if needed
        }
        const isRestoreInProgress = globalThis.__manabiRestoreInProgress === true;
        if (isRestoreInProgress) {
            if (this.relocateStacks.back.length || this.relocateStacks.forward.length) {
                this.relocateStacks.back.length = 0;
                this.relocateStacks.forward.length = 0;
            }
            this.currentLocationDescriptor = descriptor;
            this.pendingReleasedScrubDescriptor = null;
            this._updateRelocateButtons();
            return;
        }
        const isLiveScrollReason = reason === 'live-scroll';
        const isJumpReason = isLiveScrollReason || explicitMutate || this.isProcessingRelocateJump || this.pendingRelocateJump;
        const previousDescriptor = this.currentLocationDescriptor;
        let descriptorChanged = previousDescriptor && !this._isSameDescriptor(previousDescriptor, descriptor);
        const isScrubbing = !!this.scrubSession?.active;
        const originDescriptor = this.scrubSession?.originDescriptor;
        const originFraction = typeof this.scrubSession?.originFraction === 'number' ? this.scrubSession.originFraction : null;
        const detailFraction = typeof detail?.fraction === 'number' ? detail.fraction : null;
        const fractionMoved = originFraction != null && detailFraction != null && Math.abs(detailFraction - originFraction) > FRACTION_EPSILON;
        const descriptorDiffersFromOrigin = !!(isScrubbing && originDescriptor && descriptor && !this._isSameDescriptor(originDescriptor, descriptor));
        const movedFromOrigin = isScrubbing && (fractionMoved || descriptorDiffersFromOrigin);
        if (!descriptorChanged && movedFromOrigin && previousDescriptor && descriptor) {
            descriptorChanged = true;
        }
        if (isScrubbing) {
            this._captureScrubOrigin(descriptor);
        }
        if (shouldMutateRelocateHistory && isJumpReason && descriptorChanged && !isLiveScrollReason) {
            if (!isScrubbing && previousDescriptor) {
                this._pushBackStack(previousDescriptor);
            }
        } else if (shouldMutateRelocateHistory && !isScrubbing && descriptorChanged) {
            this.relocateStacks.forward.length = 0;
        }
        this.currentLocationDescriptor = descriptor;
        this.pendingReleasedScrubDescriptor = null;
        this._maybeCommitPendingScrub(detail, descriptor);
    }

    _captureScrubOrigin(descriptor) {
        const session = this.scrubSession;
        if (!session || !session.active) return;
        if (!session.originDescriptor && descriptor) {
            session.originDescriptor = this._cloneDescriptor(descriptor);
            if (session.originFraction == null && typeof descriptor?.fraction === 'number') {
                session.originFraction = descriptor.fraction;
            }
        }
    }

    _pushBackStack(descriptor) {
        const entry = this._cloneDescriptor(descriptor);
        if (!entry) return null;
        const backStack = this.relocateStacks.back;
        backStack.push(entry);
        const index = backStack.length - 1;
        if (backStack.length > MAX_RELOCATE_STACK) {
            backStack.shift();
        }
        this.relocateStacks.forward.length = 0;
        return { entry, index };
    }
    
    // Keep page anchors in paginator order even when the displayed number is reversed.
    get rendererTextPage() {
        const snapshot = this.rendererPageSnapshot;
        const page = snapshot?.rawTextCurrent ?? snapshot?.rawCurrent ?? snapshot?.current;
        return Number.isFinite(page) ? Math.max(1, Math.round(page)) : null;
    }

    _makeLocationDescriptor(detail, { usePageSnapshot = true } = {}) {
        if (!detail) return null;
        const rawLocCurrent = typeof detail?.location?.current === 'number' ? detail.location.current : null;
        const locTotal = typeof detail?.location?.total === 'number' ? detail.location.total : null;
        const fraction = typeof detail.fraction === 'number' ? detail.fraction : null;
        let renderer = null;
        try {
            renderer = this.getRenderer?.() ?? null;
        } catch (_error) {
            renderer = null;
        }
        const rendererCurrentIndex = getPrimaryRendererContentIndex(renderer);
        const sectionIndex = typeof detail?.sectionIndex === 'number'
            ? Math.max(0, Math.round(detail.sectionIndex))
            : (typeof detail?.index === 'number'
                ? Math.max(0, Math.round(detail.index))
                : (typeof rendererCurrentIndex === 'number'
                    ? Math.max(0, Math.round(rendererCurrentIndex))
                    : (typeof this.lastSectionIndexSeen === 'number'
                        ? Math.max(0, Math.round(this.lastSectionIndexSeen))
                        : null)));
        // Fixed-layout sections are single pages. Completion can name the
        // neighboring page, so retain the displayed section as the anchor.
        const fixedPage = renderer?.localName === 'foliate-fxl' && sectionIndex != null;
        const scrolled = !fixedPage && renderer?.scrolled === true;
        const rendererSnapshotCurrent = usePageSnapshot ? this.rendererTextPage : null;
        const rendererSnapshotTotal = usePageSnapshot && typeof this.rendererPageSnapshot?.total === 'number'
            ? Math.max(1, Math.round(this.rendererPageSnapshot.total))
            : null;
        const localSectionIndex = rendererSnapshotCurrent != null ? rendererSnapshotCurrent - 1 : null;
        const derivedLocCurrent = rawLocCurrent == null
            ? deriveLocationIndexFromFraction(fraction, locTotal)
            : null;
        let locCurrent = rawLocCurrent;
        if (derivedLocCurrent != null) {
            if (locCurrent == null) {
                locCurrent = derivedLocCurrent;
            }
        }
        const location = (locCurrent != null || locTotal != null)
            ? { current: locCurrent, total: locTotal }
            : null;
        const locationTotalHint = locTotal != null ? locTotal : (this.lastKnownLocationTotal ?? null);
        const descriptor = {
            cfi: detail.cfi ?? null,
            fraction,
            scrolled,
            fractionInSection: Number.isFinite(detail.fractionInSection) ? detail.fractionInSection : null,
            sectionIndex,
            localSectionIndex: fixedPage ? 0 : scrolled ? null : localSectionIndex,
            rendererTotal: fixedPage ? 1 : scrolled ? null : rendererSnapshotTotal,
            pageItemKey: detail.pageItem ? ensurePageKey(detail.pageItem) : null,
            pageLabel: typeof detail.pageItem?.label === 'string' ? detail.pageItem.label : null,
            location,
            locationTotalHint,
        };
        return descriptor;
    }

    _rendererUsesRightToLeftPageOrder(renderer) {
        const content = getPrimaryRendererContent(renderer);
        const body = content?.doc?.body ?? content?.document?.body ?? null;
        const foliateDirection = body?.dataset?.mnbFoliateWritingDirection ?? null;
        const foliateWritingMode = body?.dataset?.mnbFoliateWritingMode ?? null;
        const isVerticalWriting =
            foliateDirection === 'vertical'
            || foliateWritingMode === 'vertical-rl'
            || foliateWritingMode === 'vertical-lr'
            || body?.classList?.contains?.('reader-vertical-writing') === true;
        if (isVerticalWriting) {
            return false;
        }
        return !!(
            renderer?.bookDir === 'rtl'
            || renderer?.isRTL === true
            || this.isRTL === true
        );
    }

    _descriptorFromFraction(fraction) {
        if (typeof fraction !== 'number' || !isFinite(fraction)) return null;
        const locTotal = this.lastKnownLocationTotal ?? this.lastPrimaryLabelDiagnostics?.locationTotal ?? null;
        const hasTotal = typeof locTotal === 'number' && locTotal > 0;
        const clampedTotal = hasTotal ? Math.max(1, locTotal) : null;
        const location = hasTotal
            ? {
                total: clampedTotal,
                current: deriveLocationIndexFromFraction(fraction, clampedTotal),
            }
            : null;
        return {
            cfi: null,
            fraction,
            sectionIndex: null,
            localSectionIndex: null,
            rendererTotal: hasTotal ? clampedTotal : null,
            pageItemKey: null,
            pageLabel: null,
            location,
            locationTotalHint: hasTotal ? clampedTotal : null,
        };
    }

    _cloneDescriptor(descriptor) {
        if (!descriptor) return null;
        return {
            cfi: descriptor.cfi ?? null,
            fraction: typeof descriptor.fraction === 'number' ? descriptor.fraction : null,
            scrolled: descriptor.scrolled === true,
            fractionInSection: Number.isFinite(descriptor.fractionInSection) ? descriptor.fractionInSection : null,
            sectionIndex: typeof descriptor.sectionIndex === 'number' ? descriptor.sectionIndex : null,
            localSectionIndex: typeof descriptor.localSectionIndex === 'number' ? descriptor.localSectionIndex : null,
            rendererTotal: typeof descriptor.rendererTotal === 'number' ? descriptor.rendererTotal : null,
            pageItemKey: descriptor.pageItemKey ?? null,
            pageLabel: descriptor.pageLabel ?? null,
            location: descriptor.location ? { ...descriptor.location } : null,
            locationTotalHint: typeof descriptor.locationTotalHint === 'number' ? descriptor.locationTotalHint : null,
        };
    }
    
    _normalizeRendererPageInfo(rawPage, rawTotal, renderer) {
        if (rawPage == null && rawTotal == null) return null;
        const numericPage = Number(rawPage);
        const numericTotal = Number(rawTotal);
        const total = Number.isFinite(numericTotal) && numericTotal > 0
            ? Math.max(1, Math.round(numericTotal))
            : null;
        const currentBase = Number.isFinite(numericPage) ? Math.max(1, Math.round(numericPage)) : 1;
        const current = total ? Math.max(1, Math.min(total, currentBase)) : currentBase;
        if (!Number.isFinite(current)) return null;
        // Foliate paginator inserts two sentinel “pages” (lead/trail). Adjust so UI shows text pages only.
        const scrolled = renderer?.scrolled ?? null;
        const isPaginated = renderer && scrolled === false;
        const usesRightToLeftPageOrder = isPaginated && this._rendererUsesRightToLeftPageOrder(renderer);
        const shouldAdjustForSentinels = MANABI_NAV_SENTINEL_ADJUST_ENABLED && isPaginated && total && total > 2;
        if (shouldAdjustForSentinels) {
            const textTotal = Math.max(1, total - 2); // strip lead/trail sentinels
            const rawTextCurrent = Math.max(1, Math.min(textTotal, current)); // clamp without subtracting so page 2 -> text page 2
            const textCurrent = usesRightToLeftPageOrder
                ? (textTotal - rawTextCurrent + 1)
                : rawTextCurrent;
            return {
                current: textCurrent,
                total: textTotal,
                rawCurrent: current,
                rawTotal: total,
                rawTextCurrent,
                rtl: usesRightToLeftPageOrder,
                scrolled,
            };
        }
        if (usesRightToLeftPageOrder && total && total > 1) {
            return {
                current: total - current + 1,
                total,
                rawCurrent: current,
                rawTotal: total,
                rtl: true,
                scrolled,
            };
        }
        return {
            current,
            total,
            rawCurrent: current,
            rawTotal: total,
            rtl: usesRightToLeftPageOrder,
            scrolled,
        };
    }
    
    _formatRendererPageLabel(info) {
        if (!info) return '';
        if (info.total && info.total > 0) {
            return `${info.current} of ${info.total}`;
        }
        return '';
    }

    async _refreshRendererSnapshot(requestToken = null, expectedSectionIndex = this.lastRelocateDetail?.sectionIndex) {
        if (this.destroyed) return null;
        const resolvedRequestToken = Number.isInteger(requestToken)
            ? requestToken
            : ++this.rendererSnapshotRequestToken;
        const isCurrentRequest = () => !this.destroyed && resolvedRequestToken === this.rendererSnapshotRequestToken;
        const renderer = this.getRenderer?.();
        if (!renderer || typeof renderer.page !== 'function' || typeof renderer.pages !== 'function') {
            return null;
        }
        try {
            let normalized = null;
            let measuredSection;
            if (typeof renderer.pageMetrics === 'function') {
                const metrics = await renderer.pageMetrics();
                measuredSection = metrics?.index;
                normalized = this._normalizeRendererPageInfo(metrics?.page, metrics?.pages, renderer);
            } else {
                const [pageResult, pagesResult] = await Promise.allSettled([renderer.page(), renderer.pages()]);
                if (pageResult.status !== 'fulfilled' || pagesResult.status !== 'fulfilled') {
                    return null;
                }
                normalized = this._normalizeRendererPageInfo(pageResult.value, pagesResult.value, renderer);
            }
            if (!isCurrentRequest()) return null;
            measuredSection ??= renderer.currentIndex;
            if (Number.isInteger(expectedSectionIndex) && Number.isInteger(measuredSection)
                && expectedSectionIndex !== measuredSection) {
                this.rendererPageSnapshot = null;
                this.nativeOverlayPageSnapshot = null;
                return null;
            }
            if (!normalized) return null;
            normalized.sectionIndex = measuredSection ?? expectedSectionIndex;
            this.rendererPageSnapshot = normalized;
            this.nativeOverlayPageSnapshot = {
                current: normalized.current,
                total: normalized.total,
                source: 'renderer',
            };
            this._updateFallbackTotalPages(normalized.total);
            return normalized;
        } catch (_error) {
            return null;
        }
    }

    _scheduleRendererSnapshotRefresh(source = 'scheduled') {
        if (this.destroyed) return;
        if (this.rendererSnapshotRefreshHandle) {
            cancelAnimationFrame(this.rendererSnapshotRefreshHandle);
            this.rendererSnapshotRefreshHandle = null;
        }
        const requestToken = ++this.rendererSnapshotRequestToken;
        this.rendererSnapshotRefreshHandle = requestAnimationFrame(async () => {
            this.rendererSnapshotRefreshHandle = null;
            if (this.destroyed) return;
            try {
                await this._refreshRendererSnapshot(requestToken);
                if (requestToken !== this.rendererSnapshotRequestToken) return;
                if (this.lastRelocateDetail) {
                    this._updatePrimaryLine(this.lastRelocateDetail);
                    await this._updateSectionProgress({ refreshSnapshot: false, source: `snapshot-refresh:${source}` });
                    if (requestToken !== this.rendererSnapshotRequestToken) return;
                    this._updateRelocateButtons(`snapshot-refresh:${source}`);
                }
            } catch (_error) {
            }
        });
    }

    _isSameDescriptor(a, b) {
        if (!a || !b) return false;
        const aSectionIndex = typeof a.sectionIndex === 'number' ? a.sectionIndex : null;
        const bSectionIndex = typeof b.sectionIndex === 'number' ? b.sectionIndex : null;
        const aLocalSectionIndex = typeof a.localSectionIndex === 'number' ? a.localSectionIndex : null;
        const bLocalSectionIndex = typeof b.localSectionIndex === 'number' ? b.localSectionIndex : null;
        if (aSectionIndex != null && bSectionIndex != null) {
            if (aSectionIndex !== bSectionIndex) return false;
            if (aLocalSectionIndex != null && bLocalSectionIndex != null) {
                if (a.rendererTotal !== b.rendererTotal && (hasHistoryTextCFI(a) || hasHistoryTextCFI(b))) {
                    return a.cfi === b.cfi;
                }
                return aLocalSectionIndex === bLocalSectionIndex;
            }
            if (a.scrolled && b.scrolled && Number.isFinite(a.fractionInSection)
                && Number.isFinite(b.fractionInSection)) {
                return Math.abs(a.fractionInSection - b.fractionInSection) < FRACTION_EPSILON;
            }
        }
        if (a.cfi && b.cfi && a.cfi === b.cfi) {
            if (typeof a.fraction === 'number' && typeof b.fraction === 'number') {
                return Math.abs(a.fraction - b.fraction) < FRACTION_EPSILON;
            }
            return true;
        }
        if (typeof a.fraction === 'number' && typeof b.fraction === 'number') {
            return Math.abs(a.fraction - b.fraction) < FRACTION_EPSILON;
        }
        return false;
    }
    
    _resolvePageIndex(pageItem) {
        if (!pageItem || !this.pageTargetIndexByKey) return null;
        const key = ensurePageKey(pageItem);
        if (!key) return null;
        return this.pageTargetIndexByKey.get(key) ?? null;
    }

    _rebuildPageTargetSectionMetrics() {
        this.pageTargetSectionPageCounts = new Map();
        this.pageTargetSectionOffsets = new Map();
        const sections = Array.isArray(this.navContext?.sections) ? this.navContext.sections : [];
        if (!sections.length || !Array.isArray(this.pageTargets) || !this.pageTargets.length) return;
        const sectionIndexByHref = new Map();
        sections.forEach((section, index) => {
            if (section?.linear === 'no') return;
            const normalizedHref = normalizeSpineHrefForPageNum(section?.href ?? section?.id ?? null);
            if (normalizedHref) {
                sectionIndexByHref.set(normalizedHref, index);
            }
        });
        this.pageTargets.forEach((pageTarget) => {
            const normalizedHref = normalizeSpineHrefForPageNum(pageTarget?.href ?? null);
            const sectionIndex = normalizedHref != null ? sectionIndexByHref.get(normalizedHref) : null;
            if (typeof sectionIndex === 'number') {
                this.pageTargetSectionPageCounts.set(sectionIndex, (this.pageTargetSectionPageCounts.get(sectionIndex) ?? 0) + 1);
            }
        });
        let runningOffset = 0;
        sections.forEach((section, index) => {
            if (section?.linear === 'no') return;
            const count = this.pageTargetSectionPageCounts.get(index);
            if (typeof count === 'number' && count > 0) {
                this.pageTargetSectionOffsets.set(index, runningOffset);
                runningOffset += count;
            }
        });
    }

    _pageTargetSectionOffset(sectionIndex) {
        if (sectionIndex == null || sectionIndex < 0) return null;
        return this.pageTargetSectionOffsets.get(sectionIndex) ?? null;
    }

    _pageIndexFromFraction(fraction, totalOverride) {
        const total = typeof totalOverride === 'number' && totalOverride > 0
            ? totalOverride
            : (this.totalPageCount > 0 ? this.totalPageCount : null);
        if (typeof fraction !== 'number' || !total) return null;
        const approx = Math.round(Math.max(0, Math.min(1, fraction)) * Math.max(total - 1, 0));
        return Math.max(0, Math.min(total - 1, approx));
    }

    _globalPageIndexFromFraction(fraction, totalOverride) {
        const total = typeof totalOverride === 'number' && totalOverride > 0
            ? totalOverride
            : null;
        if (typeof fraction !== 'number' || !total) return null;
        const approx = Math.round(Math.max(0, Math.min(1, fraction)) * Math.max(total - 1, 0));
        return Math.max(0, Math.min(total - 1, approx));
    }

    _sanitizePageLabel(label) {
        if (typeof label !== 'string') return '';
        const trimmed = label.trim();
        if (!trimmed) return '';
        if (trimmed.toLowerCase().startsWith('page ')) {
            const remainder = trimmed.slice(5).trim();
            if (remainder) return remainder;
        }
        return trimmed;
    }

    _pageNumberFromLabel(label) {
        if (typeof label !== 'string') return '';
        const match = label.match(/(\d+)/);
        if (!match) return '';
        const normalized = match[1]?.replace(/^0+/, '') ?? '';
        return normalized || '0';
    }

    _rendererSnapshotIndex() {
        const scrolled = this.rendererPageSnapshot?.scrolled;
        if (scrolled !== false) return null; // only trust renderer index in paginated mode
        const current = this.rendererPageSnapshot?.current;
        if (typeof current !== 'number') return null;
        return Math.max(0, current - 1);
    }

    _sectionOffset(sectionIndex) {
        if (sectionIndex == null || sectionIndex < 0) return null;
        if (sectionIndex === 0) return 0;
        let sum = 0;
        for (let i = 0; i < sectionIndex; i += 1) {
            const count = this.sectionPageCounts.get(i);
            if (typeof count === 'number' && count > 0) {
                sum += count;
            } else {
                return null;
            }
        }
        return sum;
    }

    _hasCompleteSectionCounts() {
        if (!this.linearSectionCount || this.linearSectionCount <= 0) return false;
        let filled = 0;
        for (const idx of this.linearSectionIndexes) {
            if (this.sectionPageCounts.has(idx)) filled += 1;
        }
        return filled === this.linearSectionCount;
    }

    _currentTotalPages({ detail }) {
        const candidates = [];
        if (this.totalPageCount > 0) {
            candidates.push({ source: 'page-targets', total: this.totalPageCount });
        }
        if (this.sectionPageCounts.size > 0 && this._hasCompleteSectionCounts()) {
            const sectionSum = Array.from(this.sectionPageCounts.values())
                .reduce((acc, value) => acc + (typeof value === 'number' && value > 0 ? value : 0), 0);
            if (sectionSum > 0) {
                candidates.push({ source: 'sections', total: sectionSum });
                this._updateFallbackTotalPages(sectionSum, 'sections');
            }
        }
        const locationTotal = typeof detail?.location?.total === 'number' ? detail.location.total : null;
        if (locationTotal && locationTotal > 0) {
            candidates.push({ source: 'location-global', total: locationTotal });
        }
        if (
            typeof this.fallbackTotalPageCount === 'number'
            && this.fallbackTotalPageCount > 0
            && ['page-targets', 'sections', 'cachewarmer'].includes(this.fallbackTotalPageCountSource)
        ) {
            candidates.push({
                source: `fallback:${this.fallbackTotalPageCountSource}`,
                total: this.fallbackTotalPageCount,
            });
        }
        if (!candidates.length) {
            this.lastTotalSource = null;
            return null;
        }
        const locationCandidate = candidates.find(candidate => candidate.source === 'location-global') ?? null;
        const pageBasedPrecedence = ['page-targets', 'sections', 'fallback:page-targets', 'fallback:sections', 'fallback:cachewarmer'];
        const bestPageBased = candidates
            .filter(candidate => candidate.source !== 'location-global')
            .sort((a, b) => {
                const pa = pageBasedPrecedence.indexOf(a.source);
                const pb = pageBasedPrecedence.indexOf(b.source);
                if (pa !== pb) return pa - pb;
                return (b.total ?? 0) - (a.total ?? 0);
            })[0] ?? null;

        const best = bestPageBased ?? locationCandidate;
        this.lastTotalSource = best?.source ?? null;
        return best?.total ?? null;
    }

    _updateFallbackTotalPages(total, source = 'unknown') {
        if (typeof total !== 'number' || total <= 0) return;
        if (!['page-targets', 'sections', 'cachewarmer'].includes(source)) return;
        if (!this.fallbackTotalPageCount || total > this.fallbackTotalPageCount) {
            this.fallbackTotalPageCount = total;
            this.fallbackTotalPageCountSource = source;
        }
    }

    // Public wrapper so external callers (e.g., scrubber live updates) can format labels without accessing private fields.
    labelForDescriptor(descriptor) {
        return this._labelForDescriptor(descriptor);
    }

    _labelForDescriptor(descriptor) {
        if (!descriptor) return '';
        const descriptorFraction = typeof descriptor.fraction === 'number'
            ? Math.max(0, Math.min(1, descriptor.fraction))
            : null;
        if (descriptorFraction != null) {
            return this.formatPercent(descriptorFraction);
        }
        const currentPercent = this.lastPrimaryLabelDiagnostics?.currentPercent ?? null;
        if (typeof currentPercent === 'number') {
            return `${Number.isInteger(currentPercent) ? currentPercent : currentPercent.toFixed(1)}%`;
        }
        // No progress info; leave label empty.
        return '';
    }
    
    _isRelocateButtonVisible(direction) {
        return this._relocateButtonEnabled(direction);
    }

    _updateRelocateButtons(source = 'unknown') {
        if (this.destroyed) return;
        const showBack = this._relocateButtonEnabled('back');
        const showForward = this._relocateButtonEnabled('forward');
        this._postNativeOverlayState(`relocate-buttons:${source}`);
        if (!this.hideNavigationDueToScroll) {
            this._updateSectionProgress({ source: 'relocate-buttons' });
        }
        if (this.previousRelocateVisibility.back !== showBack) {
            this.previousRelocateVisibility.back = showBack;
        }
        if (this.previousRelocateVisibility.forward !== showForward) {
            this.previousRelocateVisibility.forward = showForward;
        }
        this._requestAuxiliaryInsetsUpdate();
    }
    
    _pruneBackStackIfReturnedToOrigin(detail) {
        if (!detail || this.pendingRelocateJump) return;
        const descriptor = this.currentLocationDescriptor;
        if (!descriptor) return;
        const reason = (detail.reason || '').toLowerCase();
        const isLiveScroll = reason === 'live-scroll';
        // Only prune when not actively scrubbing; keep history stable during live scroll sessions.
        const canPrune = !isLiveScroll && !this.scrubSession?.active;
        if (!canPrune) return;
        const backStack = this.relocateStacks.back;
        if (!backStack?.length) return;
        const lastEntry = backStack[backStack.length - 1];
        if (!lastEntry) return;
        // Equal page numbers can refer to different text after reflow. Keep
        // the anchor so it remains available if the layout changes back.
        if (lastEntry.rendererTotal != null && descriptor.rendererTotal != null
            && lastEntry.rendererTotal !== descriptor.rendererTotal) return;
        if (!this._isSameDescriptor(lastEntry, descriptor)) {
            return;
        }
        backStack.pop();
        this._updateRelocateButtons();
    }

    _maybeCommitPendingScrub(detail, descriptor, { updateButtons = true } = {}) {
        if (!this.pendingScrubCommit) return false;
        const { origin, releaseDescriptor, releaseFraction } = this.pendingScrubCommit;
        const phase = detail?.liveScrollPhase ?? null;
        const canCommit = !detail || detail.reason !== 'live-scroll' || phase === 'settled';
        if (!canCommit) return false;
        const effectiveDescriptor = descriptor || releaseDescriptor || null;
        if (!origin || !effectiveDescriptor) {
            this.pendingScrubCommit = null;
            return false;
        }
        const shouldSkipForOrigin = this._isSameDescriptor(origin, effectiveDescriptor)
            && !(typeof releaseFraction === 'number' && typeof origin.fraction === 'number' && Math.abs(releaseFraction - origin.fraction) > FRACTION_EPSILON);
        if (shouldSkipForOrigin) {
            this.pendingScrubCommit = null;
            return false;
        }
        const result = this._pushBackStack(origin);
        this.pendingScrubCommit = null;
        if (updateButtons) {
            this._updateRelocateButtons();
        }
        return !!result?.entry;
    }
    
    _finalizePendingRelocateJump() {
        const pending = this.pendingRelocateJump;
        if (!pending) {
            this.isProcessingRelocateJump = false;
            return;
        }
        if (!pending.confirmed) return;
        const direction = pending.direction;
        if (!direction) {
            this.pendingRelocateJump = null;
            this.isProcessingRelocateJump = false;
            return;
        }
        const stack = this.relocateStacks?.[direction];
        // Consume the target and any skipped pages only on its own receipt.
        const traversed = stack?.[pending.targetIndex] === pending.targetEntry
            ? stack.splice(pending.targetIndex, pending.entryCount) : [];
        const opposite = direction === 'back' ? 'forward' : 'back';
        const oppStack = this.relocateStacks[opposite];
        const origin = this._cloneDescriptor(pending.preJumpDescriptor);
        if (origin) {
            oppStack.push(origin);
            // Reflow can put distinct destinations on one page temporarily.
            // Keep them in reverse traversal order for the return trip.
            for (let i = traversed.length - 1; i > 0; i--) {
                if (traversed[i].rendererTotal !== origin.rendererTotal) {
                    oppStack.push(traversed[i]);
                }
            }
            if (oppStack.length > MAX_RELOCATE_STACK) {
                oppStack.splice(0, oppStack.length - MAX_RELOCATE_STACK);
            }
        }
        this.pendingRelocateJump = null;
        this.isProcessingRelocateJump = false;
        this._updateRelocateButtons();
    }
    
    async _handleRelocateJump(direction) {
        if (this.destroyed || this.hideNavigationDueToScroll || this.pendingRelocateJump) {
            return false;
        }
        const link = this.#pendingLink();
        const current = this.currentLocationDescriptor;
        // A link within a paginated chapter may still be on this page.
        // Only its measurement can tell us which history stack to follow.
        if (link?.metrics && link.descriptor.sectionIndex === current?.sectionIndex
            && Number.isInteger(current?.localSectionIndex) && link.descriptor.localSectionIndex == null) {
            const sequence = this.relocateSequence;
            await link.metrics;
            if (this.destroyed || this.hideNavigationDueToScroll || this.pendingRelocateJump
                || this.relocateSequence !== sequence || this.scrubSession) {
                return false;
            }
        }
        this.#finishLinkBeforeNavigation();
        const stack = this.relocateStacks?.[direction];
        if (!stack?.length) {
            return false;
        }
        const targetIndex = this._relocateTargetIndex(direction);
        if (targetIndex < 0) return false;
        const descriptor = this._cloneDescriptor(stack[targetIndex]);
        if (!descriptor) return false;

        const explicitRelocateOwnership = this.requestExplicitRelocateHistoryMutation?.(
            'relocate-button'
        );

        const preJumpDescriptor = this._cloneDescriptor(this.pendingReleasedScrubDescriptor)
            ?? this._cloneDescriptor(this.currentLocationDescriptor)
            ?? (this.lastRelocateDetail ? this._makeLocationDescriptor(this.lastRelocateDetail) : null);

        const pending = {
            direction,
            confirmed: false,
            relocationID: explicitRelocateOwnership?.relocationID ?? null,
            targetIndex,
            targetEntry: stack[targetIndex],
            entryCount: stack.length - targetIndex,
            targetDescriptor: descriptor,
            preJumpDescriptor,
        };
        this.pendingRelocateJump = pending;
        this.isProcessingRelocateJump = true;
        this._updateRelocateButtons();

        try {
            const accepted = this.onJumpRequest
                ? await this.onJumpRequest(descriptor, {
                    relocationID: explicitRelocateOwnership?.relocationID ?? null,
                })
                : false;
            if (accepted === true) return !this.destroyed;
        } catch (error) {
            if (!this.destroyed) console.error('Failed to navigate to saved location', error);
        }

        // A relocation can confirm this request before its promise settles.
        // A later request may already own the controls by the time we resume.
        this.cancelExplicitRelocateHistoryMutation(explicitRelocateOwnership);
        if (!this.destroyed && this.pendingRelocateJump === pending && !pending.confirmed) {
            this.pendingRelocateJump = null;
            this.isProcessingRelocateJump = false;
            this._updateRelocateButtons();
        }
        return false;
    }
}
