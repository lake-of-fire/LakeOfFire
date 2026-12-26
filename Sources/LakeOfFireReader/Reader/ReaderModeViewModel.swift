import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import SwiftUIWebView
import SwiftSoup
import SwiftReadability
import CryptoKit
import RealmSwift
import Combine
import RealmSwiftGaps
import LakeKit
import WebKit
import SwiftUtilities
import Perception
import BigSyncKit
import os.signpost


public typealias ReaderModeFrameContentReplacement = @MainActor (
    String, [String: any Sendable]
) async throws -> Bool

@MainActor
@Perceptible
public final class ReaderModeLoadingState {
    public struct Snapshot: Equatable {
        public var isReaderModeLoading: Bool
        public var lastRenderedURL: URL?
        public var expectedSyntheticReaderLoaderURL: URL?
        public var pendingReaderModeURL: URL?

        public static let empty = Snapshot(
            isReaderModeLoading: false,
            lastRenderedURL: nil,
            expectedSyntheticReaderLoaderURL: nil,
            pendingReaderModeURL: nil
        )

        public var hasRenderedReadabilityContent: Bool {
            lastRenderedURL != nil
        }
    }

    public internal(set) var snapshot: Snapshot = .empty

    public init() {}

    public var isReaderModeLoading: Bool { snapshot.isReaderModeLoading }
    public var lastRenderedURL: URL? { snapshot.lastRenderedURL }
    public var expectedSyntheticReaderLoaderURL: URL? { snapshot.expectedSyntheticReaderLoaderURL }
    public var pendingReaderModeURL: URL? { snapshot.pendingReaderModeURL }
    public var hasRenderedReadabilityContent: Bool { snapshot.hasRenderedReadabilityContent }

    func set(
        isReaderModeLoading: Bool,
        lastRenderedURL: URL?,
        expectedSyntheticReaderLoaderURL: URL?,
        pendingReaderModeURL: URL?
    ) {
        snapshot = Snapshot(
            isReaderModeLoading: isReaderModeLoading,
            lastRenderedURL: lastRenderedURL,
            expectedSyntheticReaderLoaderURL: expectedSyntheticReaderLoaderURL,
            pendingReaderModeURL: pendingReaderModeURL
        )
    }
}

func readerModeRenderGenerationIsCurrent(
    activeGeneration: UUID?,
    expectedGeneration: UUID,
    taskIsCancelled: Bool
) -> Bool {
    !taskIsCancelled && activeGeneration == expectedGeneration
}

func readerModeReadyGenerationIsCurrent(
    activeGeneration: UUID?,
    completedGeneration: UUID?,
    reportedGeneration: UUID?
) -> Bool {
    if let activeGeneration {
        return reportedGeneration == activeGeneration
    }
    if let completedGeneration {
        return reportedGeneration == completedGeneration
    }
    return reportedGeneration == nil
}

/// The account that initiated one foreground render, captured before suspension.
/// Core consumes this same value through admission retries and native publication.
@_spi(ReaderProcessing)
public struct ReaderModeProcessingAccount: Sendable {
    public let access: AccountSessionAccess
    public let snapshot: AccountSessionSnapshot

    public init(access: AccountSessionAccess) {
        self.access = access
        snapshot = access.snapshot
    }

    public var isCurrent: Bool {
        snapshot.identity != .transitioning && access.snapshot == snapshot
    }
}

@_spi(ReaderProcessing)
public enum ReaderModeProcessingAccountContext {
    @TaskLocal public static var account: ReaderModeProcessingAccount?
}

@MainActor
public class ReaderModeViewModel: ObservableObject {
    public var readerFileManager: ReaderFileManager?
    // Narrow asynchronous collaborators let native tests suspend the actual
    // routing/render caller while retaining real managed content rows.
    internal var readerLocalHTMLLoader: (@MainActor (any ReaderContentProtocol) async throws -> String?)?
    internal var readerPublicationDateLoader: (@MainActor (URL) async -> String?)?
    internal var swiftReadabilityProcessor: (@MainActor (String, URL, String?, Int) async -> String?)?
#if DEBUG
    internal var readerDocumentDispatchedForTesting: (@MainActor () async -> Void)?
    internal var readerModePropagationTaskScheduledForTesting: (@MainActor (Task<Void, Never>) -> Void)?
#endif

    internal func waitForReaderModeRender(for url: URL) async {
        let task = activeRendersByURL[canonicalRenderKey(url)]?.task
        await task?.value
    }

    // Tests retain the exact predecessor before replacement removes its slot.
    // Waiting through the URL registry afterward could observe a successor or nil.
    internal func readerModeRenderTaskForTesting(for url: URL) -> Task<Void, Never>? {
        activeRendersByURL[canonicalRenderKey(url)]?.task
    }
    var isBatchingProcessingDependencyChanges = false
    internal var processingDependencyRevision: UInt64 = 0
    func processingDependencyWillChange() {
        guard !isBatchingProcessingDependencyChanges else { return }
        processingDependencyRevision &+= 1
        objectWillChange.send()
    }

    /// Publishes one observable-object change for a logically atomic dependency
    /// installation. ReaderWebView uses that publication to bind the complete
    /// configuration to its URL-scheme handler instead of rebinding once per closure.
    public func performBatchProcessingDependencyUpdate(_ update: () -> Void) {
        guard !isBatchingProcessingDependencyChanges else {
            update()
            return
        }
        isBatchingProcessingDependencyChanges = true
        defer { isBatchingProcessingDependencyChanges = false }
        processingDependencyRevision &+= 1
        objectWillChange.send()
        update()
    }

    public var ebookProcessedTextCacheReader: EbookProcessedTextCacheReader? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookProcessedTextCacheWriter: EbookProcessedTextCacheWriter? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookForegroundSectionGate: EbookForegroundSectionGate? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookProcessingVariantProvider: EbookProcessingVariantProvider? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookSectionPresentationProvider: EbookSectionPresentationProvider? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookSectionContextProvider: EbookSectionContextProvider? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var ebookResponseTrackingStatusDecorator: EbookResponseTrackingStatusDecorator? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var nativeEbookSectionPrewarmer: ((URL, String, Bool) async throws -> EBookNativeSectionPrewarmResult)? = nil {
        willSet { processingDependencyWillChange() }
    }
    /// Speculatively starts processing the restored initial EPUB section right
    /// after `restore` finishes (overlapping `loadViewerScript` + JS boot) via
    /// `EbookURLSchemeHandler`'s shared `EBookSectionProcessingDeduper`.
    @MainActor
    public var ebookInitialSectionPrewarmer: ((URL, String, ReaderContentEbookInitialRestore?) -> Task<Void, Never>?)? = nil
    /// Supplies inlined EPUB entries and small XML/initial-section bootstrap texts
    /// directly to `window.loadEBook(...)` to skip initial `/entries` and `/entry` round-trips.
    @MainActor
    public var ebookNativeBootstrapProvider: ((URL, String, ReaderContentEbookInitialRestore?) async -> [String: any Sendable]?)? = nil
    /// Non-blocking host hook invoked as soon as a reader content URL is about
    /// to load or enter local Swift readability extraction so dictionary/MeCab/
    /// EPUB prewarming overlaps WebKit and Readability work.
    @MainActor
    public var onWillLoadReaderContentURL: ((URL) -> Void)? = nil
    public var processReadabilityContent: ((String, URL, URL?, Bool, Bool, String?, ((SwiftSoup.Document) async -> SwiftSoup.Document)) async throws -> SwiftSoup.Document)? = nil {
        willSet { processingDependencyWillChange() }
    }
    /// Re-admits native segment authority when a persisted snippet already has
    /// canonical markup. A failed admission causes the caller to regenerate
    /// semantic content through its current readability processor.
    public var republishReaderModeRuntimeAuthority: ((SwiftSoup.Document, URL, URL?) async -> Bool)? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var processHTMLDocument: EbookHTMLDocumentProcessor? = nil {
        willSet { processingDependencyWillChange() }
    }
    /// The host's causal account boundary, retained by active and completed renders.
    /// Hosts without account state may leave this unset.
    public var readerAccountSessionAccess: AccountSessionAccess? {
        willSet {
            if newValue?.boundaryID != readerAccountSessionAccess?.boundaryID {
                clearPreparationFailure()
                // Replacing the host Session retires work even when both
                // snapshots happen to have the same user and generation.
                for render in activeRendersByURL.values { render.task.cancel() }
            }
        }
    }

