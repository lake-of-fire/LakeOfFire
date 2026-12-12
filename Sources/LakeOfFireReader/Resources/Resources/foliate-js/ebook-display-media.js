// Images can finish before or after the renderer reports a display. The frame's
// document-start script records early SVG events. Engines without that script
// can also confirm a still-current resource via SVGImageElement.decode().
const svgOutcomes = new WeakMap()
const svgKey = image => {
    const href = image.getAttribute('href')
        || image.getAttributeNS('http://www.w3.org/1999/xlink', 'href')
        || image.href?.baseVal || ''
    if (!href.trim()) return ''
    try { return new URL(href, image.baseURI).href }
    catch { return href }
}

const imageStatus = image => {
    if (image.localName === 'img') {
        if (!image.complete) return 'pending'
        if (image.naturalWidth > 0) return 'loaded'
        if (!image.currentSrc && !image.hasAttribute('src') && !image.hasAttribute('srcset')) return 'pending'
        if (image.alt?.trim() || image.hasAttribute('width') || image.hasAttribute('height')
            || image.style?.width || image.style?.height) return 'fallback'
        return 'error'
    }
    const href = svgKey(image)
    const captured = image.ownerDocument.defaultView?.__manabiSVGImageReadiness?.stateFor(image)
    if (href && captured?.href === href) return captured.status
    const decoded = svgOutcomes.get(image)
    return href && decoded?.href === href ? decoded.status : 'pending'
}

const ignored = 'head, script, style, template, noscript, title, desc, metadata, defs, symbol, '
    + 'clipPath, mask, marker, pattern, reader-sentinel, [data-mnb-image-failure-recovery]'
const media = 'img, image, video, canvas, object, embed, iframe, use, path, rect, circle, ellipse, line, polygon, polyline'

const isVisible = (win, element) => {
    if (!element || win.getComputedStyle(element).visibility !== 'visible') return false
    for (let current = element; current; current = current.parentElement) {
        const style = win.getComputedStyle(current)
        if (style.display === 'none' || style.contentVisibility === 'hidden' || Number(style.opacity) === 0) return false
    }
    return true
}

export const probeUnsegmentedDisplay = (doc, bounds, rectIntersectsBounds) => {
    const win = doc?.defaultView
    const root = doc?.querySelector?.('[data-mnb-reader-content-root]')
        || doc?.getElementById?.('reader-content') || doc?.body || doc?.documentElement
    if (!root || !win || !doc.createTreeWalker) return {}
    // The paginator measures tracked text separately. Fixed-layout frames
    // have no paginator window, so their page probe must include that text.
    const fixedPage = win.frameElement?.getRootNode?.()?.host?.localName === 'foliate-fxl'
    if (!bounds && fixedPage) {
        bounds = { left: 0, top: 0, right: win.innerWidth, bottom: win.innerHeight }
    }
    if (!bounds) return {}
    const skip = fixedPage ? ignored : ignored + ', m-m'
    const nodeTypes = NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION
    const walker = doc.createTreeWalker(root, nodeTypes, {
        acceptNode(node) {
            return node.nodeType === Node.ELEMENT_NODE && node.matches(skip)
                ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT
        },
    })
    const range = doc.createRange()
    const images = []
    let pending = false
    let fallback = false
    let failure = null
    const anchorVisible = rect => rect.left >= bounds.left && rect.left < bounds.right
        && rect.top >= bounds.top && rect.top < bounds.bottom
    for (let node = root; node; node = walker.nextNode()) {
        const text = node.nodeType === Node.TEXT_NODE || node.nodeType === Node.CDATA_SECTION_NODE
        if (text ? !node.data.trim() : !node.matches(media)) continue
        if (text) range.selectNodeContents(node)
        const rects = Array.from((text ? range : node).getClientRects())
        const image = !text && (node.localName === 'img'
            || (node.localName === 'image' && node.namespaceURI === 'http://www.w3.org/2000/svg'))
        const status = image ? imageStatus(node) : null
        // Before an intrinsic-size image loads, only its insertion point may be visible.
        const checkAnchor = node.localName === 'img' && status !== 'loaded'
        const visible = rects.some(rect => rectIntersectsBounds(rect, bounds)
            || (checkAnchor && anchorVisible(rect)))
            || (checkAnchor && !rects.length && anchorVisible(node.getBoundingClientRect()))
        if (!visible || !isVisible(win, text ? node.parentElement : node)) continue
        if (text) return { kind: 'text' }
        if (!image || status === 'loaded') return { kind: 'media' }
        if (status === 'fallback') fallback = true
        else {
            images.push(node)
            if (status === 'pending') pending = true
            else if (!failure || (failure.localName === 'img' && node.localName === 'image')) failure = node
        }
    }
    if (pending) return { images }
    if (fallback) return { kind: 'media' }
    return { images, failure }
}

