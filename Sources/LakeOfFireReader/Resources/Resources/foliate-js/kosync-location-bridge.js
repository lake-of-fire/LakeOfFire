// Pure DOM <-> authored Unicode code-point offset bridge for KOReader Sync (KOSync).
// Transparently unwraps Manabi's `#reader-content`, `[data-mnb-reader-content-root]`,
// `<m-s>`, `<m-m>`, `<m-t>`, and `<m-c>` wrappers. Publisher annotations and
// scripts keep their place in the tree but contribute no authored text.

import { getPrimaryRendererContent, getPrimaryRendererContentIndex } from './renderer-content.js'
import { rendererNavigationAccepted, rendererNavigationInFlight } from './renderer-navigation.js'

const NON_TEXT_PUBLISHER_TAGS = new Set(['rt', 'rp', 'rtc', 'script', 'style', 'template'])

const BLOCK_TAG_NAMES = new Set([
    'address', 'article', 'aside', 'blockquote', 'body', 'dd', 'details',
    'dialog', 'div', 'dl', 'dt', 'fieldset', 'figcaption', 'figure',
    'footer', 'form', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'header',
    'hgroup', 'hr', 'li', 'main', 'nav', 'ol', 'p', 'pre', 'section',
    'table', 'tbody', 'td', 'tfoot', 'th', 'thead', 'tr', 'ul',
])

const SKIPPED_CLASS_NAMES = [
    'mnb-tracking-container',
    'mnb-tracking-marker',
    'mnb-tracking-status',
    'mnb-tracking-status-tip',
    'mnb-tracking-unlock-button',
    'mnb-tracking-status-unlock-button',
    'mnb-tracking-status-unlock-button-container',
]

const SKIPPED_IDS = new Set([
    'mnb-tracking-section-subscription-preview-inline-notice',
])

const MANABI_TRANSPARENT_WRAPPERS = new Set(['m-s', 'm-m', 'm-t', 'm-c'])

const ELEMENT_NODE = 1
const TEXT_NODE = 3
const CDATA_SECTION_NODE = 4

const isTextOrCDATANode = node => node?.nodeType === TEXT_NODE || node?.nodeType === CDATA_SECTION_NODE

const localTagName = node => {
    const raw = node?.localName ?? node?.tagName ?? ''
    const lower = String(raw).toLowerCase()
    const colon = lower.lastIndexOf(':')
    return colon >= 0 ? lower.slice(colon + 1) : lower
}

const isReaderChrome = el => {
    if (localTagName(el) === 'reader-sentinel') return true
    if (el.id && SKIPPED_IDS.has(el.id)) return true
    if (el.classList?.contains) {
        for (const cls of SKIPPED_CLASS_NAMES) {
            if (el.classList.contains(cls)) return true
        }
    }
    return false
}

const isASCIIWhitespaceOnly = text => {
    for (let i = 0; i < text.length; i += 1) {
        const c = text.charCodeAt(i)
        if (c !== 0x20 && c !== 0x09 && c !== 0x0A && c !== 0x0D && c !== 0x0C) {
            return false
        }
    }
    return true
}

const isPreformattedElement = (el, inherited) => {
    if (inherited) return true
    if (!el || el.nodeType !== ELEMENT_NODE) return false
    if (localTagName(el) === 'pre') return true
    const style = el.getAttribute?.('style') ?? ''
    if (!style) return false
    return style.toLowerCase().replace(/\s+/g, '').includes('white-space:pre')
}

export const countCodePointsInSlice = (text, utf16End = text.length) => {
    const end = Math.max(0, Math.min(text.length, utf16End))
    let count = 0
    for (let i = 0; i < end; ) {
        const code = text.charCodeAt(i)
        if (code >= 0xD800 && code <= 0xDBFF && i + 1 < end) {
            const next = text.charCodeAt(i + 1)
            if (next >= 0xDC00 && next <= 0xDFFF) {
                i += 2
                count += 1
                continue
            }
        }
        i += 1
        count += 1
    }
    return count
}