    public var processHTMLBytes: (([UInt8], Bool) async -> [UInt8])? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var processHTML: ((String, Bool) async -> String)? = nil {
        willSet { processingDependencyWillChange() }
    }
    public var navigator: WebViewNavigator?
    public var defaultFontSize: Double?
    /// In-memory presentation state supplied by the app's settings owner.
    public var readerFontFamilyName = "YuKyokasho"
    /// Host-owned availability revision, read at injection rather than at view construction.
    public var readerFontAvailabilityRevisionProvider: @MainActor () -> UInt64 = { 0 }
    @Published public var sharedFontCSSBase64: String?
    @Published public var sharedFontCSSBase64Provider: (() async -> String?)?
    @Published public var sharedReaderFontAsset: SharedReaderFontAsset?
    public var readerModeLoadCompletionHandler: ((URL) -> Void)?
    /// Native handoff for replacing a child document in place. The original
    /// caller binding, exact target and processed native fingerprint survive
    /// processing. The returned dispatcher runs after the final render gates;
    /// missing preparation or a false replacement withdraws the render.
    /// Nil keeps the default page-world replacement behavior.
    public var readerModeWillReplaceFrameContent: (@MainActor (
        WebViewScriptCaller, WebViewScriptCaller.JavaScriptBindingToken,
        WKFrameInfo, URL, URL, String
    ) async -> ReaderModeFrameContentReplacement?)?
    
    @Published public var isReaderMode = false
    public struct PreparationFailure: Identifiable, Equatable {
        public let id: UUID
        public let message: String
    }

    @Published public internal(set) var preparationFailure: PreparationFailure?
    var preparationFailureIsCurrent: (@MainActor () -> Bool)?
    var preparationRetry: (@MainActor () -> Void)?
    var preparationFailureRevision: UInt64 = 0

    /// Presentation and action share the original selection/account fence.
    public func currentPreparationFailure() -> PreparationFailure? {
        guard preparationFailureIsCurrent?() == true else { return nil }
        return preparationFailure
    }

    public func retryPreparation(failureID: UUID) {
        guard preparationFailure?.id == failureID,
              preparationFailureIsCurrent?() == true,
              let retry = preparationRetry else { return }
        clearPreparationFailure()
        retry()
    }

    func clearPreparationFailure() {
        preparationFailureRevision &+= 1
        preparationFailure = nil
        preparationFailureIsCurrent = nil
        preparationRetry = nil
    }

    func failPreparation(
        for url: URL, generation: UUID, readerContent: ReaderContent,
        scriptCaller: WebViewScriptCaller
    ) {
        guard let render = activeRendersByURL[canonicalRenderKey(url)],
              render.generation == generation, !render.task.isCancelled, !Task.isCancelled,
              render.preparationFailureRevision == preparationFailureRevision,
              render.originatingContentIsCurrent() else { return }
        // A same-content full-page host handoff can still present this failure.
        // A successor load has advanced the revision and owns its own cleanup.
        let originatingContentIsCurrent = render.originatingContentIsCurrent
        let failedBinding = scriptCaller.currentJavaScriptBindingToken
        ReaderArticleRenderTrace.record("Reader Render Failed", url: url, generation: generation)
        cancelReaderModeLoad(for: url, readerContent: readerContent)
        let failureRevision = preparationFailureRevision
        navigator?.forceClearLoadingIndicators(reason: "readerMode.preparationFailed", pageURL: url)
        guard preparationFailureRevision == failureRevision,
              originatingContentIsCurrent(),
              scriptCaller.currentJavaScriptBindingToken == failedBinding else { return }
        preparationFailureIsCurrent = { [weak scriptCaller] in
            guard let scriptCaller else { return false }
            return originatingContentIsCurrent()
                && scriptCaller.currentJavaScriptBindingToken == failedBinding
        }
        preparationRetry = { [weak self, weak readerContent, weak scriptCaller] in
            guard let self, let readerContent, let scriptCaller else { return }
            self.showReaderView(readerContent: readerContent, scriptCaller: scriptCaller)
        }
        preparationFailure = PreparationFailure(
            id: UUID(),
            message: "Reader preparation failed. Check your connection and available storage, then try again."
        )
    }

    public let loadingState = ReaderModeLoadingState()
    @Published public var isReaderModeLoading = false {
        didSet { updateLoadingStateSnapshot() }
    }
    @Published public internal(set) var lastRenderedURL: URL? {
        didSet { updateLoadingStateSnapshot() }
    }
    @Published public internal(set) var expectedSyntheticReaderLoaderURL: URL? {
        didSet { updateLoadingStateSnapshot() }
    }
    struct SyntheticReaderLoaderExpectation {
        let receipt: UUID
        let url: URL?
    }
    var syntheticReaderLoaderExpectation = SyntheticReaderLoaderExpectation(receipt: UUID(), url: nil)
    var isPublishingSyntheticReaderLoaderExpectation = false
    var authoritativeSyntheticReaderLoaderURL: URL? { syntheticReaderLoaderExpectation.url }
    @Published public internal(set) var pendingReaderModeURL: URL? {
        didSet { updateLoadingStateSnapshot() }
    }
    @Published var readabilityContent: String? = nil
    @Published var readabilityContainerSelector: String? = nil
    @Published var readabilityContainerFrameInfo: WKFrameInfo? = nil
    @Published var readabilityFrames = Set<WKFrameInfo>()

    public var hasRenderedReadabilityContent: Bool { lastRenderedURL != nil }

    func updateLoadingStateSnapshot() {
        loadingState.set(
            isReaderModeLoading: isReaderModeLoading,
            lastRenderedURL: lastRenderedURL,
            expectedSyntheticReaderLoaderURL: authoritativeSyntheticReaderLoaderURL,
            pendingReaderModeURL: pendingReaderModeURL
        )
    }

