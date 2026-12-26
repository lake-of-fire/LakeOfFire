export const rendererContents = renderer => {
    try {
        const contents = renderer?.getContents?.()
        return Array.isArray(contents) ? contents : []
    } catch (_error) {
        return []
    }
}

const rendererCurrentIndex = renderer => {
    try {
        const index = renderer?.currentIndex
        return Number.isInteger(index) ? index : null
    } catch (_error) {
        return null
    }
}

// A renderer can advance its navigation index before a replacement iframe is
// committed to the visible surface. Lookup publication must prefer the latter
// when the renderer makes it available.
const rendererDisplayedIndex = renderer => {
    try {
        const index = renderer?.displayedIndex
        return Number.isInteger(index) ? index : null
    } catch (_error) {
        return null
    }
}

const rendererPublicationIndex = renderer =>
    rendererDisplayedIndex(renderer) ?? rendererCurrentIndex(renderer)

const displayedContents = contents =>
    contents.filter(content => content?.isDisplayed !== false)

export const getPrimaryRendererContentIndex = renderer => {
    const currentIndex = rendererPublicationIndex(renderer)
    if (currentIndex !== null) return currentIndex
    const primaryContent = displayedContents(rendererContents(renderer))[0] ?? null
    return Number.isInteger(primaryContent?.index) ? primaryContent.index : null
}

export const getPrimaryRendererContent = renderer => {
    const contents = displayedContents(rendererContents(renderer))
    const currentIndex = rendererPublicationIndex(renderer)
    if (currentIndex !== null) {
        return contents.find(content => content?.index === currentIndex) ?? null
    }
    return contents[0] ?? null
}

export const getPrimaryRendererDocument = renderer => {
    const content = getPrimaryRendererContent(renderer)
    return content?.doc ?? content?.document ?? null
}

export const getCurrentRendererDocument = (renderer, explicitDocument = null) => {
    const primaryDocument = getPrimaryRendererDocument(renderer)
    if (explicitDocument !== null && explicitDocument !== undefined) {
        return explicitDocument === primaryDocument ? explicitDocument : null
    }
    return primaryDocument
}

export const activeRendererContentsForLookup = renderer => {
    const contents = displayedContents(rendererContents(renderer))
    const currentIndex = rendererPublicationIndex(renderer)
        ?? (Number.isInteger(contents[0]?.index) ? contents[0].index : null)
    return Number.isInteger(currentIndex)
        ? contents.filter(content => content?.index === currentIndex)
        : contents
}

const mediaSelector = 'img, svg, image, picture, video, object, iframe, canvas, embed'
const svgNamespace = 'http://www.w3.org/2000/svg'
const svgDescriptiveElements = new Set(['title', 'desc', 'metadata'])

const hasExactlyOneMediaItem = root => {
    if (root.matches(mediaSelector)) return true
    let foundMedia = false
    for (const media of root.querySelectorAll(mediaSelector)) {
        // A picture's fallback image or an SVG's embedded image is part of that item.
        if (root.contains(media.parentElement.closest(mediaSelector))) continue
        if (foundMedia) return false
        foundMedia = true
    }
    return foundMedia
}

export const hasSingleMediaWithoutText = root => {
    if (!hasExactlyOneMediaItem(root)) return false
    if (!root.textContent.trim()) return true
    // SVG descriptions remain in the document for accessibility. They do not
    // contribute text to layout, while captions and SVG <text> still do.
    const contentNodes = NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT | NodeFilter.SHOW_CDATA_SECTION
    const walker = root.ownerDocument.createTreeWalker(root, contentNodes, {
        acceptNode(node) {
            if (node.nodeType !== Node.ELEMENT_NODE) {
                return node.data.trim() ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP
            }
            if (node.namespaceURI === svgNamespace && svgDescriptiveElements.has(node.localName)) {
                return NodeFilter.FILTER_REJECT
            }
            return NodeFilter.FILTER_SKIP
        },
    })
    return walker.nextNode() === null
}

export const hasHTMLImageSource = image => !!image.currentSrc
    || image.hasAttribute('src') || image.hasAttribute('srcset')

export const isHTMLImageSettled = image => image.complete === true
    && (image.naturalWidth > 0 || hasHTMLImageSource(image))

export const visibleHTMLImageResourceKey = image => {
    const picture = image?.parentElement?.localName === 'picture' ? image.parentElement : null
    const pictureSources = picture
        ? Array.from(picture.children).filter(child => child.localName === 'source')
            .map(source => ['media', 'type', 'srcset', 'sizes'].map(name => source.getAttribute(name)))
        : []
    return JSON.stringify({
        currentSrc: image?.currentSrc || '',
        src: image?.getAttribute?.('src') || '',
        srcset: image?.getAttribute?.('srcset') || '',
        sizes: image?.getAttribute?.('sizes') || '',
        pictureSources,
    })
}
