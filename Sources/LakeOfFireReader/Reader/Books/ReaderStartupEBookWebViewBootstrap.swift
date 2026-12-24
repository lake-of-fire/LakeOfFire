import Foundation
import WebKit
import SwiftUIWebView
import LakeOfFireCore
import LakeOfFireFiles
import LakeOfFireContent
import LakeOfFireWeb

#if os(iOS)
import UIKit
#endif

/// Pre-creates and pre-navigates the primary reader `EnhancedWKWebView` at
/// `didFinishLaunching` when the persisted destination is an ebook, overlapping
/// WebKit WebContent startup and `ebook-viewer.bundle.js` boot with SwiftUI root
/// mounting. Claimed once by `ReaderWebView` and discarded if never claimed.
@MainActor
public final class ReaderStartupEBookWebViewBootstrap {
    public struct ClaimedBootstrap {
        public let targetURL: URL
        public let webView: EnhancedWKWebView
        public let ebookURLSchemeHandler: EbookURLSchemeHandler
        public let readerFileURLSchemeHandler: ReaderFileURLSchemeHandler
        public let internalURLSchemeHandler: InternalURLSchemeHandler
        public let retainedNavigationDelegate: AnyObject?
    }

    public static let shared = ReaderStartupEBookWebViewBootstrap()

    private final class StartupNavigationDelegate: NSObject, WKNavigationDelegate {
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            guard let enhanced = webView as? EnhancedWKWebView,
                  enhanced.recordStartupPreloadCommit(navigation) else { return }
#if DEBUG
            if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
                NSLog("%@", "[COLD-PERF] t=\(uptime) startupWebView.didCommit url=\(webView.url?.scheme ?? "nil")")
            }
#endif
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard let enhanced = webView as? EnhancedWKWebView,
                  enhanced.recordStartupPreloadFinish(navigation) else { return }
#if DEBUG
            if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
                NSLog("%@", "[COLD-PERF] t=\(uptime) startupWebView.didFinish url=\(webView.url?.scheme ?? "nil")")
            }
#endif
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard let enhanced = webView as? EnhancedWKWebView,
                  enhanced.recordStartupPreloadFailure(navigation) else { return }
#if DEBUG
            if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
                NSLog("%@", "[COLD-PERF] t=\(uptime) startupWebView.didFail err=\(error.localizedDescription)")
            }
#endif
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            guard let enhanced = webView as? EnhancedWKWebView,
                  enhanced.recordStartupPreloadFailure(navigation) else { return }
#if DEBUG
            if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
                NSLog("%@", "[COLD-PERF] t=\(uptime) startupWebView.didFailProvisional err=\(error.localizedDescription)")
            }
#endif
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            (webView as? EnhancedWKWebView)?.recordStartupPreloadFailure(nil)
        }
    }

    private var claimed: ClaimedBootstrap?
    private var navigationDelegate: StartupNavigationDelegate?
    private var isBootstrapWindowClosed = false

    private init() {}

    internal static func makeForTesting() -> ReaderStartupEBookWebViewBootstrap {
        ReaderStartupEBookWebViewBootstrap()
    }

    public var hasUnclaimedBootstrap: Bool {
        claimed != nil
    }

    public func prepareIfNeeded(
        targetURL: URL,
        userScripts: [WebViewUserScript],
        sharedReaderFontAsset: SharedReaderFontAsset?,
        readerFileManager: ReaderFileManager = .shared
    ) {
        guard !isBootstrapWindowClosed, claimed == nil, targetURL.isEBookURL else { return }

        let ebookHandler = EbookURLSchemeHandler()
        let readerFileHandler = ReaderFileURLSchemeHandler()
        let internalHandler = InternalURLSchemeHandler()
        ebookHandler.sharedReaderFontAsset = sharedReaderFontAsset
        ebookHandler.readerFileManager = readerFileManager
        readerFileHandler.sharedReaderFontAsset = sharedReaderFontAsset
        internalHandler.sharedReaderFontAsset = sharedReaderFontAsset

        let preferences = WKWebpagePreferences()
        preferences.allowsContentJavaScript = true

        let configuration = WKWebViewConfiguration()
        configuration.applicationNameForUserAgent = "Version/18.4 Safari/605.1.15"
        configuration.defaultWebpagePreferences = preferences
        configuration.websiteDataStore = WKWebsiteDataStore.default()
        configuration.processPool = webViewProcessPool
        configuration.mediaTypesRequiringUserActionForPlayback = [.all]
#if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        configuration.dataDetectorTypes = []
#endif
        configuration.setURLSchemeHandler(internalHandler, forURLScheme: "internal")
        configuration.setURLSchemeHandler(readerFileHandler, forURLScheme: "reader-file")
        configuration.setURLSchemeHandler(ebookHandler, forURLScheme: "ebook")

#if os(iOS)
        let initialFrame = UIScreen.main.bounds.isEmpty
            ? CGRect(x: 0, y: 0, width: 393, height: 852)
            : UIScreen.main.bounds
#else
        let initialFrame = CGRect(x: 0, y: 0, width: 1024, height: 768)
#endif
        let webView = EnhancedWKWebView(frame: initialFrame, configuration: configuration)
        WebView.installStartupUserScripts(userScripts, forDomain: targetURL, on: webView)
#if os(iOS)
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        WebViewPool.addToWarmShelf(webView, keepVisibleForPreload: true)
#endif

        let delegate = StartupNavigationDelegate()
        navigationDelegate = delegate
        webView.navigationDelegate = delegate
        guard let navigation = webView.load(URLRequest(url: targetURL)) else {
            navigationDelegate = nil
            webView.navigationDelegate = nil
#if os(iOS)
            WebViewPool.removeFromWarmShelf(webView)
#endif
            return
        }
        webView.beginStartupPreload(url: targetURL, navigation: navigation)

        claimed = ClaimedBootstrap(
            targetURL: targetURL,
            webView: webView,
            ebookURLSchemeHandler: ebookHandler,
            readerFileURLSchemeHandler: readerFileHandler,
            internalURLSchemeHandler: internalHandler,
            retainedNavigationDelegate: delegate
        )
#if DEBUG
        if ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
            let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
            NSLog("%@", "[COLD-PERF] t=\(uptime) startupWebView.loadIssued url=\(targetURL.scheme ?? "nil")")
        }
#endif
    }

    public func claimIfAvailable() -> ClaimedBootstrap? {
        isBootstrapWindowClosed = true
        guard let bootstrap = claimed else { return nil }
        claimed = nil
        navigationDelegate = nil
        return bootstrap
    }

    public func discardUnclaimedIfNeeded() {
        isBootstrapWindowClosed = true
        guard let bootstrap = claimed else { return }
        claimed = nil
        navigationDelegate = nil
        bootstrap.webView.clearStartupPreload()
        bootstrap.webView.navigationDelegate = nil
        bootstrap.webView.stopLoading()
#if os(iOS)
        WebViewPool.removeFromWarmShelf(bootstrap.webView)
#endif
    }
}