    public func shouldIgnoreHideNavigationDueToScrollForNativeWebChrome(
        pageURL: URL,
        contentURL: URL?
    ) -> Bool {
        false
    }

    public func effectiveHideNavigationDueToScrollForNativeWebChrome(
        _ hidden: Bool,
        pageURL: URL,
        contentURL: URL?
    ) -> Bool {
        shouldIgnoreHideNavigationDueToScrollForNativeWebChrome(pageURL: pageURL, contentURL: contentURL)
            ? false
            : hidden
    }
    
//    @Published var contentRules: String? = nil

    @AppStorage("lightModeTheme") var lightModeTheme: LightModeTheme = .white
    @AppStorage("darkModeTheme") var darkModeTheme: DarkModeTheme = .black
    var lastFallbackLoaderURL: URL?
    struct CompletedRenderOwner {
        let key: String
        let generation: UUID
        let accountSession: AccountSessionSnapshot?
        let accountBoundaryID: AccountSessionBoundaryID?
        let sourceNavigationProgressID: UUID?
        var contentIsCurrent: (@MainActor () -> Bool)? = nil
    }

    struct ActiveRender {
        let task: Task<Void, Never>
        let generation: UUID
        let originatingContentIsCurrent: @MainActor () -> Bool
        let documentBindingIsCurrent: @MainActor () -> Bool
        weak var scriptCaller: WebViewScriptCaller?
        let documentBindingToken: WebViewScriptCaller.JavaScriptBindingToken?
        var preparationFailureRevision: UInt64
        var hasDispatchedHTML = false
        let accountSession: AccountSessionSnapshot?
        let accountBoundaryID: AccountSessionBoundaryID?
        let sourceNavigationProgressID: UUID?
    }

    var activeRendersByURL: [String: ActiveRender] = [:]
    var completedRenderOwner: CompletedRenderOwner?

    private struct ReaderDocumentReadinessID: Equatable {
        let generation: UUID
        let binding: WebViewScriptCaller.JavaScriptBindingToken?
    }
    private var readerModeLoadRevision = UUID()
    private var publishingReaderDocumentReadiness: ReaderDocumentReadinessID?
    private var settledReaderDocumentReadiness: ReaderDocumentReadinessID?

//    private var contentRulesForReadabilityLoading = """
//    [\(["image", "style-sheet", "font", "media", "popup", "svg-document", "websocket", "other"].map {
//        """
//        {
//             "trigger": {
//                 "url-filter": ".*",
//                 "resource-type": ["\($0)"]
//             },
//             "action": {
//                 "type": "block"
//             }
//         }
//        """
//    } .joined(separator: ", "))
//    ]
//    """
    
    internal func readerModeLoading(_ isLoading: Bool) {
        if isLoading && !isReaderModeLoading {
            isReaderModeLoading = true
            if !isReaderMode {
                lastRenderedURL = nil
            }
        } else if !isLoading && isReaderModeLoading {
            isReaderModeLoading = false
        }
    }

    @MainActor
    public func beginReaderModeLoad(for url: URL, suppressSpinner: Bool = false) {
        readerModeLoadRevision = UUID()
        clearPreparationFailure()
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let pendingMatches = pendingReaderModeURL.map { pendingKeysMatch($0, canonicalURL) } ?? false
        if !pendingMatches {
            expectedSyntheticReaderNavigation = nil
            if let expectedSyntheticReaderLoaderURL = authoritativeSyntheticReaderLoaderURL,
               !urlsMatchWithoutHashForHotfix(expectedSyntheticReaderLoaderURL, canonicalURL) {
                publishSyntheticReaderLoaderExpectation(for: nil)
            }
            updatePendingReaderModeURL(canonicalURL)
            lastFallbackLoaderURL = nil
        }
        if let rendered = lastRenderedURL, !pendingKeysMatch(rendered, canonicalURL) {
            lastRenderedURL = nil
        }
        if !suppressSpinner {
            readerModeLoading(true)
        }
    }

    @MainActor
    public func cancelReaderModeLoad(for url: URL? = nil) {
        if let url, let pendingReaderModeURL, !pendingKeysMatch(pendingReaderModeURL, url) {
            return
        }
        readerModeLoadRevision = UUID()
        clearPreparationFailure()
        expectedSyntheticReaderNavigation = nil
        let completedURL = pendingReaderModeURL ?? url ?? lastRenderedURL
        if let url {
            cancelActiveRender(for: url)
        } else {
            cancelOtherActiveRenders(except: nil)
        }
        updatePendingReaderModeURL(nil)
        publishSyntheticReaderLoaderExpectation(for: nil)
        lastRenderedURL = nil
        if let completedURL, let completed = completedRenderOwner,
           completed.key == canonicalRenderKey(completedURL) {
            completedRenderOwner = nil
            if let sourceID = completed.sourceNavigationProgressID {
                navigator?.retireReaderModeProgressSource(sourceID)
            }
        }
        readerModeLoading(false)
    }

    /// Cancels only the render still owned by `url` and releases its content
    /// overlay. A stale callback cannot clear a newer page because both the
    /// content URL and the pending reader-mode URL are checked.
    @MainActor
    func cancelReaderModeLoad(
        for url: URL,
        readerContent: ReaderContent
    ) {
        if readerContent.pageURL.matchesReaderURL(url) {
            readerContent.isRenderingReaderHTML = false
        }
        cancelReaderModeLoad(for: url)
    }

    @MainActor
    public func markReaderModeLoadComplete(for url: URL) {
        let revision = readerModeLoadRevision
        completeReaderModeLoad(for: url) { self.readerModeLoadRevision == revision }
    }

    private func completeReaderModeLoad(for url: URL, ownsCompletion: () -> Bool) {
        guard ownsCompletion(), renderAccountIsCurrent(for: url) else { return }
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let matchesPending = pendingKeysMatch(pendingReaderModeURL, canonicalURL)
        let matchesLastRendered = pendingKeysMatch(lastRenderedURL, canonicalURL)
        let matchesExpected = authoritativeSyntheticReaderLoaderURL.map {
            urlsMatchWithoutHashForHotfix($0, canonicalURL)
        } ?? false
        guard matchesPending || matchesLastRendered || matchesExpected else {
            return
        }
        let renderKey = canonicalRenderKey(canonicalURL)
        let completed = completedRenderOwner
        let sourceID = activeRendersByURL[renderKey]?.sourceNavigationProgressID
            ?? (completed?.key == renderKey ? completed?.sourceNavigationProgressID : nil)
        defer {
            if let sourceID, ownsCompletion(), !isReaderModeLoadPending(for: canonicalURL) {
                navigator?.completeReaderModeProgressSource(sourceID)
            }
        }
        if pendingReaderModeURL != nil, (readabilityContent?.utf8.count ?? 0) == 0,
           handleEmptyReadabilityCompletion(url: canonicalURL, ownsCompletion: ownsCompletion) {
            return
        }
        updatePendingReaderModeURL(nil)
        guard ownsCompletion() else { return }
        _ = publishSyntheticReaderLoaderExpectation(for: nil)
        guard ownsCompletion() else { return }
        expectedSyntheticReaderNavigation = nil
        readerModeLoading(false)
        guard ownsCompletion() else { return }
        if let activeRender = activeRendersByURL[renderKey],
           completedRenderOwner?.generation != activeRender.generation {
            completedRenderOwner = CompletedRenderOwner(
                key: renderKey,
                generation: activeRender.generation,
                accountSession: activeRender.accountSession,
                accountBoundaryID: activeRender.accountBoundaryID,
                sourceNavigationProgressID: activeRender.sourceNavigationProgressID,
                contentIsCurrent: activeRender.originatingContentIsCurrent
            )
        }
        lastRenderedURL = canonicalURL
        if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
    }

