export const LOCKED_PAGE_TURN_DUPLICATE_SUPPRESSION_MS = 180
export const POST_PAGE_TURN_DUPLICATE_SUPPRESSION_MS = 240
export const ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION = true
export const PAGINATOR_LAYOUT_BOOTSTRAP_STYLE_ID = 'mnb-paginator-layout-bootstrap'

export const revealPaginatorDocument = doc => {
    const bootstrapStyle = doc?.getElementById?.(PAGINATOR_LAYOUT_BOOTSTRAP_STYLE_ID)
    if (!bootstrapStyle) return false
    bootstrapStyle.remove()
    return true
}

export const normalizeReaderLoadPath = value => {
    if (value == null) return null
    let path = String(value)
    try {
        path = decodeURIComponent(path)
    } catch (_error) {}
    return path
        .split('#')[0]
        .split('?')[0]
        .replace(/^\.?\//, '')
        .replace(/\/{2,}/g, '/')
}

export const readerLoadPathsMatch = (lhs, rhs) => {
    const left = normalizeReaderLoadPath(lhs)
    const right = normalizeReaderLoadPath(rhs)
    return left != null && right != null && left === right
}

export const preparePaginatorLayoutMeasurement = ({
    top,
    vertical,
    flow,
    invalidateSizes,
    enableColumnizationOptimizations = true,
} = {}) => {
    const usesVerticalPaginatedLayout =
        enableColumnizationOptimizations && vertical === true && flow !== 'scrolled'
    const hadVerticalPaginatedLayout = top?.classList?.contains?.('mnb-vertical-paginated') === true
    if (hadVerticalPaginatedLayout !== usesVerticalPaginatedLayout) {
        top?.classList?.toggle?.('mnb-vertical-paginated', usesVerticalPaginatedLayout)
        invalidateSizes?.()
    }
    return usesVerticalPaginatedLayout
}

export const paginatorRenderSignature = ({ layout, vertical, rtl }) => JSON.stringify({
    flow: layout?.flow ?? null,
    width: Math.round(Number(layout?.width) || 0),
    height: Math.round(Number(layout?.height) || 0),
    gap: Number((Number(layout?.gap) || 0).toFixed(2)),
    columnWidth: Number((Number(layout?.columnWidth) || 0).toFixed(2)),
    divisor: Number(layout?.divisor) || 0,
    vertical: !!vertical,
    rtl: !!rtl,
    typography: layout?.typographySignature ?? null,
})

export const lockedPageTurnQueueDecision = ({
    pendingQueueAllowed,
    pendingRequestedPage,
    pendingPageCount,
    pendingDirection,
    queuedDirection,
    queuedStep,
    lockedElapsedMs,
    distance,
}) => {
    const sameDirectionAsPending = pendingDirection === queuedDirection
    if (sameDirectionAsPending
        && lockedElapsedMs != null
        && lockedElapsedMs < LOCKED_PAGE_TURN_DUPLICATE_SUPPRESSION_MS
        && distance == null) {
        return { shouldQueue: false, reason: 'pageTurnDuplicateDuringLock' }
    }
    if (!pendingQueueAllowed) return { shouldQueue: false, reason: 'pageTurnQueueOutsideSection' }
    if (!Number.isFinite(pendingRequestedPage)
        || !Number.isFinite(pendingPageCount)
        || !Number.isFinite(queuedStep)) {
        return { shouldQueue: false, reason: 'pageTurnQueueUnknownSection' }
    }
    const projectedQueuedPage = pendingRequestedPage + queuedStep
    const crossesSection = queuedStep < 0
        ? projectedQueuedPage <= 0
        : projectedQueuedPage >= pendingPageCount - 1
    return crossesSection
        ? { shouldQueue: false, reason: 'pageTurnQueueWouldCrossSection', projectedQueuedPage }
        : { shouldQueue: true, reason: 'pageTurnQueueWithinSection', projectedQueuedPage }
}

export const scrolledPageTurnDecision = ({ canScrollWithinSection, adjacentIndex } = {}) => ({
    shouldScrollWithinSection: canScrollWithinSection === true,
    shouldGoToAdjacentSection:
        canScrollWithinSection !== true && Number.isInteger(adjacentIndex),
    isTerminal:
        canScrollWithinSection !== true && !Number.isInteger(adjacentIndex),
})

export const paginatorPageTurnMovementResult = ({
    indexChanged = false,
    pageChanged = false,
    startChanged = false,
    hasComparablePosition = false,
    shouldGoToAdjacentSection = false,
    attemptedMovement = false,
    authoritativeNoMove = false,
    finalMetricsAvailable = true,
} = {}) => {
    if (authoritativeNoMove) return false
    if (
        indexChanged === true
        || pageChanged === true
        || startChanged === true
        || (hasComparablePosition !== true && shouldGoToAdjacentSection === true)
    ) return true
    if (attemptedMovement === true && finalMetricsAvailable !== true) {
        return {
            movementDisposition: 'unknown',
            reason: 'pageTurnFinalMetricsUnavailable',
        }
    }
    return false
}

export const pageTurnBoundaryDecision = ({ currentPage, pageCount, step, adjacentIndex }) => {
    const requestedPage = Number.isFinite(currentPage) && Number.isFinite(step)
        ? currentPage + step
        : null
    const crossesSection = Number.isFinite(requestedPage) && Number.isFinite(pageCount)
        ? (step < 0 ? requestedPage <= 0 : requestedPage >= pageCount - 1)
        : false
    const hasAdjacentSection = adjacentIndex != null
    return {
        requestedPage,
        crossesSection,
        hasAdjacentSection,
        shouldGoToAdjacentSection: crossesSection && hasAdjacentSection,
        shouldScrollWithinSection: !(crossesSection && hasAdjacentSection),
    }
}

export const shouldSuppressPostPageTurnDuplicate = ({
    lastDirection,
    direction,
    distance = null,
    navigationSource = null,
    elapsedMs,
} = {}) => {
    if (distance != null || navigationSource != null) return false
    if (lastDirection == null || direction == null || lastDirection !== direction) return false
    return Number.isFinite(elapsedMs)
        && elapsedMs >= 0
        && elapsedMs < POST_PAGE_TURN_DUPLICATE_SUPPRESSION_MS
}

export const pageSummaryIsVisiblyBlank = summary =>
    !!summary
    && (summary.textCharCount ?? 0) === 0
    && (summary.mediaCount ?? 0) === 0

export const resolveBlankPageTarget = ({ page, pages, direction = 0, summariesByPage = null } = {}) => {
    if (!Number.isFinite(page) || !Number.isFinite(pages) || !Number.isFinite(direction) || direction === 0) {
        return page
    }
    const minPage = 1
    const maxPage = Math.max(minPage, pages - 2)
    let target = Math.max(minPage, Math.min(maxPage, Math.trunc(page)))
    const step = direction > 0 ? 1 : -1
    const summaryForPage = candidatePage => summariesByPage instanceof Map
        ? (summariesByPage.get(candidatePage) ?? null)
        : (summariesByPage?.[candidatePage] ?? null)
    while (target >= minPage
        && target <= maxPage
        && pageSummaryIsVisiblyBlank(summaryForPage(target))) {
        const nextTarget = target + step
        if (nextTarget < minPage || nextTarget > maxPage) break
        target = nextTarget
    }
    return target
}

export const normalizeSingleMediaPageTarget = ({ page, pages, isSingleMedia = false } = {}) => {
    if (!ENABLE_SINGLE_MEDIA_PAGE_NORMALIZATION || !isSingleMedia || !Number.isFinite(page) || pages !== 3) {
        return page
    }
    return 1
}

export const paginatorAnchorForLocalPage = ({ localPage, textPageCount } = {}) => {
    const normalizedTextPageCount = Number.isFinite(textPageCount)
        ? Math.max(1, Math.round(textPageCount))
        : 1
    const normalizedLocalPage = Number.isFinite(localPage)
        ? Math.max(0, Math.round(localPage))
        : 0
    const targetLocalPage = Math.min(normalizedTextPageCount - 1, normalizedLocalPage)
    return normalizedTextPageCount > 1
        ? Math.max(0, Math.min(1, targetLocalPage / (normalizedTextPageCount - 1)))
        : 0
}

const IGNORED_TRAILING_SUBTREE_TAGS = new Set([
    'reader-sentinel',
    'script',
    'style',
    'noscript',
    'template',
    'link',
    'meta',
])

const SUBSTANTIVE_MEDIA_OR_VOID_TAGS = new Set([
    'img',
    'svg',
    'image',
    'video',
    'audio',
    'canvas',
    'iframe',
    'object',
    'embed',
    'hr',
    'math',
    'input',
    'textarea',
    'select',
    'button',
])

const HAS_VISIBLE_TEXT_CHARACTER = /[^\s\u200B-\u200D\u2060\uFEFF]/

const normalizedNodeTagName = node =>
    typeof node?.localName === 'string' && node.localName
        ? node.localName.toLowerCase()
        : (typeof node?.tagName === 'string' ? node.tagName.toLowerCase() : '')

export const findLastSubstantiveContentNode = (root, { hasVisibleBox = null, isSubtreeHidden = null } = {}) => {
    if (!root) return null
    const acceptsVisibleBox = node => (typeof hasVisibleBox === 'function' ? hasVisibleBox(node) === true : true)
    const skipsHiddenSubtree = node => (typeof isSubtreeHidden === 'function' ? isSubtreeHidden(node) === true : false)
    const walkBackward = container => {
        const children = container?.childNodes
        if (!children || children.length === 0) return null
        for (let index = children.length - 1; index >= 0; index -= 1) {
            const node = children[index]
            if (!node) continue
            if (node.nodeType === 3) {
                if (HAS_VISIBLE_TEXT_CHARACTER.test(node.nodeValue || '') && acceptsVisibleBox(node)) {
                    return node
                }
                continue
            }
            if (node.nodeType !== 1) continue
            if (node.hidden === true || node.style?.display === 'none') continue
            const tag = normalizedNodeTagName(node)
            if (IGNORED_TRAILING_SUBTREE_TAGS.has(tag)) continue
            if (skipsHiddenSubtree(node)) continue
            if (SUBSTANTIVE_MEDIA_OR_VOID_TAGS.has(tag)) {
                if (acceptsVisibleBox(node)) return node
                continue
            }
            const descendant = walkBackward(node)
            if (descendant) return descendant
        }
        return null
    }
    return walkBackward(root)
}

export const computeNodeLastColumnPage = ({
    rects,
    rootStart = 0,
    rootEnd = 0,
    side = 'width',
    rtl = false,
    pageSize,
    gap = 0,
} = {}) => {
    if (!Number.isFinite(pageSize) || pageSize <= 0 || !rects) return null
    const list = Array.isArray(rects) ? rects : Array.from(rects)
    if (list.length === 0) return null
    const normalizedGap = Number.isFinite(gap) ? Math.max(0, gap) : 0
    const maxProbeOffset = Math.max(1, normalizedGap * 0.5 + 4)
    let maxPage = null
    for (const rect of list) {
        if (!rect) continue
        const width = Number(rect.width) || 0
        const height = Number(rect.height) || 0
        if (width <= 0 && height <= 0) continue
        const rectExtent = side === 'height' ? height : width
        const rectStart = side === 'height'
            ? (Number(rect.top) - rootStart)
            : (rtl ? (rootEnd - Number(rect.right)) : (Number(rect.left) - rootStart))
        if (!Number.isFinite(rectStart)) continue
        const probeOffset = Math.min(Math.max(0, rectExtent) * 0.5, maxProbeOffset)
        let page = Math.max(1, Math.floor(Math.max(0, rectStart + probeOffset) / pageSize) + 1)
        if (rectExtent > pageSize * 1.15) {
            const rectEnd = side === 'height'
                ? (Number(rect.bottom) - rootStart)
                : (rtl ? (rootEnd - Number(rect.left)) : (Number(rect.right) - rootStart))
            if (Number.isFinite(rectEnd)) {
                page = Math.max(page, Math.ceil(Math.max(0, rectEnd - 1) / pageSize))
            }
        }
        if (maxPage === null || page > maxPage) {
            maxPage = page
        }
    }
    return maxPage
}

export const computeColumnPageCount = ({
    contentSize,
    pageSize,
    subpixelEpsilonPx = 1,
    lastSubstantivePage = null,
    maxTrailingOverhangPx = 0,
} = {}) => {
    if (!Number.isFinite(pageSize) || pageSize <= 0) return 1
    if (!Number.isFinite(contentSize) || contentSize <= 0) return 1
    const epsilon = Number.isFinite(subpixelEpsilonPx)
        ? Math.max(0, Math.min(subpixelEpsilonPx, pageSize * 0.05))
        : 0
    const rawPageCount = Math.max(1, Math.ceil(Math.max(0, contentSize - epsilon) / pageSize))
    if (
        Number.isInteger(lastSubstantivePage)
        && lastSubstantivePage >= 1
        && rawPageCount > lastSubstantivePage
    ) {
        const overhangLimit = Number.isFinite(maxTrailingOverhangPx)
            ? Math.max(0, Math.min(maxTrailingOverhangPx, pageSize * 0.15))
            : 0
        const overshoot = contentSize - lastSubstantivePage * pageSize
        if (overshoot <= Math.max(epsilon, overhangLimit)) {
            return lastSubstantivePage
        }
    }
    return rawPageCount
}

export const MANABI_EXPANDED_SIZE_CACHE_STORAGE_KEY = 'manabi.paginator.expandedSizeCache.v1'
export const MANABI_EXPANDED_SIZE_CACHE_MAX_ENTRIES = 64

export const expandedSizeCacheKey = (doc, layout, vertical, rtl) => {
    try {
        const fingerprint = doc?.body?.dataset?.mnbNativeContentFingerprint || ''
        const rawHref = doc?.location?.href || ''
        if (!fingerprint || !rawHref) return null
        const parsed = new URL(rawHref)
        const subpath = parsed.searchParams.get('subpath') || ''
        if (!subpath) return null
        const sourceURL = parsed.searchParams.get('sourceURL') || parsed.pathname || ''
        const body = doc?.body
        const presentationRevision = body?.dataset?.mnbPresentationRevision || ''
        const fontFamily = (vertical
            ? body?.style?.getPropertyValue('--mnb-content-vertical-font')
            : body?.style?.getPropertyValue('--mnb-content-font')) || ''
        const fontSize = body?.style?.fontSize || ''
        const fontWeight = body?.style?.fontWeight || ''
        const furigana = body?.dataset?.mnbFuriganaEnabled || ''
        const romaji = body?.dataset?.mnbRomajiModeEnabled || ''
        const fontInjected = doc?.documentElement?.dataset?.mnbFontInjected || ''
        const fontsStatus = doc?.fonts?.status || ''
        return [
            sourceURL,
            subpath,
            fingerprint,
            vertical ? 1 : 0,
            rtl ? 1 : 0,
            Math.round(Number(layout?.width) || 0),
            Math.round(Number(layout?.height) || 0),
            Math.round(Number(layout?.columnWidth) || 0),
            Math.round(Number(layout?.gap) || 0),
            Number(layout?.divisor) || 0,
            presentationRevision,
            fontSize,
            fontFamily,
            fontWeight,
            furigana,
            romaji,
            fontInjected,
            fontsStatus,
        ].join('|')
    } catch (_error) {
        return null
    }
}

export const readCachedExpandedSize = (key, minSize, expectedSide, storage = globalThis.localStorage) => {
    if (!key) return null
    try {
        if (!storage) return null
        const raw = storage.getItem(MANABI_EXPANDED_SIZE_CACHE_STORAGE_KEY)
        if (!raw) return null
        const map = JSON.parse(raw)
        const entry = map && typeof map === 'object' ? map[key] : null
        if (!entry || entry.s !== expectedSide) return null
        const value = Number(entry.v)
        if (!Number.isFinite(value) || value < minSize || value > minSize * 5000) return null
        return value
    } catch (_error) {
        return null
    }
}

const CSS_PX_VALUE_RE = /^-?\d+(?:\.\d+)?px$/

export const cssPixelValuesMatch = (current, next, epsilon = 0.01) => {
    if (current === next) return true
    if (typeof current !== 'string' || typeof next !== 'string') return false
    if (!CSS_PX_VALUE_RE.test(current) || !CSS_PX_VALUE_RE.test(next)) return false
    return Math.abs(Number.parseFloat(current) - Number.parseFloat(next)) <= epsilon
}

export const writeCachedExpandedSize = (key, expandedSize, side, storage = globalThis.localStorage) => {
    if (!key || !Number.isFinite(expandedSize) || expandedSize <= 0) return
    try {
        if (!storage) return
        const raw = storage.getItem(MANABI_EXPANDED_SIZE_CACHE_STORAGE_KEY)
        const map = (raw ? JSON.parse(raw) : null) || {}
        if (typeof map !== 'object' || Array.isArray(map)) return
        delete map[key]
        map[key] = { v: Number(expandedSize.toFixed(4)), s: side }
        const keys = Object.keys(map)
        while (keys.length > MANABI_EXPANDED_SIZE_CACHE_MAX_ENTRIES) {
            delete map[keys.shift()]
        }
        storage.setItem(MANABI_EXPANDED_SIZE_CACHE_STORAGE_KEY, JSON.stringify(map))
    } catch (_error) {}
}