export const utf16OffsetForCodePoints = (text, targetCodePoints) => {
    const target = Math.max(0, targetCodePoints)
    let count = 0
    let i = 0
    while (i < text.length && count < target) {
        const code = text.charCodeAt(i)
        if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
            const next = text.charCodeAt(i + 1)
            if (next >= 0xDC00 && next <= 0xDFFF) {
                i += 2
                count += 1
                continue
            }
        }
        i += 1
        count += 1
    }
    return i
}

const isTransparentRuby = el => localTagName(el) === 'ruby'
    && (el.classList?.contains('mnb-gen') || el.classList?.contains('mnb-src-fwd'))

const isTransparentWrapper = el => {
    if (!el || el.nodeType !== ELEMENT_NODE) return false
    const tag = localTagName(el)
    if (MANABI_TRANSPARENT_WRAPPERS.has(tag)) return true
    if (tag === 'mnb-kern') return true
    if (isTransparentRuby(el)) return true
    if (
        tag === 'span'
        && el.parentElement
        && localTagName(el.parentElement) === 'ruby'
        && el.parentElement.classList?.contains('mnb-src-fwd')
        && (!el.attributes || el.attributes.length === 0)
    ) {
        return true
    }
    if (el.id === 'reader-content') return true
    if (el.hasAttribute?.('data-mnb-reader-content-root')) return true
    return false
}

// Flatten transparent Manabi wrappers into logical child runs matching the
// original publisher EPUB XHTML so `autoboxChildren` edge-whitespace stripping
// treats consecutive text inside `<m-s><m-m><m-t>...</m-t></m-m></m-s>` identically
// to the unannotated XML tree.
const collectLogicalChildren = (parent, out = [], inTransparentRuby = false) => {
    const childNodes = parent?.childNodes ?? []
    for (let i = 0; i < childNodes.length; i += 1) {
        const child = childNodes[i]
        if (isTextOrCDATANode(child)) {
            const text = child.nodeValue ?? ''
            if (!text.length) continue
            const prev = out[out.length - 1]
            if (prev?.kind === 'text') {
                prev.nodes.push(child)
                prev.text += text
            } else {
                out.push({ kind: 'text', nodes: [child], text })
            }
        } else if (child.nodeType === ELEMENT_NODE) {
            if (isReaderChrome(child)) continue
            if (NON_TEXT_PUBLISHER_TAGS.has(localTagName(child))) {
                // CREngine retains publisher tags when deciding whether an
                // adjacent whitespace run is at the edge of its siblings.
                if (!inTransparentRuby) out.push({ kind: 'element', el: child, skipsAuthoredText: true })
            } else if (isTransparentWrapper(child)) {
                collectLogicalChildren(child, out, inTransparentRuby || isTransparentRuby(child))
            } else {
                out.push({ kind: 'element', el: child })
            }
        }
    }
    return out
}

const collectAuthoredTextEntries = (element, isPreformatted, out = []) => {
    const nowPre = isPreformattedElement(element, isPreformatted)
    const logical = collectLogicalChildren(element)
    const isBlockItem = item => item.kind === 'element' && BLOCK_TAG_NAMES.has(localTagName(item.el))

    for (let i = 0; i < logical.length; i += 1) {
        const item = logical[i]
        if (item.kind === 'text') {
            if (!nowPre && isASCIIWhitespaceOnly(item.text)) {
                const atStart = i === 0
                const atEnd = i === logical.length - 1
                const prevIsBlock = i > 0 && isBlockItem(logical[i - 1])
                const nextIsBlock = i + 1 < logical.length && isBlockItem(logical[i + 1])
                if (atStart || atEnd || prevIsBlock || nextIsBlock) {
                    continue
                }
            }
            for (const textNode of item.nodes) {
                const value = textNode.nodeValue ?? ''
                if (!value.length) continue
                out.push({ node: textNode, text: value, codePoints: countCodePointsInSlice(value) })
            }
        } else if (!item.skipsAuthoredText) {
            collectAuthoredTextEntries(item.el, nowPre, out)
        }
    }
    return out
}