    @MainActor
    public func isReaderModeLoadPending(for url: URL) -> Bool {
        pendingKeysMatch(pendingReaderModeURL, url)
    }

    @MainActor
    public func clearReadabilityCache(for url: URL) {
        readerModeLoadRevision = UUID()
        clearPreparationFailure()
        expectedSyntheticReaderNavigation = nil
        let canonicalURL = url.canonicalReaderContentURLForHotfix()
        let matchesLastRendered = pendingKeysMatch(lastRenderedURL, canonicalURL)
        let matchesPending = pendingKeysMatch(pendingReaderModeURL, canonicalURL)
        let isHandling = isReaderModeHandlingURL(canonicalURL)
        let shouldClear = matchesLastRendered || matchesPending || isHandling || readabilityContent != nil
        guard shouldClear else { return }
        cancelActiveRender(for: canonicalURL)
        readabilityContent = nil
        readabilityContainerSelector = nil
        readabilityContainerFrameInfo = nil
        publishSyntheticReaderLoaderExpectation(for: nil)
        if matchesLastRendered {
            lastRenderedURL = nil
            if let completed = completedRenderOwner, completed.key == canonicalRenderKey(canonicalURL) {
                completedRenderOwner = nil
                if let sourceID = completed.sourceNavigationProgressID {
                    navigator?.retireReaderModeProgressSource(sourceID)
                }
            }
        }
        if matchesPending {
            updatePendingReaderModeURL(nil)
        }
    }

    @MainActor
    @discardableResult
    public func handleRenderedReaderDocumentReady(
        pageURL: URL,
        hasReaderContent: Bool,
        renderGeneration: UUID? = nil,
        navigator committedNavigator: WebViewNavigator? = nil,
        binding: WebViewScriptCaller.JavaScriptBindingToken? = nil,
        ownsDocument: @MainActor () -> Bool = { true }
    ) -> Bool {
        let canonicalURL = pageURL.canonicalReaderContentURLForHotfix()
        let renderKey = canonicalRenderKey(canonicalURL)
        let admittedNavigator = committedNavigator ?? navigator
        let revision = readerModeLoadRevision
        let intent = admittedNavigator?.navigationIntent
        func ownsReadiness() -> Bool {
            ownsDocument() && readerModeLoadRevision == revision
                && admittedNavigator?.navigationIntent == intent
                && isCurrentOrCompletedRenderReady(for: canonicalURL, reportedGeneration: renderGeneration)
        }
        guard hasReaderContent, !pageURL.isReaderURLLoaderURL else { return false }

        let pendingMatches = pendingKeysMatch(pendingReaderModeURL, canonicalURL)
        let expectedMatches = authoritativeSyntheticReaderLoaderURL.map { urlsMatchWithoutHashForHotfix($0, pageURL) } ?? false
        let completedMatches = urlMatchesLastRendered(canonicalURL)
            || (completedRenderOwner?.key == renderKey && completedRenderOwner?.generation == renderGeneration)
        guard pendingMatches || expectedMatches || completedMatches, ownsReadiness() else { return false }
        let readiness = renderGeneration.map { ReaderDocumentReadinessID(generation: $0, binding: binding) }
        if let readiness {
            // Reattached WebViews can replay the same generated HTML with a
            // fresh document binding. That document still needs a ready signal.
            guard publishingReaderDocumentReadiness != readiness,
                  settledReaderDocumentReadiness != readiness else { return false }
            publishingReaderDocumentReadiness = readiness
        }
        defer {
            if let readiness, publishingReaderDocumentReadiness == readiness {
                publishingReaderDocumentReadiness = nil
            }
        }

        admittedNavigator?.forceClearLoadingIndicators(
            reason: "readerMode.syntheticLoad.renderReady",
            pageURL: canonicalURL
        )

        guard ownsReadiness() else { return false }
        // A new binding needs document readiness, but replaying the same
        // render must not complete the logical load or clear another app load.
        let renderAlreadySettled = readiness.map {
            settledReaderDocumentReadiness?.generation == $0.generation
        } ?? false
        if !renderAlreadySettled {
            if expectedMatches {
                publishSyntheticReaderLoaderExpectation(for: nil)
            }
            guard ownsReadiness() else { return false }
            if pendingMatches || expectedMatches {
                ReaderArticleRenderTrace.record("Reader Document Ready", url: canonicalURL, generation: renderGeneration)
            }
            completeReaderModeLoad(for: canonicalURL, ownsCompletion: ownsReadiness)
        }
        guard ownsReadiness() else { return false }
        if let readiness {
            settledReaderDocumentReadiness = readiness
        }
        return true
    }

    private func handleEmptyReadabilityCompletion(url: URL, ownsCompletion: () -> Bool) -> Bool {
        let canonicalURL = url.canonicalReaderContentURLForHotfix()

        if urlMatchesLastRendered(canonicalURL) {
            updatePendingReaderModeURL(nil)
            guard ownsCompletion() else { return true }
            readerModeLoading(false)
            if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
            return true
        }

        if canonicalURL.isSnippetURL {
            updatePendingReaderModeURL(nil)
            guard ownsCompletion() else { return true }
            publishSyntheticReaderLoaderExpectation(for: nil)
            guard ownsCompletion() else { return true }
            lastFallbackLoaderURL = canonicalURL
            readerModeLoading(false)
            if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
            return true
        }

        if authoritativeSyntheticReaderLoaderURL != nil {
            return true
        }

        updatePendingReaderModeURL(nil)
        guard ownsCompletion() else { return true }
        lastFallbackLoaderURL = canonicalURL
        readerModeLoading(false)
        if ownsCompletion() { readerModeLoadCompletionHandler?(canonicalURL) }
        return true
    }

    func isReaderModeHandlingURL(_ url: URL) -> Bool {
        if let pendingReaderModeURL, pendingKeysMatch(pendingReaderModeURL, url) {
            return true
        }
        if let lastRenderedURL, pendingKeysMatch(lastRenderedURL, url) {
            return true
        }
        if hasActiveRender(for: url) {
            return true
        }
        return false
    }

    func resolveSharedReaderFontCSSBase64() async -> String? {
        if let sharedFontCSSBase64, !sharedFontCSSBase64.isEmpty {
            return sharedFontCSSBase64
        }
        if let sharedFontCSSBase64Provider {
            let base64 = await sharedFontCSSBase64Provider()
            guard let base64, !base64.isEmpty else {
                return nil
            }
            return base64
        }
        return nil
    }

    func shouldUseDeferredSharedReaderFontGate(for pageURL: URL) async -> Bool {
        if sharedReaderFontUsesLocalScheme(for: pageURL) {
            return true
        }
        return false
    }