const showFailure = (doc, image) => {
    const frame = doc.defaultView.frameElement
    const parent = doc.body ?? (frame?.getRootNode()?.host?.localName === 'foliate-fxl' ? frame.parentElement : null)
    if (!parent || image.ownerDocument !== doc || !image.isConnected) return null
    // Standalone SVG pages have no HTML body. Keep their status in the frame wrapper.
    const status = parent.ownerDocument.createElementNS('http://www.w3.org/1999/xhtml', 'div')
    status.setAttribute('data-mnb-image-failure-recovery', '')
    if (image.localName === 'image') status.setAttribute('data-mnb-svg-image-failure-recovery', '')
    status.setAttribute('role', 'status')
    status.setAttribute('aria-live', 'polite')
    status.textContent = 'Image unavailable'
    Object.assign(status.style, {
        position: doc.body ? 'fixed' : 'absolute', inset: '0', zIndex: '2147483646', display: 'flex',
        alignItems: 'center', justifyContent: 'center', boxSizing: 'border-box',
        padding: '24px', background: 'var(--theme-background-color, Canvas)',
        color: 'var(--theme-text-color, CanvasText)', font: '16px system-ui, sans-serif',
        textAlign: 'center', pointerEvents: 'none',
    })
    parent.append(status)
    return status
}

// One subscription belongs to one displayed page. Re-probe on the next frame
// rather than allowing an event from a sibling image to clear the cover directly.
export const watchDisplayedImages = (doc, { images, failure }, refresh) => {
    const win = doc.defaultView
    let frame = null
    let disposed = false
    const status = failure ? showFailure(doc, failure) : null
    const schedule = () => {
        if (disposed || frame !== null) return
        frame = win.requestAnimationFrame(() => {
            frame = null
            if (!disposed) refresh()
        })
    }
    const accept = (image, href, result) => {
        if (disposed || !href || image.ownerDocument !== doc || !image.isConnected || svgKey(image) !== href) return
        svgOutcomes.set(image, { href, status: result })
        schedule()
    }
    const settled = event => {
        if (!event.isTrusted) return
        const image = event.target
        if (image.localName === 'image') accept(image, svgKey(image), event.type === 'load' ? 'loaded' : 'error')
        else schedule()
    }
    const observer = new MutationObserver(records => {
        for (const { target, attributeName, type } of records) {
            if (type === 'childList') {
                if (images.some(image => image.ownerDocument !== doc || !image.isConnected)) {
                    if (failure && (failure.ownerDocument !== doc || !failure.isConnected)) status?.remove()
                    schedule()
                }
                continue
            }
            if (!['href', 'src', 'srcset'].includes(attributeName)) continue
            svgOutcomes.delete(target)
            if (failure === target) status?.remove()
            // A sibling retry cannot retire the failed resource's notice.
            if (!status?.isConnected) schedule()
        }
    })
    observer.observe(doc, { childList: true, subtree: true })
    for (const image of images) {
        image.addEventListener('load', settled)
        image.addEventListener('error', settled)
        observer.observe(image, { attributes: true })
        if (image.localName !== 'image' || typeof image.decode !== 'function') continue
        const href = svgKey(image)
        if (!href || imageStatus(image) !== 'pending') continue
        const failed = () => {
            // A source replacement can reject an old decode before a native
            // load/error event. The document-start capture remains authoritative.
            if (!win.__manabiSVGImageReadiness) accept(image, href, 'error')
        }
        try { image.decode().then(() => accept(image, href, 'loaded'), failed) }
        catch { failed() }
    }
    const dispose = () => {
        disposed = true
        if (frame !== null) win.cancelAnimationFrame(frame)
        observer.disconnect()
        status?.remove()
        for (const image of images) {
            image.removeEventListener('load', settled)
            image.removeEventListener('error', settled)
        }
        win.removeEventListener('pagehide', dispose)
    }
    win.addEventListener('pagehide', dispose, { once: true })
    return { dispose, status, failure, images, doc }
}
