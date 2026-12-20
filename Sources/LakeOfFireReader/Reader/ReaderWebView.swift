import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import RealmSwift
import LakeKit
import SwiftUIWebView
import WebKit
import SwiftSoup
import Combine
import RealmSwiftGaps
#if os(iOS)
import UIKit
#endif

fileprivate let blockedHosts = Set([
    "googleads.g.doubleclick.net", "tpc.googlesyndication.com", "pagead2.googlesyndication.com", "www.google-analytics.com", "www.googletagservices.com",
    "adclick.g.doublecklick.net", "media-match.com", "www.omaze.com", "omaze.com", "pubads.g.doubleclick.net", "googlehosted.l.googleusercontent.com",
    "pagead46.l.doubleclick.net", "pagead.l.doubleclick.net", "video-ad-stats.googlesyndication.com", "pagead-googlehosted.l.google.com",
    "partnerad.l.doubleclick.net", "adserver.adtechus.com", "na.gmtdmp.com", "anycast.pixel.adsafeprotected.com", "d361oi6ppvq2ym.cloudfront.net",
    "track.gawker.com", "domains.googlesyndication.com", "partner.googleadservices.com", "ads2.opensubtitles.org", "stats.wordpress.com", "botd.wordpress.com",
    "adservice.google.ca", "adservice.google.com", "adservice.google.jp",
])

public enum ReaderNavigationInterception {
    /// A native network transfer has already left WebKit. Check each next
    /// destination before URLSession follows it, even on a multi-hop redirect.
    public static func allowsRemoteRedirect(to url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return false }
        return allowsHandler(for: url)
    }

    static func allowsHandler(for url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return true }
        return !blockedHosts.contains(where: { host.contains($0) })
    }
}

struct ReaderWebViewObscuredInsetResolver {
    static func resolve(
        obscuredInsets: EdgeInsets?,
        additionalInsets: EdgeInsets,
        usesEBookChromeInsets: Bool,
        preservesLeadingSafeAreaInset: Bool
    ) -> EdgeInsets {
#if os(iOS)
        let sampledTop = additionalInsets.top > 0 || usesEBookChromeInsets
            ? 0
            : (obscuredInsets?.top ?? 0)
        let sampledBottom = obscuredInsets?.bottom ?? 0
        let sampledLeading = additionalInsets.leading > 0
            ? 0
            : (obscuredInsets?.leading ?? 0)
        let resolvedBottom = usesEBookChromeInsets
            ? max(sampledBottom, additionalInsets.bottom)
            : sampledBottom + additionalInsets.bottom
        let resolvedLeading = preservesLeadingSafeAreaInset
            ? max(0, sampledLeading + additionalInsets.leading)
            : 0
        return EdgeInsets(
            top: max(0, sampledTop + additionalInsets.top),
            leading: resolvedLeading,
            bottom: max(0, resolvedBottom),
            trailing: max(0, (obscuredInsets?.trailing ?? 0) + additionalInsets.trailing)
        )
#else
        EdgeInsets(
            top: max(0, additionalInsets.top),
            leading: preservesLeadingSafeAreaInset ? max(0, additionalInsets.leading) : 0,
            bottom: max(0, additionalInsets.bottom),
            trailing: max(0, additionalInsets.trailing)
        )
#endif
    }
}




