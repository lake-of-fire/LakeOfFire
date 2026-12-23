// The native installer leaves its invitation on this document even if the
// module graph is still loading. Neither side needs to guess how long to wait.
export function installEbookViewerInitialization(window) {
    let postedID = null
    let retired = false
    window.addEventListener('pagehide', () => { retired = true }, { once: true })

    window.manabiMarkEbookViewerInitializedAck = (hostID = postedID) => {
        if (retired || !postedID || hostID !== postedID || hostID !== window.manabiEbookHostID) return false
        return true
    }
    window.manabiEbookViewerHostReady = () => {
        const hostID = window.manabiEbookHostID
        // ACK confirms ownership before native package preparation. A new
        // host may supersede that work until loadEBook starts in this window.
        if (retired || window.manabiLoadEBookStarted || !hostID || postedID === hostID) return
        const handler = window.webkit?.messageHandlers?.ebookViewerInitialized
        if (typeof handler?.postMessage !== 'function') return
        postedID = hostID
        try {
            handler.postMessage({ hostID })
        } catch {
            // A disconnected WebKit handler can still be present. Keep
            // the invitation retryable without retiring a replacement host.
            if (postedID === hostID) postedID = null
        }
    }
    window.manabiRetryEbookViewerInitializedIfNeeded = () => {
        if (retired || window.manabiLoadEBookStarted || !window.manabiEbookHostID || postedID === window.manabiEbookHostID) return false
        window.manabiEbookViewerHostReady()
        return postedID === window.manabiEbookHostID
    }
    window.manabiEbookViewerHostReady()
}