    func shouldGateManagedReaderFontFirstPaint(for pageURL: URL) -> Bool {
        guard ["http", "https"].contains(pageURL.scheme?.lowercased() ?? ""),
              let asset = sharedReaderFontAsset, asset.enablesRuntimeResourceDelivery,
              asset.supportsFamily(readerFontFamilyName),
              asset.systemFontNames[readerFontFamilyName] != nil else { return false }
        return sharedFontCSSBase64Provider != nil || sharedFontCSSBase64?.isEmpty == false
    }

    func evaluateReaderDocumentJavaScript(
        _ js: String,
        arguments: [String: any Sendable]? = nil,
        duplicateInMultiTargetFrames: Bool = false,
        scriptCaller: WebViewScriptCaller,
        requiring bindingToken: WebViewScriptCaller.JavaScriptBindingToken?
    ) async throws -> Any? {
        if let bindingToken {
            return try await scriptCaller.evaluateJavaScript(
                js,
                arguments: arguments,
                duplicateInMultiTargetFrames: duplicateInMultiTargetFrames,
                requiring: bindingToken
            )
        }
        guard !scriptCaller.canEvaluateJavaScript else {
            throw CancellationError()
        }
        return try await scriptCaller.evaluateJavaScript(
            js,
            arguments: arguments,
            duplicateInMultiTargetFrames: duplicateInMultiTargetFrames
        )
    }

    func ownsReaderDocumentBinding(
        _ bindingToken: WebViewScriptCaller.JavaScriptBindingToken?,
        scriptCaller: WebViewScriptCaller
    ) -> Bool {
        guard let bindingToken else {
            // An unmounted caller has no successor document to protect. A
            // mounted caller that cannot provide exact document identity must
            // fail closed instead of allowing resumed work to adopt it.
            return !scriptCaller.canEvaluateJavaScript
        }
        return scriptCaller.currentJavaScriptBindingToken == bindingToken
    }