// Lightweight callback adapter. ReaderWebView supplies one stable task manager
// so SwiftUI value-view rebuilds cannot create independent navigation owners.
@MainActor
final class ReaderWebViewHandler {
    var onNavigationCommitted: ((WebViewState) async throws -> Void)?
    var onNavigationFinished: ((WebViewState) -> Void)?
    var onNavigationFailed: ((WebViewState) -> Void)?
    var onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)?
    var onURLChanged: ((WebViewState) async throws -> Void)?
    
    var readerContent: ReaderContent
    var readerViewModel: ReaderViewModel
    var readerModeViewModel: ReaderModeViewModel
    var readerMediaPlayerViewModel: ReaderMediaPlayerViewModel
    var scriptCaller: WebViewScriptCaller
    let navigator: WebViewNavigator
    
    private let navigationTaskManager: NavigationTaskManager
    
    init(
        navigationTaskManager: NavigationTaskManager,
        onNavigationCommitted: ((WebViewState) async throws -> Void)? = nil,
        onNavigationFinished: ((WebViewState) -> Void)? = nil,
        onNavigationFailed: ((WebViewState) -> Void)? = nil,
        onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)? = nil,
        onURLChanged: ((WebViewState) async throws -> Void)? = nil,
        readerContent: ReaderContent,
        readerViewModel: ReaderViewModel,
        readerModeViewModel: ReaderModeViewModel,
        readerMediaPlayerViewModel: ReaderMediaPlayerViewModel,
        scriptCaller: WebViewScriptCaller,
        navigator: WebViewNavigator
    ) {
        self.navigationTaskManager = navigationTaskManager
        self.onNavigationCommitted = onNavigationCommitted
        self.onNavigationFinished = onNavigationFinished
        self.onNavigationFailed = onNavigationFailed
        self.onDocumentContextInvalidated = onDocumentContextInvalidated
        self.onURLChanged = onURLChanged
        self.readerContent = readerContent
        self.readerViewModel = readerViewModel
        self.readerModeViewModel = readerModeViewModel
        self.readerMediaPlayerViewModel = readerMediaPlayerViewModel
        self.scriptCaller = scriptCaller
        self.navigator = navigator
    }
    
    // Receipt-time document identity survives semantic deferral. The manager's
    // document generation discards provisional URL callbacks emitted by commits;
    // this token also prevents deferred URL work from adopting another binding.
    struct URLChangeContext: Sendable {
        let binding: WebViewScriptCaller.JavaScriptBindingToken?
    }

    private func requireCurrentURLChange(_ context: URLChangeContext) throws {
        try Task.checkCancellation()
        guard context.binding != nil || !scriptCaller.canEvaluateJavaScript,
              scriptCaller.currentJavaScriptBindingToken == context.binding else {
            throw CancellationError()
        }
    }

    func handleNavigationCommitted(state: WebViewState, selectionIntent: WebViewURLTransitionIntent? = nil,
                                   urlChangeContext: URLChangeContext? = nil,
                                   sourceNavigationProgressID: UUID? = nil) async throws {
//        debugPrint("Handle", state, self.readerViewModel.state, self.readerContent.pageURL)

        var progressSourceTransferred = false
        defer {
            if let sourceNavigationProgressID, !progressSourceTransferred {
                navigator.retireReaderModeProgressSource(sourceNavigationProgressID)
            }
        }
        let requireCurrentCommit = { @MainActor in
            try Task.checkCancellation()
            if let sourceNavigationProgressID,
               !self.navigator.canContinueReaderModeNavigation(from: sourceNavigationProgressID) {
                throw CancellationError()
            }
        }
        try requireCurrentCommit()
        if let urlChangeContext { try requireCurrentURLChange(urlChangeContext) }
        let navigationBinding = scriptCaller.currentJavaScriptBindingToken
        var loadedSelectionIsCurrent: (() -> Bool)?
        let isSyntheticCommit = readerModeViewModel.expectsSyntheticReaderLoaderCommit(for: state.pageURL)
            || (urlChangeContext == nil
                && readerModeViewModel.isIssuedPreparedReaderDocument(for: state.pageURL, navigator: navigator))
        let automaticRefresh = preservesPlaybackForRefresh(at: state.pageURL)
        if state.pageURL.absoluteString == "about:blank",
           automaticRefresh || readerMediaPlayerViewModel.ownsRestoreStagingPage(at: state.pageURL, navigator: navigator) {
            return
        }
        if !isSyntheticCommit {
            // A different committed document no longer owns an older render
            // overlay. The expected processed-HTML commit keeps it until its
            // render-ready message arrives.
            readerContent.isRenderingReaderHTML = false
        }
        do {
            try requireCurrentCommit()
            ReaderSnippetFinalDocumentDiagnostics.record("content-load-start", contentURL: state.pageURL)
            try await readerContent.load(url: state.pageURL, consuming: selectionIntent)
            ReaderSnippetFinalDocumentDiagnostics.record("content-load-returned", contentURL: state.pageURL)
            try requireCurrentCommit()
            guard readerContent.pageURL.matchesReaderURL(state.pageURL),
                  navigationBinding != nil || !scriptCaller.canEvaluateJavaScript,
                  scriptCaller.currentJavaScriptBindingToken == navigationBinding else {
                throw CancellationError()
            }
            guard let content = readerContent.validCachedContent else {
                readerModeViewModel.cancelReaderModeLoad(
                    for: state.pageURL,
                    readerContent: readerContent
                )
                return
            }
            guard content.url.matchesReaderURL(state.pageURL) else {
                throw CancellationError()
            }
            let selectionIsCurrent = readerContent.makeSelectionCommitFence(
                requiring: readerContent.currentSelectionID
            )
            let ownsLoadedSelection = { [self] in
                selectionIsCurrent()
                    && (navigationBinding != nil || !scriptCaller.canEvaluateJavaScript)
                    && scriptCaller.currentJavaScriptBindingToken == navigationBinding
                    && readerContent.pageURL.matchesReaderURL(state.pageURL)
                    // A removed current row still needs the mode model's
                    // missing-content cleanup. A new wrapper never inherits it.
                    && (readerContent.content == nil || readerContent.content === content)
            }
            loadedSelectionIsCurrent = ownsLoadedSelection
            // History writes can invalidate the selected wrapper. Read its media
            // metadata while this commit still owns the live record.
            guard ownsLoadedSelection(), readerContent.validCachedContent === content,
                  !content.isInvalidated else { throw CancellationError() }
            try await readerMediaPlayerViewModel.onNavigationCommitted(
                content: content, newState: state,
                startsNewDocument: urlChangeContext == nil && !isSyntheticCommit && !automaticRefresh
            )
            try requireCurrentCommit()
            guard ownsLoadedSelection(), readerContent.validCachedContent === content,
                  !content.isInvalidated else { throw CancellationError() }
            try await readerViewModel.onNavigationCommitted(
                content: content,
                newState: state
            )
            try requireCurrentCommit()
            guard ownsLoadedSelection() else { throw CancellationError() }
            if let urlChangeContext {
                try requireCurrentURLChange(urlChangeContext)
                try await readerModeViewModel.onSameDocumentURLChanged(
                    readerContent: readerContent, newState: state,
                    scriptCaller: scriptCaller, navigator: navigator
                )
            } else {
                try await readerModeViewModel.onNavigationCommitted(
                    readerContent: readerContent, newState: state,
                    scriptCaller: scriptCaller, navigator: navigator,
                    sourceNavigationProgressID: sourceNavigationProgressID,
                    onProgressSourceTransferred: { progressSourceTransferred = true }
                )
            }
            try Task.checkCancellation()
            guard ownsLoadedSelection(),
                  let currentContent = readerContent.validCachedContent,
                  currentContent === content,
                  currentContent.url.matchesReaderURL(state.pageURL) else {
                throw CancellationError()
            }
        } catch is CancellationError {
            ReaderSnippetFinalDocumentDiagnostics.record("commit-cancelled", contentURL: state.pageURL)
            throw CancellationError()
        } catch {
            ReaderSnippetFinalDocumentDiagnostics.record("commit-failed", contentURL: state.pageURL)
            // Replacement commits cancel the previous task. If an unrelated
            // operation failed at the same time, its cleanup must not release a
            // newer same-URL reader render.
            guard !Task.isCancelled,
                  navigationBinding != nil || !scriptCaller.canEvaluateJavaScript,
                  scriptCaller.currentJavaScriptBindingToken == navigationBinding,
                  readerContent.pageURL.matchesReaderURL(state.pageURL),
                  loadedSelectionIsCurrent?() != false else {
                throw CancellationError()
            }
            readerModeViewModel.cancelReaderModeLoad(
                for: state.pageURL,
                readerContent: readerContent
            )
            throw error
        }
    }

    func handleNavigationFinished(state: WebViewState) async {
        guard !Task.isCancelled,
              readerContent.pageURL.matchesReaderURL(state.pageURL) else { return }
        // Retain identity only; all property reads below use the valid accessor.
        let content = readerContent.content
        let selectionIsCurrent = readerContent.makeSelectionCommitFence(
            requiring: readerContent.currentSelectionID
        )
        let navigationBinding = scriptCaller.currentJavaScriptBindingToken
        let ownsFinishedSelection = { [weak readerContent = readerContent, weak scriptCaller = scriptCaller] in
            guard let readerContent, let scriptCaller else { return false }
            return selectionIsCurrent()
                && (navigationBinding != nil || !scriptCaller.canEvaluateJavaScript)
                && scriptCaller.currentJavaScriptBindingToken == navigationBinding
                && readerContent.pageURL.matchesReaderURL(state.pageURL)
                && readerContent.content === content
        }
        await readerModeViewModel.onNavigationFinished(
            newState: state,
            scriptCaller: scriptCaller,
            documentIsCurrent: ownsFinishedSelection
        )
        guard !Task.isCancelled, ownsFinishedSelection(),
              let currentContent = readerContent.validCachedContent,
              currentContent === content,
              currentContent.url.matchesReaderURL(state.pageURL) else {
            return
        }
        readerViewModel.onNavigationFinished(
            content: currentContent,
            newState: state,
            documentIsCurrent: ownsFinishedSelection
        )
    }

    func handleURLChanged(state: WebViewState, context: URLChangeContext? = nil) async throws {
        let context = context ?? URLChangeContext(binding: scriptCaller.currentJavaScriptBindingToken)
        try await handleNavigationCommitted(state: state, selectionIntent: state.urlTransitionIntent,
                                             urlChangeContext: context)
        try requireCurrentURLChange(context)
        await handleNavigationFinished(state: state)
        try requireCurrentURLChange(context)
    }

    func onNavigationCommitted(state: WebViewState) {
        // Snapshot the native loader owner before queuing any content lookup or
        // reader-view-model callback. A same-URL retry receives a new ID.
        let sourceNavigationProgressID = state.pageURL.isReaderURLLoaderURL
            ? navigator.captureReaderModeProgressSource(
                progressID: state.committedNavigationProgressID,
                forCommittedURL: state.pageURL
            )
            : nil
        if state.pageURL.isReaderURLLoaderURL,
           state.committedNavigationProgressID != nil,
           sourceNavigationProgressID == nil {
            return
        }
        readerModeViewModel.bindManagedFontsToPreparedReaderDocument(
            pageURL: state.pageURL, scriptCaller: scriptCaller, navigator: navigator
        )
        readerContent.withdrawSelectionIntent()
        navigationTaskManager.startOnNavigationCommitted {
            do {
                try await self.handleNavigationCommitted(
                    state: state,
                    sourceNavigationProgressID: sourceNavigationProgressID
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if !Task.isCancelled { self.readerContent.withdrawSelectionIntent() }
                throw error
            }
            try Task.checkCancellation()
            do {
                try await self.onNavigationCommitted?(state)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Public observers are not part of the internal document commit.
                print("Error during public onNavigationCommitted: \(error)")
            }
        }
    }

    func onNavigationFinished(state: WebViewState) {
        // The admitted finish belongs to this handler even if SwiftUI replaces
        // the callback relay while semantic commit work is suspended. The task
        // manager still fences cancellation and replacement document generations.
        navigationTaskManager.startOnNavigationFinished { @MainActor [self] in
            await self.handleNavigationFinished(state: state)
            guard !Task.isCancelled else { return }
            self.onNavigationFinished?(state)
        }
    }

    func onNavigationFailed(
        state: WebViewState,
        disposition: WebViewNavigationFailureDisposition
    ) {
        let preservesCommittedDocument = disposition == .preservedCommittedDocument
        if !preservesCommittedDocument {
            readerContent.withdrawSelectionIntent()
            // Settle the admitted failure before a later same-URL preparation
            // can begin. Deferred public observers do not own render cleanup.
            if readerContent.pageURL.matchesReaderURL(state.pageURL) {
                readerContent.isRenderingReaderHTML = false
            }
            readerModeViewModel.onNavigationFailed(newState: state)
        }
        navigationTaskManager.startOnNavigationFailed(
            preservingCommittedDocument: preservesCommittedDocument
        ) { @MainActor in
            self.onNavigationFailed?(state)
        }
    }

    private func preservesPlaybackForRefresh(at url: URL) -> Bool {
        guard let content = readerContent.validCachedContent,
              url.absoluteString == "about:blank" || content.url.matchesReaderURL(url) else { return false }
        return readerMediaPlayerViewModel.isAutomaticPlaybackRefresh(
            contentKey: content.compoundKey, navigator: navigator
        )
    }

    func onDocumentContextInvalidated(
        state: WebViewState,
        reason: WebViewDocumentContextInvalidationReason
    ) {
        // A committed replacement, process loss, or host detach invalidates all
        // asynchronous work that still belongs to the previous document.
        readerContent.withdrawSelectionIntent()
        navigationTaskManager.cancelNavigationWork()
        // HTML preparation has its own task. Retire it with the physical
        // document, except for the final processed-HTML commit it just issued.
        let isExpectedReaderCommit = reason == .navigationCommitted
            && (readerModeViewModel.expectsSyntheticReaderLoaderCommit(for: state.pageURL)
                || readerModeViewModel.isIssuedPreparedReaderDocument(for: state.pageURL, navigator: navigator))
        if reason == .navigationCommitted, !isExpectedReaderCommit,
           !preservesPlaybackForRefresh(at: state.pageURL),
           !readerMediaPlayerViewModel.ownsRestoreStagingPage(at: state.pageURL, navigator: navigator) {
            readerMediaPlayerViewModel.beginCommittedPlaybackLoad(at: state.pageURL, navigator: navigator)
        }
        if !isExpectedReaderCommit {
            readerContent.isRenderingReaderHTML = false
            readerModeViewModel.cancelReaderModeLoad()
        }
        if reason == .webContentProcessTerminated {
            onNavigationFailed?(state)
        }
        onDocumentContextInvalidated?(state, reason)
    }

    func onURLChanged(state: WebViewState) {
        // Classify the prepared document's URL publication before the task
        // manager reserves a successor selection or queues work behind finish.
        // By then semantic commit may already have consumed the expectation.
        if readerModeViewModel.isPreparedReaderDocumentURLAnnouncement(
            for: state.pageURL, intent: state.urlTransitionIntent
        ) {
            return
        }
        // Preserve the physical document captured at native URL receipt.
        let context = URLChangeContext(binding: scriptCaller.currentJavaScriptBindingToken)
        navigationTaskManager.startOnURLChanged(state: state, readerContent: readerContent) { @MainActor in
            try await self.handleURLChanged(state: state, context: context)
            do {
                try await self.onURLChanged?(state)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Public observers must not retroactively invalidate an internally
                // completed same-document mutation.
                print("Error during public onURLChanged: \(error)")
            }
        }
    }

}