const authoredOffsetAtBoundary = (doc, entries, container, offset) => {
    if (!container || !doc.body.contains(container)) return 0
    const boundary = doc.createRange()
    boundary.setStart(container, offset)
    boundary.collapse(true)
    let cursor = 0
    for (const entry of entries) {
        if (entry.node === container) return cursor + countCodePointsInSlice(entry.text, offset)
        // Element offsets can sit after a paragraph, before a wrapper, or
        // inside omitted text. Compare the actual DOM boundary in every case.
        if (boundary.comparePoint(entry.node, 0) >= 0) break
        cursor += entry.codePoints
    }
    return cursor
}

export const authoredCodePointOffsetForPoint = (doc, containerNode, offset) => {
    if (!doc?.body) return 0
    const entries = collectAuthoredTextEntries(doc.body, false)
    return authoredOffsetAtBoundary(doc, entries, containerNode, offset)
}

export const rangeForAuthoredCodePointOffset = (doc, targetCodePointOffset) => {
    const body = doc?.body
    if (!body || typeof doc?.createRange !== 'function') return null
    const entries = collectAuthoredTextEntries(body, false)
    if (!entries.length) return null

    const target = Math.max(0, Math.floor(Number.isFinite(targetCodePointOffset) ? targetCodePointOffset : 0))
    let cursor = 0
    for (const entry of entries) {
        if (target < cursor + entry.codePoints) {
            const localCP = target - cursor
            const utf16Offset = utf16OffsetForCodePoints(entry.text, localCP)
            let utf16End = utf16Offset
            if (utf16Offset < entry.text.length) {
                const code = entry.text.charCodeAt(utf16Offset)
                const isPair = code >= 0xD800 && code <= 0xDBFF
                    && utf16Offset + 1 < entry.text.length
                    && entry.text.charCodeAt(utf16Offset + 1) >= 0xDC00
                    && entry.text.charCodeAt(utf16Offset + 1) <= 0xDFFF
                utf16End = Math.min(entry.text.length, utf16Offset + (isPair ? 2 : 1))
            }
            const range = doc.createRange()
            range.setStart(entry.node, utf16Offset)
            range.setEnd(entry.node, utf16End)
            return range
        }
        cursor += entry.codePoints
    }

    if (target > cursor) return null
    const last = entries[entries.length - 1]
    const len = last.text.length
    let start = len
    if (len > 0) {
        const lastCode = last.text.charCodeAt(len - 1)
        const isTrailingPair = len >= 2
            && lastCode >= 0xDC00 && lastCode <= 0xDFFF
            && last.text.charCodeAt(len - 2) >= 0xD800
            && last.text.charCodeAt(len - 2) <= 0xDBFF
        start = len - (isTrailingPair ? 2 : 1)
    }
    const range = doc.createRange()
    range.setStart(last.node, start)
    range.setEnd(last.node, len)
    return range
}

export const resolveOPFSpineIndex = (view, section) => {
    if (!section) return null
    const cfis = view?.book?.resources?.cfis
    if (Array.isArray(cfis)) {
        const index = section.cfi == null ? -1 : cfis.indexOf(section.cfi)
        return index >= 0 ? index : null
    }
    const index = view?.book?.sections?.indexOf(section) ?? -1
    return index >= 0 ? index : null
}

export const resolveSectionIndexForOPFSpine = (view, spineIndex) => {
    if (!Number.isInteger(spineIndex) || spineIndex < 0) return -1
    const cfis = view?.book?.resources?.cfis
    const sections = view?.book?.sections
    if (!Array.isArray(sections)) return -1
    if (Array.isArray(cfis)) {
        const sectionCFI = cfis[spineIndex]
        return sectionCFI == null ? -1 : sections.findIndex(s => s?.cfi === sectionCFI)
    }
    return spineIndex < sections.length ? spineIndex : -1
}

