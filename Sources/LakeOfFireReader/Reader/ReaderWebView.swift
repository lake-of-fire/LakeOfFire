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
    /// Native requests must apply the Reader host policy to every redirect.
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
        // The owned blank stage replaces the physical renderer, but does not
        // select content or consume the final article's playback admission.
        if state.pageURL.absoluteString == "about:blank",
           readerMediaPlayerViewModel.isAutomaticPlaybackRefresh(
               contentKey: readerContent.validCachedContent?.compoundKey, navigator: navigator) {
            return
        }
        let navigationBinding = scriptCaller.currentJavaScriptBindingToken
        var loadedSelectionIsCurrent: (() -> Bool)?
        let isSyntheticReaderCommit = readerModeViewModel.expectsSyntheticReaderLoaderCommit(for: state.pageURL)
            || (urlChangeContext == nil
                && readerModeViewModel.isIssuedPreparedReaderDocument(for: state.pageURL, navigator: navigator))
        // Owned about:blank staging is physical, not the final article commit.
        let refreshCommitsCurrentArticle = state.pageURL.absoluteString != "about:blank"
            && readerContent.validCachedContent?.url.matchesReaderURL(state.pageURL) == true
        let isAutomaticPlaybackRefresh = !refreshCommitsCurrentArticle ? false
            : readerMediaPlayerViewModel.consumeAutomaticPlaybackRefresh(
                contentKey: readerContent.validCachedContent?.compoundKey, navigator: navigator)
        let startsNewPlaybackLoad = urlChangeContext == nil
            && !isSyntheticReaderCommit && !isAutomaticPlaybackRefresh
        if !isSyntheticReaderCommit {
            // A different committed document no longer owns an older render
            // overlay. The expected processed-HTML commit keeps it until its
            // render-ready message arrives.
            readerContent.isRenderingReaderHTML = false
        }
        do {
            try requireCurrentCommit()
            ReaderSnippetFinalDocumentDiagnostics.record("content-load-start", contentURL: state.pageURL)
            try await readerContent.load(url: state.pageURL, consuming: selectionIntent)
            if state.pageURL.isReaderURLLoaderURL {
                ReaderArticleRenderTrace.record("Reader Loader Selection Resolved", url: state.pageURL)
            }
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
            // Playback needs the live selected record before the awaited
            // history visit can refresh Realm or invalidate its wrapper.
            // Missing-row cleanup remains the reader mode model's concern.
            guard ownsLoadedSelection(),
                  readerContent.validCachedContent === content,
                  !content.isInvalidated else {
                throw CancellationError()
            }
            try await readerMediaPlayerViewModel.onNavigationCommitted(
                content: content,
                newState: state,
                startsNewDocument: startsNewPlaybackLoad
            )
            try requireCurrentCommit()
            guard ownsLoadedSelection(),
                  readerContent.validCachedContent === content,
                  !content.isInvalidated else {
                throw CancellationError()
            }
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
            try await readerMediaPlayerViewModel.onNavigationCommitted(
                content: currentContent,
                newState: state,
                // Playback already consumed this physical document commit
                // before reader-mode processing. This second pass refreshes
                // metadata for the same load and must not retire restored media.
                startsNewDocument: false
            )
            try Task.checkCancellation()
        } catch is CancellationError {
            ReaderArticleRenderTrace.record("Reader Commit Cancelled", url: state.pageURL)
            ReaderSnippetFinalDocumentDiagnostics.record("commit-cancelled", contentURL: state.pageURL)
            throw CancellationError()
        } catch {
            ReaderArticleRenderTrace.record("Reader Commit Failed", url: state.pageURL)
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
        if state.pageURL.isReaderURLLoaderURL {
            ReaderArticleRenderTrace.record("Reader Loader WebKit Commit", url: state.pageURL)
        } else {
            ReaderArticleRenderTrace.record("Reader WebKit Commit", url: state.pageURL)
        }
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
            ReaderArticleRenderTrace.record("Reader Loader Commit Rejected", url: state.pageURL)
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
        if preservesCommittedDocument {
            ReaderArticleRenderTrace.record("Reader WebKit Provisional Navigation Failed", url: state.pageURL)
        } else {
            ReaderArticleRenderTrace.record("Reader WebKit Navigation Failed", url: state.pageURL)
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
        // A physical replacement retires script work, but an owned internal
        // rendering/refresh still belongs to the same article playback session.
        let refreshKeepsCurrentArticle = (state.pageURL.absoluteString == "about:blank"
            || readerContent.validCachedContent?.url.matchesReaderURL(state.pageURL) == true)
            && readerMediaPlayerViewModel.isAutomaticPlaybackRefresh(
                contentKey: readerContent.validCachedContent?.compoundKey, navigator: navigator)
        let restoresInitialPlayback = reason == .navigationCommitted
            && !isExpectedReaderCommit
            && !refreshKeepsCurrentArticle
            && readerMediaPlayerViewModel.preserveInitialRestoreForFirstDocumentCommit(at: state.pageURL)
        if reason == .navigationCommitted, !isExpectedReaderCommit,
           !refreshKeepsCurrentArticle, !restoresInitialPlayback {
            readerMediaPlayerViewModel.invalidatePlaybackForDocumentLoad()
        }
        if !isExpectedReaderCommit {
            readerContent.isRenderingReaderHTML = false
            readerModeViewModel.cancelReaderModeLoad()
        }
        if reason == .webContentProcessTerminated {
            ReaderArticleRenderTrace.record("Reader WebKit Process Terminated", url: state.pageURL)
            onNavigationFailed?(state)
        }
        onDocumentContextInvalidated?(state, reason)
    }

    func onURLChanged(state: WebViewState) {
        // A prepared document announces its own navigation; classify before a
        // URL task can reserve a successor selection and retire its render.
        if readerModeViewModel.isPreparedReaderDocumentURLAnnouncement(
            for: state.pageURL, intent: state.urlTransitionIntent
        ) { return }
        // Capture at native receipt, not after semantic commit/finish deferral.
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

@MainActor
fileprivate final class ReaderWebViewStartupOwner: ObservableObject {
    let startupTargetURL: URL?
    let ebookURLSchemeHandler: EbookURLSchemeHandler
    let readerFileURLSchemeHandler: ReaderFileURLSchemeHandler
    let internalURLSchemeHandler: InternalURLSchemeHandler
    let webViewPrewarmer: WebViewPrewarmer?
    private let retainedStartupNavigationDelegate: AnyObject?

    init() {
        let claimed = ReaderStartupEBookWebViewBootstrap.shared.claimIfAvailable()
        self.startupTargetURL = claimed?.targetURL
        self.ebookURLSchemeHandler = claimed?.ebookURLSchemeHandler ?? EbookURLSchemeHandler()
        self.readerFileURLSchemeHandler = claimed?.readerFileURLSchemeHandler ?? ReaderFileURLSchemeHandler()
        self.internalURLSchemeHandler = claimed?.internalURLSchemeHandler ?? InternalURLSchemeHandler()
        self.retainedStartupNavigationDelegate = claimed?.retainedNavigationDelegate
#if os(iOS)
        let prewarmer = WebViewPrewarmer(
            warmUpCount: 1,
            keepAliveCount: 0,
            totalCountTarget: 1,
            skipsResetLoadOnImmediateCheckout: true,
            defaultResetURL: URL(string: "about:blank")
        )
        if let preloadedWebView = claimed?.webView {
            prewarmer.pool.seedPreloadedStartupWebView(preloadedWebView)
        }
        self.webViewPrewarmer = prewarmer
#else
        if let preloadedWebView = claimed?.webView {
            // Only construct a macOS pool when adopting a preloaded startup
            // WebView, with warmUpCount=0 so layout never spawns extra services.
            let prewarmer = WebViewPrewarmer(
                warmUpCount: 0,
                keepAliveCount: 0,
                totalCountTarget: 1,
                skipsResetLoadOnImmediateCheckout: true,
                defaultResetURL: URL(string: "about:blank")
            )
            prewarmer.pool.seedPreloadedStartupWebView(preloadedWebView)
            self.webViewPrewarmer = prewarmer
        } else {
            self.webViewPrewarmer = nil
        }
#endif
    }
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
    
    @StateObject private var startupOwner = ReaderWebViewStartupOwner()
    private var ebookURLSchemeHandler: EbookURLSchemeHandler { startupOwner.ebookURLSchemeHandler }
    @State private var defaultEBookPackageSessions = ReaderEBookServingSessionStore()
    @Environment(\.readerEBookPackageSessions) private var readerEBookPackageSessions
    @Environment(\.readerWebViewDataStore) private var readerWebViewDataStore
    private var readerFileURLSchemeHandler: ReaderFileURLSchemeHandler { startupOwner.readerFileURLSchemeHandler }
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

    private var ebookSchemeBindingState: String {
        [
            "handler=\(ObjectIdentifier(ebookURLSchemeHandler))",
            "dependencyRevision=\(readerModeViewModel.processingDependencyRevision)",
            readerModeViewModel.ebookProcessedTextCacheReader != nil ? "cacheReader=1" : "cacheReader=0",
            readerModeViewModel.ebookProcessedTextCacheWriter != nil ? "cacheWriter=1" : "cacheWriter=0",
            readerModeViewModel.ebookProcessingVariantProvider != nil ? "processingVariant=1" : "processingVariant=0",
            readerModeViewModel.ebookSectionPresentationProvider != nil ? "presentation=1" : "presentation=0",
            readerModeViewModel.processReadabilityContent != nil ? "readability=1" : "readability=0",
            readerModeViewModel.processHTMLDocument != nil ? "htmlDocument=1" : "htmlDocument=0",
            readerModeViewModel.processHTMLBytes != nil ? "htmlBytes=1" : "htmlBytes=0",
            readerModeViewModel.processHTML != nil ? "html=1" : "html=0",
            readerModeViewModel.sharedFontCSSBase64 == nil ? "fontCSS=0" : "fontCSS=1",
            readerModeViewModel.sharedFontCSSBase64Provider == nil ? "fontCSSProvider=0" : "fontCSSProvider=1",
            readerModeViewModel.sharedReaderFontAsset == nil ? "fontAsset=0" : "fontAsset=1",
        ]
        .joined(separator: " ")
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

    @MainActor
    private func configuredEBookURLSchemeHandler() -> EbookURLSchemeHandler {
        let handler = ebookURLSchemeHandler
        handler.packageSessions = readerEBookPackageSessions ?? defaultEBookPackageSessions
        if handler.readerFileManager == nil {
            handler.readerFileManager = readerModeViewModel.readerFileManager ?? .shared
        }
        bindEBookURLSchemeHandler(handler)
        return handler
    }

    @MainActor
    private func bindEBookURLSchemeHandler(_ ebookURLSchemeHandler: EbookURLSchemeHandler) {
        navigator.shouldLoadFallbackOnAttach = false
        navigator.attachFallbackDelayNanoseconds = 700_000_000
        ebookURLSchemeHandler.ebookProcessedTextCacheReader = readerModeViewModel.ebookProcessedTextCacheReader
        ebookURLSchemeHandler.ebookProcessedTextCacheWriter = readerModeViewModel.ebookProcessedTextCacheWriter
        ebookURLSchemeHandler.ebookForegroundSectionGate = readerModeViewModel.ebookForegroundSectionGate
        ebookURLSchemeHandler.ebookProcessingVariantProvider = readerModeViewModel.ebookProcessingVariantProvider
        ebookURLSchemeHandler.ebookSectionPresentationProvider = readerModeViewModel.ebookSectionPresentationProvider
        ebookURLSchemeHandler.ebookSectionContextProvider = readerModeViewModel.ebookSectionContextProvider
        ebookURLSchemeHandler.ebookResponseTrackingStatusDecorator = readerModeViewModel.ebookResponseTrackingStatusDecorator
        ebookURLSchemeHandler.ebookTextProcessor = ebookTextProcessor
        ebookURLSchemeHandler.processReadabilityContent = readerModeViewModel.processReadabilityContent
        ebookURLSchemeHandler.processHTMLDocument = readerModeViewModel.processHTMLDocument
        ebookURLSchemeHandler.processHTMLBytes = readerModeViewModel.processHTMLBytes
        ebookURLSchemeHandler.processHTML = readerModeViewModel.processHTML
        ebookURLSchemeHandler.sharedFontCSSBase64 = readerModeViewModel.sharedFontCSSBase64
        ebookURLSchemeHandler.sharedFontCSSBase64Provider = readerModeViewModel.sharedFontCSSBase64Provider
        readerModeViewModel.ebookInitialSectionPrewarmer = { [weak ebookURLSchemeHandler] loaderURL, packageSessionID, initialRestore in
            ebookURLSchemeHandler?.startInitialSectionPrewarm(
                loaderURL: loaderURL,
                packageSessionID: packageSessionID,
                initialRestore: initialRestore
            )
        }
        readerModeViewModel.ebookNativeBootstrapProvider = { [weak ebookURLSchemeHandler] loaderURL, packageSessionID, initialRestore in
            await ebookURLSchemeHandler?.nativeBootstrapPayload(
                loaderURL: loaderURL,
                packageSessionID: packageSessionID,
                initialRestore: initialRestore
            )
        }
    }

    
#if DEBUG
    private static var didLogFirstBody = false
#endif

    public var body: some View {
#if DEBUG
        let _ = {
            if !Self.didLogFirstBody,
               ProcessInfo.processInfo.environment["MANABI_COLD_TRACE"] == "1" {
                Self.didLogFirstBody = true
                let uptime = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
                NSLog("%@", "[COLD-PERF] t=\(uptime) readerWebView.firstBody")
            }
        }()
#endif
        let handler = makeHandler()
        let _ = callbackRelay.handler = handler
        let ebookURLSchemeHandler = configuredEBookURLSchemeHandler()
        let defaultDataStore = WKWebsiteDataStore.default()
        let websiteDataStore = readerWebViewDataStore ?? defaultDataStore
        let canUseStartupPool = websiteDataStore === defaultDataStore
        let effectiveScriptDomain: URL? = {
            if readerViewModel.state.pageURL.absoluteString != "about:blank" {
                return readerViewModel.state.pageURL
            }
            if readerContent.pageURL.absoluteString != "about:blank" {
                return readerContent.pageURL
            }
            return canUseStartupPool ? startupOwner.startupTargetURL : nil
        }()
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
            userScriptsProvider: { [weak readerViewModel] destination in
                let domain = destination?.absoluteString == "about:blank" ? nil : destination
                return readerViewModel?.scripts(for: domain ?? effectiveScriptDomain) ?? []
            },
            state: $readerViewModel.state,
            readerContentPageURLString: readerContent.pageURL.absoluteString,
            ebookURLSchemeHandler: ebookURLSchemeHandler,
            readerFileURLSchemeHandler: readerFileURLSchemeHandler,
            internalURLSchemeHandler: startupOwner.internalURLSchemeHandler,
            // The startup pool's preloaded WebView belongs to the default store.
            webViewPrewarmer: canUseStartupPool ? startupOwner.webViewPrewarmer : nil,
            sharedReaderFontAsset: readerModeViewModel.sharedReaderFontAsset,
            callbackRelay: callbackRelay,
            websiteDataStore: websiteDataStore
        )
        .onAppear {
            bindEBookURLSchemeHandler(ebookURLSchemeHandler)
        }
        .task(id: ebookSchemeBindingState) { @MainActor in
            bindEBookURLSchemeHandler(ebookURLSchemeHandler)
        }
        .readerFileManagerSetup { readerFileManager in
            readerFileURLSchemeHandler.readerFileManager = readerFileManager
            ebookURLSchemeHandler.readerFileManager = readerFileManager
        }
        .onDisappear {
            navigationTaskManager.cancelNavigationWork()
        }
        // WebKit fixes this store when it creates the native view.
        .id(ObjectIdentifier(websiteDataStore))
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
    let userScriptsProvider: @MainActor @Sendable (URL?) -> [WebViewUserScript]
    @Binding var state: WebViewState
    let readerContentPageURLString: String
    var ebookURLSchemeHandler: EbookURLSchemeHandler
    var readerFileURLSchemeHandler: ReaderFileURLSchemeHandler
    var internalURLSchemeHandler: InternalURLSchemeHandler
    var webViewPrewarmer: WebViewPrewarmer?
    let sharedReaderFontAsset: SharedReaderFontAsset?
    let callbackRelay: ReaderWebViewCallbackRelay
    let websiteDataStore: WKWebsiteDataStore

    @State private var containerCornerRadii: EBookSlideCornerRadii?
    
    @Environment(\.webViewNavigator) private var navigator: WebViewNavigator
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.readerNativeViewProvider) private var nativeViewProvider
    @Environment(\.readerNavigationActionContextHandler) private var readerNavigationActionContextHandler
    @Environment(\.readerNavigationActionHandler) private var readerNavigationActionHandler
#if os(iOS)
    @Environment(\.layoutDirection) private var layoutDirection
#endif

    private var canvasBackgroundColor: Color {
        readerThemeBackgroundColor(
            colorScheme: colorScheme,
            lightModeTheme: lightModeTheme,
            darkModeTheme: darkModeTheme
        )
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
        // Mount the scheme handlers with their font asset already configured.
        // A restored page can request its stylesheet as soon as WebKit attaches.
        let _ = internalURLSchemeHandler.sharedReaderFontAsset = sharedReaderFontAsset
        let _ = readerFileURLSchemeHandler.sharedReaderFontAsset = sharedReaderFontAsset
        let _ = ebookURLSchemeHandler.sharedReaderFontAsset = sharedReaderFontAsset
        let webViewPrewarmer: WebViewPrewarmer? = self.webViewPrewarmer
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
#if os(iOS)
        let nativeLookupHitTestingEnabled = state.pageURL.isEBookURL
#else
        let nativeLookupHitTestingEnabled = false
#endif
        WebView(
            config: WebViewConfig(
                dataDetectorsEnabled: false,
                isScrollEnabled: !state.pageURL.isEBookURL,
                isOpaque: !usesThemedCanvas,
                backgroundColor: canvasBackgroundColor,
                usesSampledPageTopColorForUnderPageBackground: true,
                usesConfiguredBackgroundForReaderDocuments: true,
                adjustsScrollViewContentInsetsForSafeArea: false,
                hidesTopScrollEdgeEffect: hidesTopScrollEdgeEffect,
                nativeLookupHitTestingEnabled: nativeLookupHitTestingEnabled,
                userScriptsProvider: userScriptsProvider,
                darkModeSetting: usesThemedCanvas ? readerAppearance : .system),
            navigator: navigator,
            state: $state,
            scriptCaller: scriptCaller,
            blockedHosts: blockedHosts,
            obscuredInsets: resolvedObscuredInsets,
            containerCornerRadii: containerCornerRadii,
            bounces: bounces,
            schemeHandlers: [
                (internalURLSchemeHandler, "internal"),
                (readerFileURLSchemeHandler, "reader-file"),
                (ebookURLSchemeHandler, "ebook"),
            ] + schemeHandlers,
            onNavigationCommitted: { state in
                callbackRelay.handler?.onNavigationCommitted(state: state)
            },
            onNavigationFinished: { state in
                callbackRelay.handler?.onNavigationFinished(state: state)
            },
            onNavigationFailedWithDisposition: { state, disposition in
                callbackRelay.handler?.onNavigationFailed(
                    state: state,
                    disposition: disposition
                )
            },
            onDocumentContextInvalidated: { state, reason in
                callbackRelay.handler?.onDocumentContextInvalidated(
                    state: state,
                    reason: reason
                )
            },
            onMainFrameDocument: nativeViewProvider?.navigationEvent,
            onURLChanged: { state in
                callbackRelay.handler?.onURLChanged(state: state)
            },
            onNavigationAction: { action in
                // Leave blocked requests to the coordinator so it settles the
                // loading and navigation owner before a native handler acts.
                guard ReaderNavigationInterception.allowsHandler(for: action.request.url) else { return nil }
                if let readerNavigationActionContextHandler,
                   let policy = await readerNavigationActionContextHandler(
                       ReaderNavigationActionContext(action: action, websiteDataStore: websiteDataStore)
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
            websiteDataStore: websiteDataStore,
            webViewPrewarmer: webViewPrewarmer
        )
        .background(usesThemedCanvas ? canvasBackgroundColor : .clear)
#if os(iOS)
        .modifier(ReaderSlideContainerCornerRadiiModifier(
            isRightToLeft: layoutDirection == .rightToLeft,
            cornerRadii: $containerCornerRadii
        ))
#endif
        .onAppear {
        }
        .onDisappear {
        }
    }
}

#if os(iOS)
private struct ReaderSlideContainerCornerRadiiModifier: ViewModifier {
    let isRightToLeft: Bool
    @Binding var cornerRadii: EBookSlideCornerRadii?

    func body(content: Content) -> some View {
        if #available(iOS 27.0, *) {
            let isRTL = isRightToLeft
            content.onGeometryChange(for: EBookSlideCornerRadii?.self) { proxy in
                guard let radii = proxy.concentricCornerRadii else { return nil }
                return EBookSlideCornerRadii(
                    topLeading: radii.topLeading,
                    topTrailing: radii.topTrailing,
                    bottomLeading: radii.bottomLeading,
                    bottomTrailing: radii.bottomTrailing,
                    isRightToLeft: isRTL
                )
            } action: { newValue in
                if cornerRadii != newValue {
                    cornerRadii = newValue
                }
            }
        } else {
            content
        }
    }
}
#endif