// WebView owns its callback closures for longer than a single SwiftUI body
// evaluation. Keep the callback target stable while replacing the handler it
// forwards to whenever ReaderWebView receives newer environment objects.
@MainActor
fileprivate final class ReaderWebViewCallbackRelay: ObservableObject {
    var handler: ReaderWebViewHandler?
}

public struct ReaderWebView: View {
    var persistentWebViewID: String? = nil
    let obscuredInsets: EdgeInsets?
    var usesEBookChromeInsets = false
    var bounces = true
    var additionalTopSafeAreaInset: CGFloat?
    var additionalLeadingSafeAreaInset: CGFloat?
    var additionalBottomSafeAreaInset: CGFloat?
    var hidesTopScrollEdgeEffect = false
    let schemeHandlers: [(WKURLSchemeHandler, String)]
    let onNavigationCommitted: ((WebViewState) async throws -> Void)?
    let onNavigationFinished: ((WebViewState) -> Void)?
    let onNavigationFailed: ((WebViewState) -> Void)?
    let onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)?
    let onURLChanged: ((WebViewState) async throws -> Void)?
    let onScrollBottomStateChanged: (@MainActor (Bool) -> Void)?
    let shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)?
    @Binding var hideNavigationDueToScroll: Bool
    @Binding var textSelection: String?
    var buildMenu: BuildMenuType?
    let lightModeTheme: LightModeTheme
    let darkModeTheme: DarkModeTheme
    
    @EnvironmentObject private var readerFileManager: ReaderFileManager
    @Environment(\.readerWebViewDataStore) private var readerWebViewDataStore
    @State private var ebookURLSchemeHandler = EbookURLSchemeHandler()
    @State private var defaultEBookPackageSessions = ReaderEBookServingSessionStore()
    @Environment(\.readerEBookPackageSessions) private var readerEBookPackageSessions
    @State private var readerFileURLSchemeHandler = ReaderFileURLSchemeHandler()
    // SwiftUI can rebuild this value-type view while a navigation callback is
    // suspended. Keep one task owner across those rebuilds so a newer callback,
    // failure, process termination, or disappearance can cancel older work.
    @State private var navigationTaskManager = NavigationTaskManager()
    @StateObject private var callbackRelay = ReaderWebViewCallbackRelay()
    
    @EnvironmentObject internal var readerContent: ReaderContent
    @EnvironmentObject internal var scriptCaller: WebViewScriptCaller
    @EnvironmentObject internal var readerViewModel: ReaderViewModel
    @EnvironmentObject internal var readerModeViewModel: ReaderModeViewModel
    @EnvironmentObject internal var readerMediaPlayerViewModel: ReaderMediaPlayerViewModel
    @Environment(\.webViewNavigator) internal var navigator: WebViewNavigator

    @MainActor
    private func makeHandler() -> ReaderWebViewHandler {
        ReaderWebViewHandler(
            navigationTaskManager: navigationTaskManager,
            onNavigationCommitted: onNavigationCommitted,
            onNavigationFinished: onNavigationFinished,
            onNavigationFailed: onNavigationFailed,
            onDocumentContextInvalidated: onDocumentContextInvalidated,
            onURLChanged: onURLChanged,
            readerContent: readerContent,
            readerViewModel: readerViewModel,
            readerModeViewModel: readerModeViewModel,
            readerMediaPlayerViewModel: readerMediaPlayerViewModel,
            scriptCaller: scriptCaller,
            navigator: navigator
        )
    }

    public init(
        persistentWebViewID: String? = nil,
        obscuredInsets: EdgeInsets?,
        usesEBookChromeInsets: Bool = false,
        bounces: Bool = true,
        additionalTopSafeAreaInset: CGFloat? = nil,
        additionalLeadingSafeAreaInset: CGFloat? = nil,
        additionalBottomSafeAreaInset: CGFloat? = nil,
        hidesTopScrollEdgeEffect: Bool = false,
        schemeHandlers: [(WKURLSchemeHandler, String)] = [],
        onNavigationCommitted: ((WebViewState) async throws -> Void)? = nil,
        onNavigationFinished: ((WebViewState) -> Void)? = nil,
        onNavigationFailed: ((WebViewState) -> Void)? = nil,
        onDocumentContextInvalidated: (@MainActor (WebViewState, WebViewDocumentContextInvalidationReason) -> Void)? = nil,
        onURLChanged: ((WebViewState) async throws -> Void)? = nil,
        onScrollBottomStateChanged: (@MainActor (Bool) -> Void)? = nil,
        shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)? = nil,
        hideNavigationDueToScroll: Binding<Bool> = .constant(false),
        textSelection: Binding<String?>? = nil,
        buildMenu: BuildMenuType? = nil,
        lightModeTheme: LightModeTheme = .white,
        darkModeTheme: DarkModeTheme = .black
    ) {
        self.persistentWebViewID = persistentWebViewID
        self.obscuredInsets = obscuredInsets
        self.usesEBookChromeInsets = usesEBookChromeInsets
        self.bounces = bounces
        self.additionalTopSafeAreaInset = additionalTopSafeAreaInset
        self.additionalLeadingSafeAreaInset = additionalLeadingSafeAreaInset
        self.additionalBottomSafeAreaInset = additionalBottomSafeAreaInset
        self.hidesTopScrollEdgeEffect = hidesTopScrollEdgeEffect
        self.schemeHandlers = schemeHandlers
        self.onNavigationCommitted = onNavigationCommitted
        self.onNavigationFinished = onNavigationFinished
        self.onNavigationFailed = onNavigationFailed
        self.onDocumentContextInvalidated = onDocumentContextInvalidated
        self.onURLChanged = onURLChanged
        self.onScrollBottomStateChanged = onScrollBottomStateChanged
        self.shouldSuppressNativeDownwardNavigationHide = shouldSuppressNativeDownwardNavigationHide
        _hideNavigationDueToScroll = hideNavigationDueToScroll
        _textSelection = textSelection ?? .constant(nil)
        self.buildMenu = buildMenu
        self.lightModeTheme = lightModeTheme
        self.darkModeTheme = darkModeTheme
    }

    /// The first scheme request may arrive before SwiftUI starts view tasks.
    /// Install the environment's actual file manager and processing callbacks
    /// together before WebKit can request the viewer or its first chapter.
    @MainActor
    private func configuredEBookURLSchemeHandler() -> EbookURLSchemeHandler {
        let handler = ebookURLSchemeHandler
        handler.packageSessions = readerEBookPackageSessions ?? defaultEBookPackageSessions
        handler.readerFileManager = readerFileManager
        handler.ebookProcessedTextCacheReader = readerModeViewModel.ebookProcessedTextCacheReader
        handler.ebookProcessedTextCacheWriter = readerModeViewModel.ebookProcessedTextCacheWriter
        handler.ebookProcessingVariantProvider = readerModeViewModel.ebookProcessingVariantProvider
        handler.ebookSectionPresentationProvider = readerModeViewModel.ebookSectionPresentationProvider
        handler.ebookTextProcessor = ebookTextProcessor
        handler.processReadabilityContent = readerModeViewModel.processReadabilityContent
        handler.processHTMLDocument = readerModeViewModel.processHTMLDocument
        handler.processHTMLBytes = readerModeViewModel.processHTMLBytes
        handler.processHTML = readerModeViewModel.processHTML
        handler.sharedFontCSSBase64 = readerModeViewModel.sharedFontCSSBase64
        handler.sharedFontCSSBase64Provider = readerModeViewModel.sharedFontCSSBase64Provider
        handler.sharedReaderFontAsset = readerModeViewModel.sharedReaderFontAsset
        readerFileURLSchemeHandler.sharedReaderFontAsset = readerModeViewModel.sharedReaderFontAsset
        return handler
    }

    
    public var body: some View {
        let handler = makeHandler()
        let _ = callbackRelay.handler = handler
        let ebookURLSchemeHandler = configuredEBookURLSchemeHandler()
        let resolvedWebsiteDataStore = readerWebViewDataStore ?? WKWebsiteDataStore.default()
        ReaderWebViewInternal(
            persistentWebViewID: persistentWebViewID,
            obscuredInsets: obscuredInsets,
            usesEBookChromeInsets: usesEBookChromeInsets,
            bounces: bounces,
            additionalTopSafeAreaInset: additionalTopSafeAreaInset,
            additionalLeadingSafeAreaInset: additionalLeadingSafeAreaInset,
            additionalBottomSafeAreaInset: additionalBottomSafeAreaInset,
            hidesTopScrollEdgeEffect: hidesTopScrollEdgeEffect,
            schemeHandlers: schemeHandlers,
            hideNavigationDueToScroll: $hideNavigationDueToScroll,
            textSelection: $textSelection,
            onScrollBottomStateChanged: onScrollBottomStateChanged,
            shouldSuppressNativeDownwardNavigationHide: shouldSuppressNativeDownwardNavigationHide,
            buildMenu: buildMenu,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme,
            isPreparingReaderCanvas: readerModeViewModel.isReaderModeLoading,
            scriptCaller: scriptCaller,
            userScripts: readerViewModel.allScripts,
            state: $readerViewModel.state,
            readerContentPageURLString: readerContent.pageURL.absoluteString,
            ebookURLSchemeHandler: ebookURLSchemeHandler,
            readerFileURLSchemeHandler: readerFileURLSchemeHandler,
            sharedReaderFontAsset: readerModeViewModel.sharedReaderFontAsset,
            callbackRelay: callbackRelay,
            resolvedWebsiteDataStore: resolvedWebsiteDataStore
        )
        .task(id: ObjectIdentifier(navigator)) { @MainActor in
            navigator.shouldLoadFallbackOnAttach = false
            navigator.attachFallbackDelayNanoseconds = 700_000_000
        }
        .readerFileManagerSetup { readerFileManager in
            readerFileURLSchemeHandler.readerFileManager = readerFileManager
        }
        .onDisappear {
            navigationTaskManager.cancelNavigationWork()
        }
        // WKWebView binds its store at construction. Replace the host and
        // its prewarmer together so a callback cannot use a different store.
        .id(ObjectIdentifier(resolvedWebsiteDataStore))
    }
}

