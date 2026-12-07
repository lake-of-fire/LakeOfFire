import SwiftUIWebView

@MainActor
enum ReaderSVGImageReadinessBridge {
    static let userScript = WebViewUserScript(
        source: source,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false,
        in: .page
    )

    private static let source = #"""
    (() => {
        let url;
        try { url = new URL(window.location.href); } catch { return; }
        const isEbookURL = value => value.protocol === 'ebook:' && value.hostname === 'ebook';
        const isProcessedSection = isEbookURL(url) && url.pathname === '/processed-section';
        // Standalone SVG spine pages keep their SVG MIME type and use a blob URL.
        const frame = url.protocol === 'blob:' && document.contentType === 'image/svg+xml' ? window.frameElement : null;
        const isFixedLayoutSVG = frame?.getRootNode()?.host?.localName === 'foliate-fxl'
            && isEbookURL(frame.ownerDocument.location);
        if (!isProcessedSection && !isFixedLayoutSVG) return;

        const svgNamespace = 'http://www.w3.org/2000/svg';
        const states = new WeakMap();
        const listeners = new WeakMap();
        const observedImages = new WeakSet();
        const observedHrefs = new WeakMap();
        const processedEvents = new WeakSet();
        const keyFor = image => {
            const href = image.getAttribute('href')
                || image.getAttributeNS('http://www.w3.org/1999/xlink', 'href')
                || image.href?.baseVal
                || '';
            if (!href.trim()) return '';
            try { return new URL(href, document.baseURI).href; }
            catch { return href; }
        };
        const stateFor = image => {
            if (!image || image.localName !== 'image' || image.namespaceURI !== svgNamespace) return null;
            const state = states.get(image);
            return state && state.href === keyFor(image) ? state : null;
        };
        const observe = (image, callback) => {
            if (!image || image.localName !== 'image' || image.namespaceURI !== svgNamespace || typeof callback !== 'function') {
                return () => {};
            }
            let callbacks = listeners.get(image);
            if (!callbacks) {
                callbacks = new Set();
                listeners.set(image, callbacks);
            }
            callbacks.add(callback);
            const current = stateFor(image);
            if (current && callback(current) === true) callbacks.delete(callback);
            return () => callbacks.delete(callback);
        };
        const capture = event => {
            if (event.isTrusted !== true) return;
            if (processedEvents.has(event)) return;
            processedEvents.add(event);
            const image = event.target;
            if (!image || image.localName !== 'image' || image.namespaceURI !== svgNamespace) return;
            const href = keyFor(image);
            if (!href) return;
            const state = Object.freeze({ href, status: event.type === 'load' ? 'loaded' : 'error' });
            states.set(image, state);
            const callbacks = listeners.get(image);
            let completed = false;
            for (const callback of callbacks || []) {
                try {
                    if (callback(state) === true) completed = true;
                } catch {}
            }
            if (completed) listeners.delete(image);
        };
        const observeImage = image => {
            if (!image || image.localName !== 'image' || image.namespaceURI !== svgNamespace || observedImages.has(image)) return;
            observedImages.add(image);
            observedHrefs.set(image, keyFor(image));
            // An attributeFilter would exclude namespaced XLink hrefs. Limit
            // unfiltered attribute observation to SVG images in this document.
            mutationObserver.observe(image, { attributes: true });
            image.addEventListener('load', capture);
            image.addEventListener('error', capture);
        };
        const observeSubtree = root => {
            if (!root) return;
            observeImage(root);
            for (const image of root.querySelectorAll?.('image') || []) observeImage(image);
        };
        const mutationObserver = new MutationObserver(records => {
            for (const record of records) {
                if (record.type === 'attributes') {
                    const image = record.target;
                    if (image?.localName === 'image' && image.namespaceURI === svgNamespace) {
                        const href = keyFor(image);
                        if (observedHrefs.get(image) !== href) {
                            states.delete(image);
                            observedHrefs.set(image, href);
                        }
                    }
                    continue;
                }
                for (const node of record.addedNodes) observeSubtree(node);
            }
        });
        mutationObserver.observe(document, { childList: true, subtree: true });
        observeSubtree(document);
        document.addEventListener('load', capture, true);
        document.addEventListener('error', capture, true);
        Object.defineProperty(window, '__manabiSVGImageReadiness', {
            configurable: false,
            enumerable: false,
            value: Object.freeze({ stateFor, observe }),
        });
    })();
    """#
}
