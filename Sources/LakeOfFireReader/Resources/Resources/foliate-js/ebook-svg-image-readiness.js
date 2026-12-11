// WebKit may dispatch an SVG image's non-bubbling load/error before the
// paginator publishes its frame. Capture the outcome in that document only.
((isBook = url => url.protocol === 'ebook:' && url.hostname === 'ebook',
    isSection = url => isBook(url) && url.pathname === '/processed-section') => {
    const url = new URL(window.location.href)
    const frame = url.protocol === 'blob:' && document.contentType === 'image/svg+xml'
        ? window.frameElement : null
    const fixedSVG = frame?.getRootNode()?.host?.localName === 'foliate-fxl'
        && isBook(frame.ownerDocument.location)
    if ((!isSection(url) && !fixedSVG) || window.__manabiSVGImageReadiness) return

    const states = new WeakMap()
    const isImage = image => image?.localName === 'image'
        && image.namespaceURI === 'http://www.w3.org/2000/svg'
        && image.ownerDocument === document
    const keyFor = image => {
        const href = image.getAttribute('href')
            || image.getAttributeNS('http://www.w3.org/1999/xlink', 'href')
            || image.href?.baseVal || ''
        if (!href.trim()) return ''
        try { return new URL(href, image.baseURI).href }
        catch { return href }
    }
    const stateFor = image => {
        if (!isImage(image)) return null
        const state = states.get(image)
        return state && state.href === keyFor(image) ? state : null
    }
    const capture = event => {
        if (!event.isTrusted || !isImage(event.target)) return
        const image = event.target
        const href = keyFor(image)
        if (href) states.set(image, Object.freeze({ href, status: event.type === 'load' ? 'loaded' : 'error' }))
    }
    // Retire a cached result as soon as the image changes source. Filtering
    // attributes by name would skip namespaced xlink:href changes.
    const observed = new WeakSet()
    const observe = image => {
        if (!isImage(image) || observed.has(image)) return
        observed.add(image)
        observer.observe(image, { attributes: true })
        image.addEventListener('load', capture)
        image.addEventListener('error', capture)
    }
    const observeTree = root => {
        observe(root)
        for (const image of root.querySelectorAll?.('image') || []) observe(image)
    }
    const observer = new MutationObserver(records => {
        for (const record of records) {
            if (record.type === 'attributes') {
                if (!stateFor(record.target)) states.delete(record.target)
            } else {
                for (const node of record.addedNodes) observeTree(node)
            }
        }
    })
    observer.observe(document, { childList: true, subtree: true })
    observeTree(document)
    document.addEventListener('load', capture, true)
    document.addEventListener('error', capture, true)
    window.addEventListener('pagehide', () => {
        observer.disconnect()
        document.removeEventListener('load', capture, true)
        document.removeEventListener('error', capture, true)
        for (const image of document.querySelectorAll('image')) {
            image.removeEventListener('load', capture)
            image.removeEventListener('error', capture)
        }
    }, { once: true })
    Object.defineProperty(window, '__manabiSVGImageReadiness', {
        value: Object.freeze({ stateFor }),
    })
})