enum ReaderWebViewCanvasPolicy {
    static func usesThemedCanvas(pageURL: URL, isPreparingReaderCanvas: Bool, hasReaderRenderReady: Bool) -> Bool {
        isPreparingReaderCanvas
            || pageURL.absoluteString == "about:blank"
            || pageURL.isReaderURLLoaderURL
            || pageURL.isNativeReaderView
            || hasReaderRenderReady
    }
}

fileprivate struct ReaderWebViewInternal: View {
    var persistentWebViewID: String? = nil
    let obscuredInsets: EdgeInsets?
    var usesEBookChromeInsets = false
    var bounces = true
    var additionalTopSafeAreaInset: CGFloat?
    var additionalLeadingSafeAreaInset: CGFloat?
    var additionalBottomSafeAreaInset: CGFloat?
    var hidesTopScrollEdgeEffect = false
    let schemeHandlers: [(WKURLSchemeHandler, String)]
    @Binding var hideNavigationDueToScroll: Bool
    @Binding var textSelection: String?
    let onScrollBottomStateChanged: (@MainActor (Bool) -> Void)?
    let shouldSuppressNativeDownwardNavigationHide: (@MainActor @Sendable () -> Bool)?
    var buildMenu: BuildMenuType?
    let lightModeTheme: LightModeTheme
    let darkModeTheme: DarkModeTheme
    let isPreparingReaderCanvas: Bool
    var scriptCaller: WebViewScriptCaller
    var userScripts: [WebViewUserScript]
    @Binding var state: WebViewState
    let readerContentPageURLString: String
    var ebookURLSchemeHandler: EbookURLSchemeHandler
    var readerFileURLSchemeHandler: ReaderFileURLSchemeHandler
    let sharedReaderFontAsset: SharedReaderFontAsset?
    let callbackRelay: ReaderWebViewCallbackRelay
    let resolvedWebsiteDataStore: WKWebsiteDataStore

    @State private var internalURLSchemeHandler = InternalURLSchemeHandler()
    @State private var transcriptURLSchemeHandler = TranscriptURLSchemeHandler()
#if os(iOS)
    @StateObject private var webViewPrewarmer = WebViewPrewarmer(
        warmUpCount: 1,
        keepAliveCount: 0,
        defaultResetURL: URL(string: "about:blank")
    )
#endif
    
    @Environment(\.webViewNavigator) private var navigator: WebViewNavigator
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.readerWebViewConfigurationTransform) private var readerWebViewConfigurationTransform
    @Environment(\.readerNativeViewProvider) private var nativeViewProvider
    @Environment(\.readerNavigationActionContextHandler) private var readerNavigationActionContextHandler
    @Environment(\.readerNavigationActionHandler) private var readerNavigationActionHandler
    @Environment(\.readerWebViewMessageHandlersTransform) private var readerWebViewMessageHandlersTransform
    @Environment(\.webViewMessageHandlers) private var webViewMessageHandlers

    private var readerThemeBackgroundColor: Color {
        switch colorScheme {
        case .dark:
            switch darkModeTheme {
            case .black:
                return .black
            case .gray:
                return Color(red: Double(0x31) / 255, green: Double(0x32) / 255, blue: Double(0x34) / 255)
            }
        default:
            switch lightModeTheme {
            case .white:
                return .white
            case .beige:
                return Color(red: Double(0xf7) / 255, green: Double(0xf0) / 255, blue: Double(0xd8) / 255)
            }
        }
    }
    
    private func totalObscuredInsets(additionalInsets: EdgeInsets = .init(top: 0, leading: 0, bottom: 0, trailing: 0)) -> EdgeInsets {
        let preservesLeadingSafeAreaInset: Bool
#if os(iOS)
        preservesLeadingSafeAreaInset = UIDevice.current.userInterfaceIdiom == .phone
#else
        preservesLeadingSafeAreaInset = true
#endif
        return ReaderWebViewObscuredInsetResolver.resolve(
            obscuredInsets: obscuredInsets,
            additionalInsets: additionalInsets,
            usesEBookChromeInsets: usesEBookChromeInsets,
            preservesLeadingSafeAreaInset: preservesLeadingSafeAreaInset
        )
    }
    
    public var body: some View {
#if os(iOS)
        let webViewPrewarmer: WebViewPrewarmer? = self.webViewPrewarmer
#else
        // A local macOS pool cannot warm before NSView construction. Loading its
        // spare views here launches WebKit services synchronously during layout.
        let webViewPrewarmer: WebViewPrewarmer? = nil
#endif
        let resolvedObscuredInsets = totalObscuredInsets(
            additionalInsets: EdgeInsets(
                top: max(0, additionalTopSafeAreaInset ?? 0),
                leading: max(0, additionalLeadingSafeAreaInset ?? 0),
                bottom: max(0, additionalBottomSafeAreaInset ?? 0),
                trailing: 0
            )
        )
        let usesThemedCanvas = ReaderWebViewCanvasPolicy.usesThemedCanvas(
            pageURL: state.pageURL,
            isPreparingReaderCanvas: isPreparingReaderCanvas,
            hasReaderRenderReady: state.hasReaderRenderReady
        )
        let readerAppearance: DarkModeSetting = colorScheme == .dark ? .darkModeOverride : .alwaysLightMode
        WebView(
            config: readerWebViewConfigurationTransform(WebViewConfig(
                dataDetectorsEnabled: false,
                isOpaque: !usesThemedCanvas,
                backgroundColor: readerThemeBackgroundColor,
                usesSampledPageTopColorForUnderPageBackground: true,
                usesConfiguredBackgroundForReaderDocuments: true,
                adjustsScrollViewContentInsetsForSafeArea: false,
                hidesTopScrollEdgeEffect: hidesTopScrollEdgeEffect,
                nativeLookupHitTestingEnabled: state.pageURL.isEBookURL,
                userScripts: userScripts,
                darkModeSetting: usesThemedCanvas ? readerAppearance : .system)),
            navigator: navigator,
            state: $state,
            scriptCaller: scriptCaller,
            blockedHosts: blockedHosts,
            obscuredInsets: resolvedObscuredInsets,
            bounces: bounces,
            schemeHandlers: [
                (internalURLSchemeHandler, "internal"),
                (transcriptURLSchemeHandler, TranscriptReaderProtocol.urlScheme),
                (readerFileURLSchemeHandler, "reader-file"),
                (ebookURLSchemeHandler, "ebook"),
            ] + schemeHandlers,
            onNavigationCommitted: { state in
                nativeViewProvider?.navigationEvent(
                    .committed(state.pageURL, httpStatus: state.mainFrameHTTPStatusCode), resolvedWebsiteDataStore
                )
                callbackRelay.handler?.onNavigationCommitted(state: state)
            },
            onNavigationFinished: { state in
                callbackRelay.handler?.onNavigationFinished(state: state)
            },
            onNavigationFailedWithDisposition: { state, disposition in
                nativeViewProvider?.navigationEvent(
                    .failed(preservingDocument: disposition == .preservedCommittedDocument), resolvedWebsiteDataStore
                )
                callbackRelay.handler?.onNavigationFailed(
                    state: state,
                    disposition: disposition
                )
            },
            onDocumentContextInvalidated: { state, reason in
                if reason != .navigationCommitted {
                    nativeViewProvider?.navigationEvent(.invalidated, resolvedWebsiteDataStore)
                }
                callbackRelay.handler?.onDocumentContextInvalidated(
                    state: state,
                    reason: reason
                )
            },
            onURLChanged: { state in
                callbackRelay.handler?.onURLChanged(state: state)
            },
            onNavigationAction: { action in
                // A native handler (such as PDF OCR) can start a download before
                // WebKit applies its block list. Leave blocked requests to the
                // coordinator so it also settles loading and loader ownership.
                guard ReaderNavigationInterception.allowsHandler(for: action.request.url) else { return nil }
                if let readerNavigationActionContextHandler,
                   let policy = await readerNavigationActionContextHandler(
                       ReaderNavigationActionContext(action: action, websiteDataStore: resolvedWebsiteDataStore)
                   ) {
                    return policy
                }
                return await readerNavigationActionHandler?(action)
            },
            onScrollBottomStateChanged: onScrollBottomStateChanged,
            shouldSuppressNativeDownwardNavigationHide: shouldSuppressNativeDownwardNavigationHide,
            buildMenu: { builder in
                buildMenu?(builder)
            },
            hideNavigationDueToScroll: $hideNavigationDueToScroll,
            textSelection: $textSelection,
            websiteDataStore: resolvedWebsiteDataStore,
            webViewPrewarmer: webViewPrewarmer
        )
        .background(usesThemedCanvas ? readerThemeBackgroundColor : .clear)
        .environment(\.webViewMessageHandlers, readerWebViewMessageHandlersTransform(webViewMessageHandlers, scriptCaller))
        .task(id: sharedReaderFontAsset) { @MainActor in
            internalURLSchemeHandler.sharedReaderFontAsset = sharedReaderFontAsset
        }
    }
}
