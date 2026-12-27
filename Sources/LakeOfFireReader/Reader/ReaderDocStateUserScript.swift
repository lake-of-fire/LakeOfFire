import SwiftUIWebView
import WebKit

let releaseManagedReaderFontFirstPaintJavaScript = #"""
root => {
    if (root !== document.documentElement || root?.dataset.mnbFontFirstPaint !== 'pending') return;
    root.dataset.mnbFontFirstPaint = 'revealed';
    delete root.dataset.mnbFontPending;
    root.dataset.mnbFontReady = '1';
    root.dataset.mnbReaderRenderReady = '1';
    if (document.body) document.body.dataset.mnbReaderRenderReady = '1';
    root.dispatchEvent(new Event('manabi-reader-font-first-paint-settled'));
}
"""#

/// Reports the explicit reader render-ready contract to the native reader host.
/// Reader markup owns the `mnb` dataset keys; SwiftUIWebView only transports messages.
@MainActor
struct ReaderDocStateUserScript {
    let userScript: WebViewUserScript

    init() {
        let traceVisibleLayout = ReaderArticleRenderTrace.isEnabled
        let contents = """
(function () {
    try {
        const fontRoot = document.documentElement;
        if (fontRoot?.dataset.mnbFontFirstPaint === 'pending') {
            const deadline = setTimeout(() => (\(releaseManagedReaderFontFirstPaintJavaScript))(fontRoot), 1500);
            fontRoot.addEventListener('manabi-reader-font-first-paint-settled', () => clearTimeout(deadline), { once: true });
        }
        const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.readerDocState;
        if (!handler || typeof handler.postMessage !== "function") { return; }
        const bootstrapNow = (typeof performance !== "undefined" && typeof performance.now === "function")
            ? performance.now.bind(performance)
            : () => Date.now();
        const bootstrapStartedAt = bootstrapNow();
        const isEbookDocument = window.location.href.startsWith("ebook://");
        window.__swiftUIWebViewNavigationScrollSemantics = function() {
            const body = document.body;
            const isNonEBookReaderMode = !isEbookDocument
                && Boolean(body?.classList?.contains("readability-mode"))
                && body?.dataset?.isEbook !== "true";
            const content = document.getElementById("reader-content") || body || document.documentElement;
            const writingMode = content
                ? String(getComputedStyle(content)?.writingMode || "").toLowerCase()
                : "";
            if (isNonEBookReaderMode && !writingMode.startsWith("vertical")) {
                return { axis: "vertical", horizontalForwardSign: 1 };
            }
            const resolved = typeof window.manabiResolveReaderWritingDirection === "function"
                ? window.manabiResolveReaderWritingDirection()
                : null;
            const vertical = Boolean(resolved?.vertical) || writingMode.startsWith("vertical");
            if (!vertical) {
                return { axis: "vertical", horizontalForwardSign: 1 };
            }
            const verticalRTL = Boolean(resolved?.verticalRTL) || writingMode.startsWith("vertical-rl");
            return { axis: "horizontal", horizontalForwardSign: verticalRTL ? -1 : 1 };
        };
        let stateMachine = { stopped: false, attempts: 0 };
        let rafHandle = { value: 0 };
        let timeoutHandle = { value: 0 };
        let observer = isEbookDocument ? null : new MutationObserver(() => {
            postState("mutation");
        });
        function rounded(value) {
            if (typeof value !== "number" || !Number.isFinite(value)) { return null; }
            return Math.round(value * 1000) / 1000;
        }
        function currentState(reason) {
            const html = document.documentElement;
            const body = document.body;
            const readerContent = document.getElementById("reader-content");
            const readerStage = document.getElementById("reader-stage");
            const foliateView = readerStage?.querySelector?.("foliate-view") ?? document.querySelector("foliate-view");
            const hasReaderContent = !!readerContent || !!foliateView;
            const hasRenderReadyMarker = html?.dataset?.mnbReaderRenderReady === '1'
                || body?.dataset?.mnbReaderRenderReady === '1';
            const fontPending = html?.dataset?.mnbFontPending === '1'
                || html?.dataset?.mnbFontFirstPaint === 'pending';
            return {
                href: window.location.href,
                elapsedMs: rounded(bootstrapNow() - bootstrapStartedAt),
                readyState: document.readyState,
                hasBody: !!body,
                hasReaderContent,
                hasRenderReadyMarker,
                fontPending,
                hasReaderRenderReady: hasRenderReadyMarker && hasReaderContent && !fontPending,
                readerRenderGeneration:
                    html?.dataset?.mnbReaderRenderGeneration
                    ?? body?.dataset?.mnbReaderRenderGeneration
                    ?? null,
                reason,
                attempts: stateMachine.attempts
            };
        }
        function stopPolling() {
            if (stateMachine.stopped) { return; }
            stateMachine.stopped = true;
            try { observer?.disconnect?.(); } catch (_error) {}
            if (rafHandle.value) { cancelAnimationFrame(rafHandle.value); }
            if (timeoutHandle.value) { clearTimeout(timeoutHandle.value); }
        }
        let traceVisibleLayout = \(traceVisibleLayout);
        let isWebArticle = location.protocol === "https:" || location.protocol === "http:";
        let visibleLayoutProbeStarted = false;
        function beginVisibleLayoutProbe(generation) {
            if (!traceVisibleLayout || !isWebArticle || !generation || visibleLayoutProbeStarted) return;
            visibleLayoutProbeStarted = true;
            const deadline = bootstrapNow() + 12000;
            function sample() {
                const content = document.getElementById("reader-content");
                if (content) {
                    const bounds = content.getBoundingClientRect();
                    const visible = content.checkVisibility?.({ opacityProperty: true, visibilityProperty: true })
                        ?? (getComputedStyle(content).visibility === "visible"
                            && getComputedStyle(document.body).opacity !== "0");
                    if (visible && bounds.width > 0 && bounds.height > 0) {
                        handler.postMessage(currentState("profile.visible-layout"));
                        return;
                    }
                }
                if (bootstrapNow() < deadline) {
                    setTimeout(() => requestAnimationFrame(sample), 50);
                } else {
                    handler.postMessage(currentState("profile.visible-layout-timeout"));
                }
            }
            requestAnimationFrame(sample);
        }
        function postState(reason) {
            const state = currentState(reason);
            handler.postMessage(state);
            if (state.hasReaderRenderReady) {
                beginVisibleLayoutProbe(state.readerRenderGeneration);
                stopPolling();
                return true;
            }
            return false;
        }
        window.__manabiPostReaderDocStateEvent = function(reason) {
            return postState(reason || "event");
        };
        if (isEbookDocument) {
            // Renderer events can report readiness while a native-injected font
            // is still pending. Font completion clears only this root flag and
            // may have no later renderer event. Observe that small contract,
            // without polling or watching the EPUB document subtree.
            observer = new MutationObserver(() => { postState("font-state"); });
            if (document.documentElement) {
                observer.observe(document.documentElement, {
                    attributes: true,
                    attributeFilter: ["data-mnb-font-pending", "data-mnb-font-first-paint"]
                });
            }
            // A renderer can finish before this document-end script installs
            // its callback. Replay the explicit state without polling.
            postState("initial");
            return;
        }
        function scheduleNextTick() {
            if (stateMachine.stopped || stateMachine.attempts >= 80) { return; }
            stateMachine.attempts += 1;
            rafHandle.value = requestAnimationFrame(() => {
                timeoutHandle.value = setTimeout(() => {
                    if (!postState("poll")) { scheduleNextTick(); }
                }, 25);
            });
        }
        if (document.documentElement && observer) {
            observer.observe(document.documentElement, {
                childList: true,
                subtree: true,
                attributes: true,
                attributeFilter: [
                    "data-mnb-reader-render-ready",
                    "data-mnb-reader-render-generation",
                    "data-mnb-font-pending",
                    "data-mnb-font-first-paint"
                ]
            });
        }
        document.addEventListener("readystatechange", () => { postState("readystatechange"); });
        document.addEventListener("DOMContentLoaded", () => { postState("domcontentloaded"); });
        window.addEventListener("load", () => { postState("load"); });
        if (!postState("initial")) { scheduleNextTick(); }
    } catch (_error) {}
})();
"""
        userScript = WebViewUserScript(
            source: contents,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .page
        )
    }
}