const captureRendererContent = renderer => {
    const content = getPrimaryRendererContent(renderer)
    return {
        index: content?.index ?? getPrimaryRendererContentIndex(renderer),
        doc: content?.doc ?? content?.document ?? null,
    }
}

const usableVisibleRange = (doc, range) => doc?.body
    && range?.startContainer?.ownerDocument === doc
    && range?.endContainer?.ownerDocument === doc
    && doc.body.contains(range.startContainer)
    && doc.body.contains(range.endContainer)
    // Paginator uses a collapsed body-start range when it has no visible sentinels.
    && !(range.collapsed && range.startContainer === doc.body && range.startOffset === 0)

// The paginator expands a visible sentinel to its neighbors. With just the
// chapter bookends, even the final page can therefore appear to start at zero.
// Keep the renderer fractions so the coordinator can encode a proportional cursor.
const spansMultiplePages = (range, location) => {
    const parent = range.startContainer
    if (parent !== range.endContainer || !parent.childNodes) return false
    const before = parent.childNodes[range.startOffset - 1]
    const after = parent.childNodes[range.endOffset]
    return localTagName(before) === 'reader-sentinel' && localTagName(after) === 'reader-sentinel'
        && before.id === 'reader-sentinel-0' && after.id === 'reader-sentinel-1'
        && (location.fractionInSection > 0 || location.maxScrollFraction > 0
            || (location.pageFraction > 0 && location.pageFraction < 1))
}

const clampedFraction = value => Number.isFinite(value) ? Math.max(0, Math.min(1, value)) : null

const capturedLocationIDs = new WeakMap()
let lastCapturedLocationID = 0

export const captureKOSyncLocation = async getView => {
    const view = getView()
    const renderer = view?.renderer
    const book = view?.book
    const location = view?.lastLocation
    if (!renderer || !book || !location || rendererNavigationInFlight(renderer)) return null
    // A renderer without progress metrics has not reported the beginning of the book.
    const fraction = clampedFraction(location.fraction)
    if (fraction === null) return null
    const { index, doc } = captureRendererContent(renderer)
    if (!Number.isInteger(index) || index !== location.index) return null

    let range = location.range
    if (doc && !usableVisibleRange(doc, range) && typeof renderer.getVisibleRange === 'function') {
        try {
            range = await renderer.getVisibleRange()
        } catch (_error) {
            range = null
        }
        if (getView() !== view || view.renderer !== renderer || view.book !== book
            || view.lastLocation !== location || rendererNavigationInFlight(renderer)) return null
        const current = captureRendererContent(renderer)
        if (current.index !== index || current.doc !== doc) return null
    }

    let startOffset = null
    let endOffset = null
    if (usableVisibleRange(doc, range) && !spansMultiplePages(range, location)) {
        const entries = collectAuthoredTextEntries(doc.body, false)
        if (entries.length) {
            startOffset = authoredOffsetAtBoundary(doc, entries, range.startContainer, range.startOffset)
            endOffset = authoredOffsetAtBoundary(doc, entries, range.endContainer, range.endOffset)
        }
    }
    let locationID = capturedLocationIDs.get(location)
    if (locationID === undefined) {
        if (lastCapturedLocationID === Number.MAX_SAFE_INTEGER) return null
        locationID = ++lastCapturedLocationID
        capturedLocationIDs.set(location, locationID)
    }
    return {
        locationID,
        spineIndex: resolveOPFSpineIndex(view, book.sections?.[index]),
        authoredCodePointStartOffset: startOffset,
        authoredCodePointEndOffset: endOffset,
        fractionInSection: clampedFraction(location.fractionInSection),
        fractionalCompletion: fraction,
    }
}

let nextKOSyncRelocationID = 0