    /// Publish the blob font dependency before initial progress without making
    /// optional provider delivery a prerequisite for tracking or readable UI.
    public func beginSharedFontInjection(
        scriptCaller: WebViewScriptCaller,
        pageURL: URL,
        requiring bindingToken: WebViewScriptCaller.JavaScriptBindingToken? = nil
    ) async {
        guard !sharedReaderFontUsesLocalScheme(for: pageURL), !pageURL.isReaderURLLoaderURL else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                var resumed = false
                let prepared = {
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume()
                }
                await self.injectSharedFontIfNeeded(
                    scriptCaller: scriptCaller, pageURL: pageURL, requiring: bindingToken,
                    sourcePrepared: prepared)
                prepared()
            }
        }
    }

    var managedFontDocumentBinding: WebViewScriptCaller.JavaScriptBindingToken?

    /// Capture the mounted document before semantic commit work can suspend.
    /// Render readiness may already have dismissed the Reader loader by then.
    func bindManagedFontsToPreparedReaderDocument(
        pageURL: URL, scriptCaller: WebViewScriptCaller, navigator: WebViewNavigator
    ) {
        managedFontDocumentBinding = isIssuedPreparedReaderDocument(for: pageURL, navigator: navigator)
            ? scriptCaller.currentJavaScriptBindingToken : nil
    }

    /// The OS may finish installing a managed font after the reader first paints.
    public func refreshManagedFontsInSyntheticReaderDocument(
        scriptCaller: WebViewScriptCaller, pageURL: URL,
        requiring expectedBinding: WebViewScriptCaller.JavaScriptBindingToken? = nil
    ) async {
        guard !Task.isCancelled, let binding = expectedBinding ?? scriptCaller.currentJavaScriptBindingToken,
              binding == scriptCaller.currentJavaScriptBindingToken,
              binding == managedFontDocumentBinding else { return }
        await beginSharedFontInjection(scriptCaller: scriptCaller, pageURL: pageURL, requiring: binding)
    }

    func injectSharedFontIfNeeded(
        scriptCaller: WebViewScriptCaller,
        pageURL: URL,
        requiring bindingToken: WebViewScriptCaller.JavaScriptBindingToken? = nil,
        sourcePrepared: (@MainActor () -> Void)? = nil
    ) async {
        let bindingToken = bindingToken ?? scriptCaller.currentJavaScriptBindingToken
        let accountSession = readerAccountSessionAccess?.snapshot
        let accountBoundaryID = readerAccountSessionAccess?.boundaryID
        let accountIsCurrent = { @MainActor in
            self.readerAccountSessionAccess?.snapshot == accountSession
                && self.readerAccountSessionAccess?.boundaryID == accountBoundaryID
                && self.renderAccountIsCurrent(for: pageURL)
        }
        guard accountIsCurrent(), pageURL.absoluteString != "about:blank" else {
            return
        }
        let fontValues = readerFontCSSValues(horizontalFamily: readerFontFamilyName)
        let fontFaceFamilies = Dictionary(uniqueKeysWithValues: (sharedReaderFontAsset?.supportedFamilyNames ?? []).map { family in
            (family, sharedReaderFontAsset?.cssFontFaceFamilyName(for: family) ?? family)
        })
        if let stylesheetURLTemplate = sharedReaderFontStylesheetURLTemplate(for: pageURL) {
            let js = """
            (function() {
                const revision = String(typeof fontRevision !== 'undefined' ? fontRevision : '0');
                const rootAtInstallation = document.documentElement;
                if (!rootAtInstallation) return;
                const currentRevision = String(globalThis.manabiReaderFontAvailabilityRevision || '0');
                if (BigInt(revision) < BigInt(currentRevision)) return;
                const previousInstallation = globalThis.manabiReaderFontStyleInstallation;
                const installation = {};
                const installStylesheet = \(sharedReaderFontStylesheetInstallerJavaScript);
                globalThis.manabiReaderFontAvailabilityRevision = revision;
                globalThis.manabiReaderFontStyleInstallation = installation;
                const ownsInstallation = () => document.documentElement === rootAtInstallation
                    && globalThis.manabiReaderFontStyleInstallation === installation;
                const postLog = (_message) => {};
                const setFontPendingState = (pending) => {
                    const root = document.documentElement;
                    if (!ownsInstallation() || !root) return;
                    if (pending) {
                        // Once readable, this document keeps its text visible during font refreshes.
                        if (root.dataset.mnbFontReady === '1') return;
                        root.dataset.mnbFontPending = '1';
                        root.dataset.mnbFontReady = '0';
                    } else {
                        delete root.dataset.mnbFontPending;
                        root.dataset.mnbFontReady = '1';
                    }
                    postLog('pending=' + (pending ? '1' : '0')
                        + ' mode=local-scheme'
                        + ' href=' + window.location.href
                        + ' fontsStatus=' + (document.fonts?.status || 'nil'));
                };
                const resolveInitialStylesheetURL = (desiredFamily) => {
                    const family = desiredFamily || 'YuKyokasho';
                    return stylesheetURLTemplate.replace('__MANABI_FONT_FAMILY__', encodeURIComponent(family))
                        + '&revision=' + encodeURIComponent(revision);
                };
                const ensureReaderFontStyle = (desiredFamily) => {
                    const root = document.documentElement;
                    if (!ownsInstallation() || !root) return null;
                    const family = desiredFamily
                        || root?.dataset?.mnbHorizontalFontFamily
                        || globalThis.manabiHorizontalFontFamilyName
                        || 'YuKyokasho';
                    const stylesheetURL = resolveInitialStylesheetURL(family);
                    let style = document.getElementById('mnb-custom-fonts-inline');
                    if (!style) {
                        style = document.createElement('link');
                        style.id = 'mnb-custom-fonts-inline';
                        style.rel = 'stylesheet';
                        (document.head || document.documentElement).appendChild(style);
                    }
                    installStylesheet(installation, previousInstallation, style, stylesheetURL);
                    style.dataset.mnbFontRevision = revision;
                    style.dataset.mnbInjectedFontFamily = family;
                    style.dataset.mnbFontSource = 'local-scheme';
                    root.dataset.mnbInjectedFontFamily = family;
                    root.dataset.mnbFontInjected = '1';
                    style.onload = () => postLog('stylesheetLoaded mode=local-scheme family=' + family + ' href=' + window.location.href);
                    style.onerror = () => {
                        postLog('stylesheetError mode=local-scheme family=' + family + ' href=' + window.location.href);
                        setFontPendingState(false);
                    };
                    postLog('stylesheetPrepared mode=local-scheme family=' + family + ' href=' + window.location.href);
                    return style;
                };
                globalThis.manabiReaderFontInjectionMode = 'local-scheme';
                globalThis.manabiEnsureReaderFontStyle = ensureReaderFontStyle;
                let gateTimeout = null;
                const scheduleGateTimeout = () => new Promise((resolve) => {
                    if (gateTimeout) clearTimeout(gateTimeout);
                    gateTimeout = setTimeout(() => {
                        postLog('timeoutClear mode=local-scheme href=' + window.location.href);
                        // Readable UI fallback is not stylesheet settlement.
                        // Recall and late font activation still await load/error.
                        setFontPendingState(false);
                        resolve();
                    }, 4000);
                });
                const waitForFontReady = async (desiredFamily) => {
                    while (ownsInstallation()) {
                        const sheet = installation.stylesheet;
                        if (sheet) {
                            const state = await sheet.ready;
                            if (!ownsInstallation() || state === 'cancelled') return;
                            if (installation.stylesheet !== sheet) continue;
                        }
                        const fontSet = document.fonts;
                        if (!fontSet) return;
                        if (desiredFamily && typeof fontSet.load === 'function') {
                            const faceFamily = fontFaceFamilies[desiredFamily] || desiredFamily;
                            try { await fontSet.load("1em '" + faceFamily + "'", '日本語'); } catch (_) {}
                        }
                        if (!ownsInstallation()) return;
                        const ready = fontSet.ready;
                        try { await ready; } catch (_) {}
                        if (!ownsInstallation()) return;
                        if (installation.stylesheet !== sheet || document.fonts?.ready !== ready) continue;
                        return;
                    }
                };
                return (async () => {
                    const root = document.documentElement;
                    const horizontalFamily =
                        typeof horizontalFontFamily !== 'undefined'
                        ? horizontalFontFamily
                        : arguments?.horizontalFontFamily;
                    const verticalFamily =
                        typeof verticalFontFamily !== 'undefined'
                        ? verticalFontFamily
                        : arguments?.verticalFontFamily;
                    if (horizontalFamily) {
                        globalThis.manabiHorizontalFontFamilyName = horizontalFamily;
                        root.dataset.mnbHorizontalFontFamily = horizontalFamily;
                    }
                    if (verticalFamily) {
                        globalThis.manabiVerticalFontFamilyName = verticalFamily;
                        root.dataset.mnbVerticalFontFamily = verticalFamily;
                    }
                    const writingDirection =
                        document.body?.dataset?.mnbWritingDirection
                        || root.dataset.mnbWritingDirection
                        || null;
                    const desiredFamily =
                        writingDirection === 'vertical'
                        ? (root.dataset.mnbVerticalFontFamily || verticalFamily)
                        : (root.dataset.mnbHorizontalFontFamily
                        || globalThis.manabiHorizontalFontFamilyName
                        || 'YuKyokasho');
                    setFontPendingState(true);
                    const gateDeadline = scheduleGateTimeout();
                    ensureReaderFontStyle(desiredFamily);
                    try { globalThis.manabiForwardReaderFontToEbookDocuments?.('readerMode-local-scheme-inject'); } catch (_) {}
                    try { window.parent?.manabiForwardReaderFontToEbookDocuments?.('readerMode-local-scheme-inject-child'); } catch (_) {}
                    if (typeof window.manabiApplyDirectionalInjectedFont === 'function') {
                        window.manabiApplyDirectionalInjectedFont();
                    }
                    const resolvedFamily =
                        document.documentElement?.dataset?.mnbInjectedFontFamily
                        || desiredFamily
                        || null;
                    await Promise.race([waitForFontReady(resolvedFamily), gateDeadline]);
                    if (gateTimeout) {
                        clearTimeout(gateTimeout);
                        gateTimeout = null;
                    }
                    if (!ownsInstallation()) return;
                    postLog('fontsReady mode=local-scheme family=' + (resolvedFamily || 'nil') + ' href=' + window.location.href);
                    setFontPendingState(false);
                })().catch((e) => {
                    if (gateTimeout) {
                        clearTimeout(gateTimeout);
                        gateTimeout = null;
                    }
                    postLog('error mode=local-scheme href=' + window.location.href + ' error=' + String(e));
                    setFontPendingState(false);
                });
            })();
            """
            guard accountIsCurrent() else { return }
            _ = try? await evaluateReaderDocumentJavaScript(
                js,
                arguments: [
                    "stylesheetURLTemplate": stylesheetURLTemplate,
                    "fontRevision": String(readerFontAvailabilityRevisionProvider()),
                    "horizontalFontFamily": fontValues.horizontalFamily,
                    "verticalFontFamily": fontValues.verticalFamily,
                    "fontFaceFamilies": fontFaceFamilies,
                ],
                duplicateInMultiTargetFrames: true,
                scriptCaller: scriptCaller,
                requiring: bindingToken
            )
            return
        }

        guard !pageURL.isReaderURLLoaderURL else {
            return
        }
        let managedAsset = bindingToken != nil && bindingToken == managedFontDocumentBinding
            && ["http", "https"].contains(pageURL.scheme?.lowercased() ?? "")
            ? sharedReaderFontAsset.flatMap { $0.enablesRuntimeResourceDelivery ? $0 : nil } : nil
        let duplicateInMultiTargetFrames = managedAsset == nil
        let fontRevision = String(readerFontAvailabilityRevisionProvider())
        let sourceID = UUID().uuidString
        guard accountIsCurrent(), !Task.isCancelled else { return }
        let prepareSource = "(\(sharedReaderFontSourcePreparationJavaScript))(sourceID, fontRevision)"
        let preparationScript = managedAsset == nil ? "return \(prepareSource);" : """
            if (!\(prepareSource)) return null;
            return globalThis.manabiReaderManagedFontResources?.revision === fontRevision ? 'reuse' : 'prepare';
            """
        let failSource = """
            if (sourceReceipt.previousStylesheet) {
                globalThis.manabiReaderFontStyleInstallation.stylesheet = sourceReceipt.previousStylesheet;
            }
            sourceReceipt.complete('failed');
            """
        func failCurrentSource() async {
            // The script caller rejects a canceled task even when its document is current.
            await Task { @MainActor in
                _ = try? await self.evaluateReaderDocumentJavaScript(
                    """
                    const sourceReceipt = globalThis.manabiReaderFontStyleInstallation?.stylesheet;
                    if (sourceReceipt?.sourceID === sourceID && sourceReceipt.root === document.documentElement) {
                        \(failSource)
                    }
                    """,
                    arguments: ["sourceID": sourceID], duplicateInMultiTargetFrames: duplicateInMultiTargetFrames,
                    scriptCaller: scriptCaller, requiring: bindingToken)
            }.value
        }
        let preparationResult: Any?
        do {
            preparationResult = try await evaluateReaderDocumentJavaScript(
                preparationScript,
                arguments: ["sourceID": sourceID, "fontRevision": fontRevision],
                duplicateInMultiTargetFrames: duplicateInMultiTargetFrames,
                scriptCaller: scriptCaller, requiring: bindingToken)
        } catch {
            await failCurrentSource()
            return
        }
        let managedResourcePreparation = preparationResult as? String
        guard preparationResult as? Bool == true || managedResourcePreparation != nil else { return }
        sourcePrepared?()
        let base64CSS = await resolveSharedReaderFontCSSBase64()
        guard accountIsCurrent(), !Task.isCancelled,
              ownsReaderDocumentBinding(bindingToken, scriptCaller: scriptCaller),
              let blobPayload = readerModeSharedFontBlobPayloadCache.payload(base64CSS: base64CSS) else {
            await failCurrentSource()
            return
        }
        var embeddedFonts: [[String: any Sendable]] = []
        var routedFaceCSS = ""
        var didResolveEmbeddedFonts = false
        if let managedAsset, managedResourcePreparation == "prepare",
           managedAsset.supportsFamily(readerFontFamilyName),
           let sourceURL = URL(string: "internal://local/?revision=\(sharedReaderFontRevisionPlaceholder)") {
            let prepared = await Task.detached(priority: .userInitiated) {
                (
                    sharedReaderFontFaceCSS(for: sourceURL, asset: managedAsset) ?? "",
                    sharedReaderFontDocumentResources(asset: managedAsset, sourceURL: sourceURL)
                )
            }.value
            routedFaceCSS = prepared.0
            embeddedFonts = prepared.1.map { ["base64": $0.base64, "mimeType": $0.mimeType, "sourceURLs": $0.sourceURLs] }
            didResolveEmbeddedFonts = true
        }
        guard accountIsCurrent(), !Task.isCancelled,
              ownsReaderDocumentBinding(bindingToken, scriptCaller: scriptCaller) else {
            await failCurrentSource()
            return
        }
        let fontHash = blobPayload.identity
        let js = """
            return (function() {
                const root = document.documentElement;
                if (!root || window.location.href.startsWith('internal://local/load/reader')) return;
                const sourceReceipt = globalThis.manabiReaderFontStyleInstallation?.stylesheet;
                if (sourceReceipt?.sourceID !== fontSourceID || sourceReceipt.root !== root) return;
                const revision = String(fontRevision);
                if (BigInt(revision) < BigInt(String(globalThis.manabiReaderFontAvailabilityRevision || '0'))) {
                    \(failSource)
                    return;
                }
                const previousInstallation = globalThis.manabiReaderFontStyleInstallation;
                const installation = {};
                const installStylesheet = \(sharedReaderFontStylesheetInstallerJavaScript);
                globalThis.manabiReaderFontStyleInstallation = installation;
                globalThis.manabiReaderFontAvailabilityRevision = revision;
                const ownsInstallation = () => document.documentElement === root
                    && globalThis.manabiReaderFontStyleInstallation === installation;
                const hasManagedFirstPaint = root.dataset.mnbFontFirstPaint !== undefined;
                const setFontPendingState = pending => {
                    if (!ownsInstallation() || hasManagedFirstPaint) return;
                    if (pending) {
                        if (root.dataset.mnbFontReady === '1') return;
                        root.dataset.mnbFontPending = '1';
                        root.dataset.mnbFontReady = '0';
                    } else {
                        delete root.dataset.mnbFontPending;
                        root.dataset.mnbFontReady = '1';
                    }
                };
                let cssTemplate = atob(fontCSSBase64);
                const previousResources = globalThis.manabiReaderManagedFontResources;
                let resources = previousResources;
                if (refreshEmbeddedFonts && resources?.revision !== revision) {
                    resources = { revision, routedFaceCSS, URLs: [], replacements: new Map() };
                    for (const font of embeddedFonts) {
                        const raw = atob(font.base64);
                        const bytes = new Uint8Array(raw.length);
                        for (let index = 0; index < raw.length; index++) bytes[index] = raw.charCodeAt(index);
                        const url = URL.createObjectURL(new Blob([bytes], { type: font.mimeType }));
                        resources.URLs.push(url);
                        for (const source of font.sourceURLs) {
                            const fragment = source.indexOf('#');
                            resources.replacements.set(source, fragment === -1 ? url : url + source.slice(fragment));
                        }
                    }
                    globalThis.manabiReaderManagedFontResources = resources;
                }
                if (resources?.routedFaceCSS) cssTemplate += '\\n' + resources.routedFaceCSS;
                for (const [source, url] of resources?.replacements ?? []) {
                    cssTemplate = cssTemplate.replaceAll(source, url);
                }
                const stylesheetHash = resources ? fontHash + '-embedded-' + resources.revision : fontHash;
                const css = cssTemplate.replaceAll("\(sharedReaderFontRevisionPlaceholder)", revision);
                globalThis.manabiReaderFontCSSText = cssTemplate;
                globalThis.manabiReaderFontCSSHash = stylesheetHash;
                globalThis.manabiReaderFontInjectionMode = managedFontSource ? 'managed-blob' : 'blob';
                const ensureReaderFontStyle = desiredFamily => {
                    if (!ownsInstallation()) return null;
                    let style = document.getElementById('mnb-custom-fonts-inline');
                    if (!style) {
                        style = document.createElement('link');
                        style.id = 'mnb-custom-fonts-inline';
                        style.rel = 'stylesheet';
                    }
                    if (style.tagName === 'LINK') {
                        let href = style.href;
                        let previousBlobURL = null;
                        if (!href || style.dataset.mnbFontHash !== stylesheetHash
                            || style.dataset.mnbFontRevision !== revision) {
                            href = URL.createObjectURL(new Blob([css], { type: 'text/css' }));
                            previousBlobURL = globalThis.manabiReaderFontCSSBlobURL;
                            globalThis.manabiReaderFontCSSBlobURL = href;
                        }
                        installStylesheet(installation, previousInstallation, style, href);
                        if (previousBlobURL && previousBlobURL !== href) {
                            try { URL.revokeObjectURL(previousBlobURL); } catch (_) {}
                        }
                    } else {
                        style.textContent = css;
                        previousInstallation?.stylesheet?.cancel();
                    }
                    style.dataset.mnbFontHash = stylesheetHash;
                    style.dataset.mnbFontRevision = revision;
                    if (desiredFamily) {
                        style.dataset.mnbInjectedFontFamily = desiredFamily;
                        root.dataset.mnbInjectedFontFamily = desiredFamily;
                    }
                    style.dataset.mnbHorizontalFontCSSValue = horizontalFontCSSValue;
                    style.dataset.mnbVerticalFontCSSValue = verticalFontCSSValue;
                    if (!style.isConnected) (document.head || root).appendChild(style);
                    root.dataset.mnbFontInjected = '1';
                    return style;
                };
                globalThis.manabiEnsureReaderFontStyle = ensureReaderFontStyle;
                let gateTimeout = null;
                const gateDeadline = new Promise(resolve => {
                    gateTimeout = setTimeout(() => {
                        // Readable fallback does not settle a valid stylesheet.
                        setFontPendingState(false);
                        resolve(false);
                    }, 4000);
                });
                const waitForFontReady = async currentFamily => {
                    while (ownsInstallation()) {
                        const sheet = installation.stylesheet;
                        if (sheet) {
                            const state = await sheet.ready;
                            if (!ownsInstallation() || state === 'cancelled') return false;
                            if (installation.stylesheet !== sheet) continue;
                        }
                        const fontSet = document.fonts;
                        if (!fontSet) return false;
                        const desiredFamily = typeof currentFamily === 'function' ? currentFamily() : currentFamily;
                        let selectedFaceLoaded = false;
                        if (desiredFamily && typeof fontSet.load === 'function') {
                            const faceFamily = fontFaceFamilies[desiredFamily] || desiredFamily;
                            try {
                                const faces = await fontSet.load("1em '" + faceFamily + "'", '日本語');
                                selectedFaceLoaded = faces.some(face => face.status === 'loaded');
                            } catch (_) {}
                        }
                        if (!ownsInstallation()) return false;
                        if (installation.stylesheet !== sheet || (typeof currentFamily === 'function'
                            && currentFamily() !== desiredFamily)) continue;
                        if (hasManagedFirstPaint) return selectedFaceLoaded;
                        const ready = fontSet.ready;
                        try { await ready; } catch (_) {}
                        if (!ownsInstallation()) return false;
                        if (installation.stylesheet !== sheet || document.fonts?.ready !== ready) continue;
                        return true;
                    }
                    return false;
                };
                return (async () => {
                    // Restored HTML can carry inline values from its previous render.
                    // Apply the live selection to both scopes before opening the gate.
                    globalThis.manabiHorizontalFontFamilyName = horizontalFontFamily;
                    globalThis.manabiVerticalFontFamilyName = verticalFontFamily;
                    root.dataset.mnbHorizontalFontFamily = horizontalFontFamily;
                    root.dataset.mnbVerticalFontFamily = verticalFontFamily;
                    const body = document.body;
                    for (const element of [root, body]) {
                        element?.style.setProperty('--mnb-content-font', horizontalFontCSSValue);
                        element?.style.setProperty('--mnb-content-vertical-font', verticalFontCSSValue);
                    }
                    const direction = body?.dataset.mnbWritingDirection || root.dataset.mnbWritingDirection;
                    const isVertical = direction === 'vertical'
                        || (direction !== 'horizontal' && body?.classList.contains('reader-vertical-writing'));
                    const family = isVertical ? verticalFontFamily : horizontalFontFamily;
                    setFontPendingState(true);
                    ensureReaderFontStyle(family);
                    if (previousResources !== resources) {
                        for (const url of previousResources?.URLs ?? []) URL.revokeObjectURL(url);
                    }
                    window.manabiApplyDirectionalInjectedFont?.();
                    try { globalThis.manabiForwardReaderFontToEbookDocuments?.('readerMode-blob-inject'); } catch (_) {}
                    try { window.parent?.manabiForwardReaderFontToEbookDocuments?.('readerMode-blob-inject-child'); } catch (_) {}
                    const readiness = waitForFontReady(() => root.dataset.mnbInjectedFontFamily || family);
                    const fontIsReady = await Promise.race([readiness, gateDeadline]);
                    if (hasManagedFirstPaint) {
                        if (fontIsReady && ownsInstallation()) {
                            (\(releaseManagedReaderFontFirstPaintJavaScript))(root);
                        }
                        clearTimeout(gateTimeout);
                        gateTimeout = null;
                        return;
                    }
                    clearTimeout(gateTimeout);
                    gateTimeout = null;
                    setFontPendingState(false);
                })().catch(() => {
                    if (gateTimeout) clearTimeout(gateTimeout);
                    gateTimeout = null;
                    setFontPendingState(false);
                });
            })();
            """
        // The CSS provider can suspend while the user changes the font. Resolve
        // the latest choice here instead of trusting restored document markers.
        let horizontalFamily = readerFontFamilyName
        let verticalFamily = sharedReaderFontAsset.flatMap {
            $0.horizontalFamilyName == horizontalFamily ? $0.verticalFamilyName : nil
        } ?? readerFontCSSValues(horizontalFamily: horizontalFamily).verticalFamily
        let horizontalStack = sharedReaderFontAsset?.cssFontFamilyList(for: horizontalFamily) ?? "'\(horizontalFamily)'"
        let verticalStack = sharedReaderFontAsset?.cssFontFamilyList(for: verticalFamily) ?? "'\(verticalFamily)'"
        do {
            _ = try await evaluateReaderDocumentJavaScript(
                js,
                arguments: [
                    "fontCSSBase64": blobPayload.base64CSS,
                    "fontHash": fontHash,
                    "fontSourceID": sourceID,
                    "fontRevision": fontRevision,
                    "refreshEmbeddedFonts": didResolveEmbeddedFonts,
                    "managedFontSource": managedAsset != nil,
                    "embeddedFonts": embeddedFonts,
                    "routedFaceCSS": routedFaceCSS,
                    "horizontalFontFamily": horizontalFamily,
                    "verticalFontFamily": verticalFamily,
                    "horizontalFontCSSValue": "\(horizontalStack), system-ui",
                    "verticalFontCSSValue": "\(verticalStack), system-ui",
                    "fontFaceFamilies": fontFaceFamilies,
                ],
                duplicateInMultiTargetFrames: duplicateInMultiTargetFrames,
                scriptCaller: scriptCaller,
                requiring: bindingToken
            )
        } catch {
            await failCurrentSource()
        }
    }
    
    public func isReaderModeVisibleInMenu(content: any ReaderContentProtocol) -> Bool {
        return !isReaderMode && content.isReaderModeOfferHidden && content.isReaderModeAvailable && !content.isReaderModeByDefault
    }
    
    public init() { }

    struct PreparedReaderNavigation {
        weak var navigator: WebViewNavigator?
        let intent: WebViewNavigator.IssuedDataNavigationIdentity
        let url: URL
        var urlTransitionIntentID: UUID?
    }
    var expectedSyntheticReaderNavigation: PreparedReaderNavigation?
}
