import { normalizeEbookPackageSessionID } from './ebook-native-source-request.js'
export const processedSectionURLForHref = (sourceURL, href, writingDirection = null, packageSessionID = null) => {
    if (typeof sourceURL !== 'string' || sourceURL.length === 0) return null
    if (typeof href !== 'string' || href.length === 0) return null
    const params = new URLSearchParams({ sourceURL, subpath: href, direct: '1' })
    const sessionID = normalizeEbookPackageSessionID(packageSessionID)
    if (sessionID !== null) params.set('packageSessionID', sessionID)
    if (writingDirection?.direction) params.set('mnbWritingDirection', writingDirection.direction)
    if (writingDirection?.writingMode) params.set('mnbWritingMode', writingDirection.writingMode)
    return `ebook://ebook/processed-section?${params.toString()}`
}

export const prepareWritingDirectionStylesheets = async ({
    head, loadText, resolveArchivePath, signal, blobURLs,
}) => {
    const stylesheetLinks = Array.from(head.querySelectorAll?.('link[rel="stylesheet"][href]') ?? [])
    for (const link of stylesheetLinks) {
        if (signal?.aborted) return
        const path = resolveArchivePath?.(link.getAttribute('href'))
        if (!path) continue
        try {
            const css = await loadText?.(path, { signal })
            if (signal?.aborted) return
            if (!css) continue
            const url = URL.createObjectURL(new Blob([css], { type: 'text/css' }))
            blobURLs.push(url)
            link.href = url
        } catch (_error) {}
    }
}


// Archive entries and the base are literal ZIP names. Decode each URI path
// component exactly once and never send a foreign reference to local storage.
export const resolveEbookArchiveStylesheetPath = (href, base) => {
    if (typeof href !== 'string' || typeof base !== 'string') return null
    const reference = href.replace(/^[\u0000-\u0020]+|[\u0000-\u0020]+$/g, '').split(/[?#]/, 1)[0]
    if (!reference || reference.startsWith('//') || /^[a-z][a-z\d+.-]*:/i.test(reference)) return null
    const absolute = reference.startsWith('/')
    const components = absolute ? [] : base.split('/').slice(0, -1)
    try {
        for (const encoded of (absolute ? reference.slice(1) : reference).split('/')) {
            if (encoded === '.') continue
            if (encoded === '..') {
                if (components.length === 0) return null
                components.pop()
                continue
            }
            const component = decodeURIComponent(encoded)
            if (!component || component === '.' || component === '..' || /[\/\\\u0000-\u001f\u007f]/.test(component)) {
                return null
            }
            components.push(component)
        }
        return components.length > 0 ? components.join('/') : null
    } catch (error) {
        if (error instanceof URIError) return null
        throw error
    }
}