export const navigateKOSyncLocation = async (getView, {
    spineIndex = null,
    authoredCodePointOffset = null,
    fallbackFraction = null,
    expectedLocationID = null,
    requiredSpineIndex = spineIndex,
    commitID = null,
    fallbackDirection = null,
} = {}) => {
    const view = getView()
    const renderer = view?.renderer
    const book = view?.book
    if (!renderer || !book) return { ok: false, mode: 'unavailable' }

    const originalLocation = view.lastLocation
    if (expectedLocationID !== null && capturedLocationIDs.get(originalLocation) !== expectedLocationID) {
        return { ok: false, mode: 'superseded' }
    }
    const isCurrent = () => getView() === view && view.renderer === renderer && view.book === book
    const attempt = async (mode, navigate, { index, signal } = {}) => {
        if (!isCurrent() || view.lastLocation !== originalLocation
            || rendererNavigationInFlight(renderer)) return { ok: false, mode: 'superseded' }
        const relocationID = `kosync-${commitID ?? ++nextKOSyncRelocationID}`
        const result = await navigate({ requireNavigationReceipt: true, relocationID, signal })
        const location = view.lastLocation
        if (!isCurrent() || rendererNavigationInFlight(renderer)) return { ok: false, mode: 'superseded' }

        if (rendererNavigationAccepted(result) && location?.relocationID === relocationID
            && (index === undefined || location.index === index)
            && location.index === getPrimaryRendererContentIndex(renderer)) return { ok: true, mode }

        // A missing destination permits a fallback. A different relocation
        // or a lost navigation owner may already belong to the reader's next move.
        const missingDestination = result?.reason === 'rendererDestinationUnavailable'
            || (signal?.aborted && result?.reason === 'rendererNavigationAborted')
        if (location !== originalLocation || (result?.ignored && !missingDestination)) {
            return { ok: false, mode: 'superseded' }
        }
        return { ok: false, mode }
    }

    const sectionIndex = resolveSectionIndexForOPFSpine(view, spineIndex)
    const fraction = clampedFraction(fallbackFraction)
    const hasAuthoredTarget = sectionIndex >= 0 && !view.isFixedLayout
        && Number.isInteger(authoredCodePointOffset) && authoredCodePointOffset > 0
    if (hasAuthoredTarget) {
        const controller = new AbortController()
        const result = await attempt('range', options => renderer.goTo({
            index: sectionIndex,
            anchor: doc => {
                const range = rangeForAuthoredCodePointOffset(doc, authoredCodePointOffset)
                // The paginator would treat a null anchor as chapter start.
                if (!range) controller.abort()
                return range
            },
        }, options), { index: sectionIndex, signal: controller.signal })
        if (result.ok || result.mode === 'superseded') return result
    }
    if (sectionIndex >= 0 && !hasAuthoredTarget) {
        const result = await attempt('section', options => renderer.goTo({
            index: sectionIndex,
            anchor: 0,
        }, options), { index: sectionIndex })
        if (result.ok || result.mode === 'superseded') return result
    }

    if (fraction !== null) {
        // Fractional completion measures through the visible page. Its inverse
        // can be the first page of the next chapter, or the neutral [0, 0]
        // for a book with no sizes. Validate before any physical navigation.
        const destination = view.resolveNavigation?.({ fraction })
        const index = destination?.index
        const section = book.sections?.[index]
        const size = Number(section?.size)
        if (!Number.isInteger(index) || !Number.isFinite(size) || size <= 0 || section.linear === 'no'
            || (requiredSpineIndex !== null && resolveOPFSpineIndex(view, section) !== requiredSpineIndex)) {
            return { ok: false, mode: 'unresolved' }
        }
        const direction = index !== originalLocation?.index
            ? Math.sign(index - originalLocation?.index)
            : Math.sign(destination.anchor - originalLocation?.fractionInSection)
        if (fallbackDirection && (direction !== fallbackDirection
            || Math.sign(fraction - originalLocation?.fraction) !== fallbackDirection)) {
            return { ok: false, mode: 'direction' }
        }
        return await attempt('fraction', options => view.goToFraction(fraction, options), { index })
    }
    return { ok: false, mode: 'unresolved' }
}
