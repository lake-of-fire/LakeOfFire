import Combine
import Foundation
import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
@preconcurrency import WebKit
import OrderedCollections
import SwiftUIWebView
import RealmSwift
import RealmSwiftGaps
import LakeKit

private struct ReaderEBookInitialRestoreBridgeRequest {
    let requestID: String
    let cfi: String
    let fractionalCompletion: Double?
    let requestedLocator: String

    init?(restore: ReaderContentEbookInitialRestore?) {
        guard let restore else { return nil }
        cfi = restore.cfi
        fractionalCompletion = restore.fractionalCompletion.map(Double.init)
        let hasCFI = !cfi.isEmpty
        guard ReaderEBookInitialRestorePolicy.shouldRequestRestore(
            cfi: cfi,
            fractionalCompletion: restore.fractionalCompletion
        ) else { return nil }
        requestID = UUID().uuidString
        requestedLocator = hasCFI ? "cfi" : "fraction"
    }

    var javaScriptArgument: [String: any Sendable] {
        var payload: [String: any Sendable] = [
            "requestID": requestID,
            "requestedLocator": requestedLocator,
            "cfi": cfi,
        ]
        if let fractionalCompletion {
            payload["fractionalCompletion"] = fractionalCompletion
        }
        return payload
    }
}

public typealias ReaderShowOriginalWillBeginHandler = @MainActor @Sendable (_ contentURL: URL, _ pageURL: URL) async -> Void
public struct ReaderNavigationVisibilityChange: Sendable {
    public let shouldHide: Bool
    public let reason: String?
    public let source: String?
    public let direction: String?
    public let inputType: String?

    public init(
        shouldHide: Bool,
        reason: String?,
        source: String?,
        direction: String?,
        inputType: String? = nil
    ) {
        self.shouldHide = shouldHide
        self.reason = reason
        self.source = source
        self.direction = direction
        self.inputType = inputType
    }
}
public typealias ReaderNavigationVisibilityWillChangeHandler = @MainActor @Sendable (_ change: ReaderNavigationVisibilityChange) -> Void

private struct ReaderShowOriginalWillBeginHandlerKey: EnvironmentKey {
    static let defaultValue: ReaderShowOriginalWillBeginHandler? = nil
}

private struct ReaderNavigationVisibilityWillChangeHandlerKey: EnvironmentKey {
    static let defaultValue: ReaderNavigationVisibilityWillChangeHandler? = nil
}

public extension EnvironmentValues {
    var readerShowOriginalWillBeginHandler: ReaderShowOriginalWillBeginHandler? {
        get { self[ReaderShowOriginalWillBeginHandlerKey.self] }
        set { self[ReaderShowOriginalWillBeginHandlerKey.self] = newValue }
    }

    var readerNavigationVisibilityWillChangeHandler: ReaderNavigationVisibilityWillChangeHandler? {
        get { self[ReaderNavigationVisibilityWillChangeHandlerKey.self] }
        set { self[ReaderNavigationVisibilityWillChangeHandlerKey.self] = newValue }
    }
}

public extension View {
    func onReaderShowOriginalWillBegin(_ handler: @escaping ReaderShowOriginalWillBeginHandler) -> some View {
        environment(\.readerShowOriginalWillBeginHandler, handler)
    }

    func onReaderNavigationVisibilityWillChange(_ handler: @escaping ReaderNavigationVisibilityWillChangeHandler) -> some View {
        environment(\.readerNavigationVisibilityWillChangeHandler, handler)
    }
}

private struct ReaderSizeTrackingCacheEntry: Codable {
    let id: String
    let inlineSize: Double
    let blockSize: Double
    let blockStart: Double?
}

private struct ReaderSizeTrackingCacheSnapshot: Codable {
    let cacheKey: String
    let savedAt: Date
    let reason: String?
    let entries: [ReaderSizeTrackingCacheEntry]
}

private struct ReaderSizeTrackingCacheBucket: Codable {
    var snapshots: [ReaderSizeTrackingCacheSnapshot] = []

    init(snapshots: [ReaderSizeTrackingCacheSnapshot] = []) {
        self.snapshots = snapshots
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let snapshots = try? container.decode([ReaderSizeTrackingCacheSnapshot].self) {
            self.snapshots = snapshots
            return
        }
        if let legacyEntries = try? container.decode([ReaderSizeTrackingCacheEntry].self) {
            self.snapshots = [
                ReaderSizeTrackingCacheSnapshot(
                    cacheKey: "legacy",
                    savedAt: Date(),
                    reason: "legacy",
                    entries: legacyEntries
                )
            ]
            return
        }
        self.snapshots = []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(snapshots)
    }

    mutating func upsertSnapshot(_ snapshot: ReaderSizeTrackingCacheSnapshot, limit: Int) {
        snapshots.removeAll { $0.cacheKey == snapshot.cacheKey }
        snapshots.insert(snapshot, at: 0)
        if snapshots.count > limit {
            snapshots.removeLast(snapshots.count - limit)
        }
    }

    func snapshot(for cacheKey: String) -> ReaderSizeTrackingCacheSnapshot? {
        snapshots.first { $0.cacheKey == cacheKey }
    }
}

private let readerPaginationSizeTrackingCache = PersistedCache<String, ReaderSizeTrackingCacheBucket>(
    namespace: "reader-pagination-size-tracking-cache-v2",
    version: 2,
    totalBytesLimit: 20 * 1024 * 1024,
    countLimit: 10_000
)

/// Opens the shared pagination cache before a reader view needs to install its message handlers.
public func prewarmReaderPaginationSizeTrackingCache() {
    _ = readerPaginationSizeTrackingCache
}

/// Dependency replacement permanently retires receipts already queued on another actor.
private final class ReaderReadabilityOwnerLifetime: @unchecked Sendable {
    private let lock = NSLock()
    private var isCurrent = true

    func permitsCommit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCurrent
    }

    func commitWhileCurrent(_ commit: () throws -> Void) throws {
        lock.lock()
        defer { lock.unlock() }
        try Task.checkCancellation()
        guard isCurrent else { throw CancellationError() }
        try commit()
    }

    func withdraw() {
        lock.lock()
        isCurrent = false
        lock.unlock()
    }
}

@MainActor
internal final class ReaderMessageHandlers: ObservableObject, Identifiable {
    var forceReaderModeWhenAvailable: Bool
    
    private(set) var scriptCaller: WebViewScriptCaller
    private(set) var readerViewModel: ReaderViewModel
    private(set) var readerModeViewModel: ReaderModeViewModel
    private(set) var readerContent: ReaderContent
    private(set) var navigator: WebViewNavigator
    var hideNavigationDueToScroll: Binding<Bool>
    var showOriginalWillBeginHandler: ReaderShowOriginalWillBeginHandler?
    var navigationVisibilityWillChangeHandler: ReaderNavigationVisibilityWillChangeHandler?
    var ebookOpeningPreparer: ReaderEBookOpeningPreparer?
    var colorScheme: ColorScheme
    var mediaLanguageIdentifier: String?

    private struct NavigationVisibilityEvent {
        let timestamp: Date
        let shouldHide: Bool
        let source: String?
        let direction: String?
    }

    private var lastNavigationVisibilityEvent: NavigationVisibilityEvent?
    private var lastEBookVisibilitySequence: UInt64?
    private var lastNonEBookReaderProgress: (url: URL, fractionalCompletion: Float)?
    private let trackingSizeHistoryLimit = 10
    let objectWillChange = ObservableObjectPublisher()
    private var readabilityOwnerLifetime = ReaderReadabilityOwnerLifetime()
    private let ebookInitializationAttempts =
        ReaderEBookInitialization.Attempts<WebViewScriptCaller.JavaScriptBindingToken>()
    internal private(set) var automaticReadabilityTask: Task<Void, Never>?

    deinit {
        readabilityOwnerLifetime.withdraw()
        automaticReadabilityTask?.cancel()
    }

    nonisolated private func makeBucketKey(from cacheKey: String) -> String {
        let parts = cacheKey.split(separator: "|").map(String.init)
        var book: String?
        var href: String?
        for part in parts {
            if part.hasPrefix("book:") {
                book = String(part.dropFirst("book:".count))
            } else if part.hasPrefix("href:") {
                href = String(part.dropFirst("href:".count))
            }
        }
        if let book, let href {
            return "book:\(book)|href:\(href)"
        } else if let href {
            return "href:\(href)"
        } else {
            return "legacy:\(cacheKey)"
        }
    }

    private func urlsMatchIgnoringFragment(_ lhs: URL, _ rhs: URL) -> Bool {
        if lhs == rhs {
            return true
        }
        var lhsComponents = URLComponents(url: lhs, resolvingAgainstBaseURL: false)
        var rhsComponents = URLComponents(url: rhs, resolvingAgainstBaseURL: false)
        lhsComponents?.fragment = nil
        rhsComponents?.fragment = nil
        return lhsComponents?.url == rhsComponents?.url
    }

    private func canRunAutomaticReadability(for windowURL: URL?) -> Bool {
        let state = readerViewModel.state
        if let statusCode = state.mainFrameHTTPStatusCode,
           ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(statusCode) {
            return false
        }
        guard state.pageURL.scheme != "about",
              state.pageURL.scheme != "blob",
              state.pageURL.scheme != "ebook",
              !state.pageURL.isNativeReaderView else {
            return false
        }
        if let windowURL, !urlsMatchIgnoringFragment(windowURL, state.pageURL) {
            return false
        }
        return true
    }

    private struct DocumentMutationReceipt {
        let caller: WebViewScriptCaller
        let binding: WebViewScriptCaller.JavaScriptBindingToken
        let permitsMutation: @Sendable () -> Bool
        let publicationFence: ReaderContentPublicationFence
        let isCurrent: @MainActor () -> Bool
    }

    private func captureDocumentMutationReceipt(
        binding: WebViewScriptCaller.JavaScriptBindingToken?, expectedURL: URL
    ) -> DocumentMutationReceipt? {
        let ownerLifetime = readabilityOwnerLifetime
        let caller = scriptCaller
        let contentOwner = readerContent
        let viewOwner = readerViewModel
        let modeOwner = readerModeViewModel
        let navigatorOwner = navigator
        guard let binding,
              let bindingIsCurrent = caller.makeJavaScriptBindingCommitFence(requiring: binding) else { return nil }
        let selectionIsCurrent = contentOwner.makeSelectionCommitFence(requiring: contentOwner.currentSelectionID)
        let permitsMutation: @Sendable () -> Bool = {
            !Task.isCancelled && ownerLifetime.permitsCommit()
                && bindingIsCurrent() && selectionIsCurrent()
        }
        let isCurrent = { @MainActor [weak self] in
            guard let self else { return false }
            return permitsMutation() && self.scriptCaller === caller
                && self.readerContent === contentOwner
                && self.readerViewModel === viewOwner
                && self.readerModeViewModel === modeOwner
                && self.navigator === navigatorOwner
                && caller.currentJavaScriptBindingToken == binding
                && self.documentIsStillCurrent(expectedURL)
        }
        guard isCurrent() else { return nil }
        let publicationFence: ReaderContentPublicationFence = { commit in
            try ownerLifetime.commitWhileCurrent {
                guard bindingIsCurrent(), selectionIsCurrent() else { throw CancellationError() }
                try commit()
            }
        }
        return DocumentMutationReceipt(caller: caller, binding: binding, permitsMutation: permitsMutation,
                                  publicationFence: publicationFence, isCurrent: isCurrent)
    }

    nonisolated static func updateReaderModeAvailability(
        of content: any ReaderContentProtocol,
        available: Bool,
        hideOffer: Bool = false
    ) -> Bool {
        // FeedEntry derives these flags from its feed and has no persisted setters.
        guard let bookmark = content as? Bookmark else { return false }
        let availabilityChanged = content.isReaderModeAvailable != available
        if availabilityChanged {
            content.isReaderModeAvailable = available
        }
        let offerChanged = hideOffer && !content.isReaderModeOfferHidden
        if offerChanged {
            content.isReaderModeOfferHidden = true
        }
        // Bookmark's sync policy keeps availability local for some URL types.
        return offerChanged || (availabilityChanged
            && bookmark.skipSyncingProperties()?.contains("isReaderModeAvailable") != true)
    }

    private func scheduleAutomaticReadability(
        windowURL: URL?, frameInfo: WKFrameInfo,
        receiptBinding: WebViewScriptCaller.JavaScriptBindingToken?
    ) {
        guard let receipt = captureDocumentMutationReceipt(
            binding: receiptBinding, expectedURL: windowURL ?? readerViewModel.state.pageURL
        ), canRunAutomaticReadability(for: windowURL) else { return }
        automaticReadabilityTask?.cancel()
        automaticReadabilityTask = Task { @MainActor [weak self] in
            guard let self else { return }
            // The user script already debounces DOM mutations for three seconds.
            do {
                try await Task.sleep(nanoseconds: 100_000_000)
            } catch {
                return
            }
            guard receipt.isCurrent(), canRunAutomaticReadability(for: windowURL) else { return }
            try? await receipt.caller.evaluateJavaScript(
                "window.manabi_readability?.()",
                in: frameInfo, requiring: receipt.binding
            )
        }
    }

    @MainActor
    func announceEBookHostReady(binding: WebViewScriptCaller.JavaScriptBindingToken, url: URL) async {
        guard !Task.isCancelled, scriptCaller.currentJavaScriptBindingToken == binding,
              readerViewModel.state.pageURL == url, !readerViewModel.state.isProvisionallyNavigating,
              let hostID = ebookInitializationAttempts.invite(binding: binding) else { return }
        do {
            try await scriptCaller.evaluateJavaScript(
                """
                window.manabiEbookHostID = hostID;
                window.manabiEbookViewerHostReady?.();
                """,
                arguments: ["hostID": hostID],
                requiring: binding
            )
        } catch is CancellationError {
            return
        } catch {
            Logger.shared.logger.error("Ebook host readiness failed: \(String(describing: error))")
        }
    }

    @MainActor
    private func registerEbookViewerFrame(_ frameInfo: WKFrameInfo?) {
        guard let frameInfo else { return }
        let stateURL = readerViewModel.state.pageURL
        let pageURL = stateURL.isEBookURL ? stateURL : readerContent.pageURL
        _ = scriptCaller.addMultiTargetFrame(
            frameInfo,
            uuid: "ebook-viewer-frame:\(pageURL.absoluteString)",
            canonicalURL: pageURL
        )
    }

    @MainActor
    private func contentForWindowURL(
        _ windowURL: URL,
        source: String
    ) async throws -> (any ReaderContentProtocol)? {
        if let currentContent = readerContent.validCachedContent,
           currentContent.url.matchesReaderURL(windowURL) {
            return currentContent
        }
        return try await ReaderViewModel.getContent(forURL: windowURL, source: source)
    }

    private func isTrustedTrackingSizeCacheDocumentURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "ebook"
            || scheme == "ebook-url"
            || scheme == "internal"
            || scheme == "reader-file"
    }

    private func documentIsStillCurrent(_ expectedURL: URL) -> Bool {
        urlsMatchWithoutHash(expectedURL, readerViewModel.state.pageURL)
    }
    
    func handleRSSURLs(
        _ reportedPairs: [[String]],
        windowURL: URL?,
        frameMainDocumentURL: URL?,
        frameRequestURL: URL? = nil,
        isMainFrame: Bool,
        binding: WebViewScriptCaller.JavaScriptBindingToken?,
        storage: ReaderContentLoader.MutationStorage
    ) async -> ReaderContentMutationOutcome? {
        guard let windowURL,
              ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                claimedURL: windowURL,
                frameMainDocumentURL: frameMainDocumentURL,
                frameRequestURL: frameRequestURL,
                currentPageURL: readerViewModel.state.pageURL,
                requiresMainFrame: true,
                isMainFrame: isMainFrame
              ),
              let receipt = captureDocumentMutationReceipt(binding: binding, expectedURL: windowURL) else { return nil }
        let pairs: [(URL, String)] = reportedPairs.prefix(10).compactMap { pair in
            guard let rawURL = pair.first, let url = URL(string: rawURL) else { return nil }
            return (url, pair.last ?? rawURL)
        }
        let urls = pairs.map { $0.0 }
        let titles = pairs.map { $0.1 }
        let isRSSAvailable = !urls.isEmpty
        return await ReaderContentLoader.updateContentWithOutcome(
            url: windowURL,
            storage: storage,
            createsHistoryIfMissing: (windowURL.scheme == "https" || windowURL.scheme == "http") && isRSSAvailable,
            permitsCommit: receipt.permitsMutation,
            publicationFence: receipt.publicationFence,
            validateAuthority: {}
        ) { object in
            // FeedEntry derives these values from its imported Feed; only
            // Reader representations own persisted discovery metadata.
            guard !(object is FeedEntry),
                  Array(object.rssURLs) != urls
                    || Array(object.rssTitles) != titles
                    || object.isRSSAvailable != isRSSAvailable else { return false }
            object.rssURLs.removeAll()
            object.rssTitles.removeAll()
            object.rssURLs.append(objectsIn: urls)
            object.rssTitles.append(objectsIn: titles)
            object.isRSSAvailable = isRSSAvailable
            return true
        }
    }

    var webViewMessageHandlers: WebViewMessageHandlers {
        let installedOwner = readabilityOwnerLifetime
        return sharedWebViewMessageHandlers + WebViewMessageHandlers([
            ("rssURLs", { @MainActor [weak self] message in
                // A callback queued by the previous installation must not
                // recapture a successor when the same URL and binding survive.
                guard let self, installedOwner.permitsCommit(),
                      let result = RSSURLsMessage(fromMessage: message) else { return }
                let account = readerModeViewModel.readerAccountSessionAccess.map { ($0, $0.snapshot) }
                let outcome = await handleRSSURLs(
                    result.rssURLs, windowURL: result.windowURL,
                    frameMainDocumentURL: message.mainDocumentURL, frameRequestURL: message.requestURL,
                    isMainFrame: message.isMainFrame, binding: message.javaScriptBindingToken,
                    storage: .capture(account: account)
                )
                if let outcome, !outcome.cancelledBeforeCommit, let error = outcome.errorMessage {
                    print(error)
                }
            })
        ])
    }

    private lazy var sharedWebViewMessageHandlers = {
        WebViewMessageHandlers([
            ("readerConsoleLog", { [weak self] message in
                guard let self else { return }
                guard let result = ConsoleLogMessage(fromMessage: message) else {
                    return
                }
                
                // Filter error logging based on URL
                let mainDocumentURL = message.frameInfo.request.mainDocumentURL
                if let mainDocumentURL {
                    guard mainDocumentURL.isEBookURL || mainDocumentURL.scheme == "blob" || mainDocumentURL.isFileURL || mainDocumentURL.isReaderFileURL || mainDocumentURL.isSnippetURL else { return }
                }
                
                let renderedMessage = result.message ?? result.arguments?.map { "\($0 ?? "nil")" }.joined(separator: " ") ?? "(no message)"
#if DEBUG
                if ProcessInfo.processInfo.environment["MANABI_EBOOK_PROGRESS_ADMISSION_DIAGNOSTIC"] == "1",
                   renderedMessage.hasPrefix("# READER ebook-progress-boundary ") {
                    print(String(renderedMessage.prefix(1200)))
                }
#endif
                Logger.shared.logger.log(
                    level: .init(rawValue: result.severity.lowercased()) ?? .info,
                    "[JS] \(result.severity.capitalized) [\(mainDocumentURL?.lastPathComponent ?? "(unknown URL)")]: \(renderedMessage)"
                )
            }),
            ("print", { @MainActor [weak self] message in
                guard let self else { return }
                if let logMessage = message.body as? String {
                    if logMessage.contains("\"reader.open:view-ready\"")
                        || logMessage.contains("\"loadEBook:posting-loaded\"")
                        || logMessage.contains("\"loadEBook:delayed-state:1s\"")
                        || logMessage.contains("\"loadEBook:delayed-state:3s\"")
                        || logMessage.contains("\"loadEBook:delayed-state:8s\"") {
                        if message.isMainFrame,
                           let binding = message.javaScriptBindingToken,
                           scriptCaller.currentJavaScriptBindingToken == binding {
                            registerEbookViewerFrame(message.frameInfo)
                        }
                    }
                    return
                }
                guard let payload = message.body as? [String: Any] else {
                    return
                }

                let logMessage = payload["message"] as? String ?? "SwiftReadability.print"
                _ = logMessage
            }),
            ("readerDocState", { @MainActor [weak self] message in
                guard let self else { return }
                guard let body = message.body as? [String: Any],
                      let href = body["href"] as? String,
                      let pageURL = URL(string: href)
                else { return }
                let hasReaderRenderReady = body["hasReaderRenderReady"] as? Bool ?? false
                let renderGeneration = (body["readerRenderGeneration"] as? String)
                    .flatMap(UUID.init(uuidString:))
                // The user script also posts on every mutation/poll. Limit
                // negative diagnostics to three finite lifecycle boundaries.
                if !hasReaderRenderReady,
                   ["initial", "domcontentloaded", "load"].contains(body["reason"] as? String ?? "") {
                    ReaderSnippetFinalDocumentDiagnostics.record(
                        "doc-state.\(body["reason"] as? String ?? "unknown")"
                            + ".content=\(body["hasReaderContent"] as? Bool ?? false)"
                            + ".marker=\(body["hasRenderReadyMarker"] as? Bool ?? false)"
                            + ".fontPending=\(body["fontPending"] as? Bool ?? false).ready=false",
                        contentURL: pageURL,
                        generation: renderGeneration
                    )
                }
                guard hasReaderRenderReady, !pageURL.isReaderURLLoaderURL else { return }
                if pageURL.isEBookURL {
                    // EPUB is rendered by its viewer, not a synthetic Reader
                    // task. Its immutable WebKit receipt owns this publication.
                    guard ReaderDocumentMutationAdmission.acceptsEBookReadiness(
                        claimedURL: pageURL,
                        frameMainDocumentURL: message.mainDocumentURL,
                        frameRequestURL: message.requestURL,
                        currentPageURL: readerViewModel.state.pageURL,
                        selectedContentURL: readerContent.pageURL,
                        isMainFrame: message.isMainFrame,
                        receiptBinding: message.javaScriptBindingToken,
                        currentBinding: scriptCaller.currentJavaScriptBindingToken
                    ) else { return }
                    if !readerViewModel.state.hasReaderRenderReady {
                        var newState = readerViewModel.state
                        newState.markReaderRenderReady()
                        readerViewModel.state = newState
                    }
                    return
                }
                guard ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
                    claimedURL: pageURL,
                    frameRequestURL: message.requestURL,
                    frameMainDocumentURL: message.mainDocumentURL,
                    selectedContentURL: readerContent.pageURL,
                    isMainFrame: message.isMainFrame
                ), let receipt = captureDocumentMutationReceipt(
                    binding: message.javaScriptBindingToken, expectedURL: readerViewModel.state.pageURL
                ) else { return }

                let currentContentURL = readerContent.content?.url
                let currentContentOwnsCompletedRender = currentContentURL.map { contentURL in
                    self.readerContent.pageURL.matchesReaderURL(contentURL)
                        && self.readerModeViewModel.lastRenderedURL?.matchesReaderURL(contentURL) == true
                } ?? false
                let renderOwnerURL = currentContentOwnsCompletedRender
                    ? (currentContentURL ?? pageURL)
                    : pageURL
                let accepted = readerModeViewModel.handleRenderedReaderDocumentReady(
                    pageURL: renderOwnerURL,
                    hasReaderContent: true,
                    renderGeneration: renderGeneration,
                    navigator: navigator,
                    binding: receipt.binding,
                    ownsDocument: receipt.isCurrent
                )
                ReaderSnippetFinalDocumentDiagnostics.record(
                    "doc-ready.accepted=\(accepted)"
                        + ".owner=\(readerModeViewModel.currentRenderGenerationDescription(for: renderOwnerURL))"
                        + ".pending=\(readerModeViewModel.isReaderModeLoadPending(for: renderOwnerURL))",
                    contentURL: pageURL,
                    generation: renderGeneration
                )
                guard accepted, receipt.isCurrent() else { return }
                if !readerViewModel.state.hasReaderRenderReady {
                    var newState = readerViewModel.state
                    newState.markReaderRenderReady()
                    readerViewModel.state = newState
                }
                if receipt.isCurrent(), readerContent.pageURL.matchesReaderURL(pageURL) {
                    readerContent.isRenderingReaderHTML = false
                }
            }),
            ("readabilityNeedsUpdate", { @MainActor [weak self] message in
                guard let self else { return }
                guard let body = message.body as? [String: Any] else { return }
                let windowURL = (body["windowURL"] as? String).flatMap(URL.init(string:))
                scheduleAutomaticReadability(
                    windowURL: windowURL,
                    frameInfo: message.frameInfo,
                    receiptBinding: message.javaScriptBindingToken
                )
            }),
            ("trackingBookKey", { [weak self] message in
                guard let body = message.body as? [String: Any],
                      let bookKey = body["bookKey"] as? String else { return }
                Task { @MainActor in
                    try? await self?.scriptCaller.evaluateJavaScript(
                        "window.paginationTrackingBookKey = bookKey;",
                        arguments: ["bookKey": bookKey],
                        in: message.frameInfo
                    )
                }
            }),
            ("trackingSizeCache", { @MainActor [weak self] message in
                guard let self else { return }
                guard message.isMainFrame,
                      message.frameInfo.isMainFrame,
                      let binding = message.javaScriptBindingToken,
                      scriptCaller.currentJavaScriptBindingToken == binding,
                      let documentURL = message.mainDocumentURL ?? message.requestURL,
                      isTrustedTrackingSizeCacheDocumentURL(documentURL) else {
                    return
                }
                guard let body = message.body as? [String: Any],
                      let command = body["command"] as? String,
                      let key = body["key"] as? String else { return }

                let bucketKey = makeBucketKey(from: key)

                switch command {
                case "set":
                    if let entries = body["entries"] as? [[String: Any]] {
                        let decoded: [ReaderSizeTrackingCacheEntry] = entries.compactMap { dict in
                            guard let id = dict["id"] as? String,
                                  let inlineSize = dict["inlineSize"] as? Double,
                                  let blockSize = dict["blockSize"] as? Double else { return nil }
                            let blockStart = dict["blockStart"] as? Double
                            guard inlineSize.isFinite,
                                  blockSize.isFinite,
                                  blockStart?.isFinite ?? true else { return nil }
                            return ReaderSizeTrackingCacheEntry(
                                id: id,
                                inlineSize: inlineSize,
                                blockSize: blockSize,
                                blockStart: blockStart
                            )
                        }
                        var bucket = readerPaginationSizeTrackingCache.value(forKey: bucketKey) ?? ReaderSizeTrackingCacheBucket()
                        let snapshot = ReaderSizeTrackingCacheSnapshot(
                            cacheKey: key,
                            savedAt: Date(),
                            reason: body["reason"] as? String,
                            entries: decoded
                        )
                        bucket.upsertSnapshot(snapshot, limit: trackingSizeHistoryLimit)
                        readerPaginationSizeTrackingCache.setValue(bucket, forKey: bucketKey)
                    }
                case "get":
                    guard let requestId = body["requestId"] as? String else { return }
                    let caller = scriptCaller
                    let frameInfo = message.frameInfo
                    let payloadJS: String
                    if let bucket = readerPaginationSizeTrackingCache.value(forKey: bucketKey),
                       let cached = bucket.snapshot(for: key)?.entries {
                        do {
                            let data = try JSONEncoder().encode(cached)
                            if let json = String(data: data, encoding: .utf8) {
                                payloadJS = "window.manabiResolveTrackingSizeCache(requestId, \(json))"
                            } else {
                                payloadJS = "window.manabiResolveTrackingSizeCache(requestId, null)"
                            }
                        } catch {
                            payloadJS = "window.manabiResolveTrackingSizeCache(requestId, null)"
                        }
                    } else {
                        payloadJS = "window.manabiResolveTrackingSizeCache(requestId, null)"
                    }
                    try? await caller.evaluateJavaScript(
                        payloadJS,
                        arguments: ["requestId": requestId],
                        in: frameInfo,
                        requiring: binding
                    )
                default:
                    break
                }
            }),
            ("readerOnError", { [weak self] message in
                guard let self else { return }
                guard let result = ReaderOnErrorMessage(fromMessage: message) else {
                    return
                }
                
                // Filter error logging based on URL
                let mainDocumentURL = message.frameInfo.request.mainDocumentURL
                let isReaderErrorSource =
                    result.source.isEBookURL
                    || result.source.scheme == "blob"
                    || result.source.isFileURL
                    || result.source.isReaderFileURL
                    || result.source.isSnippetURL
                    || mainDocumentURL?.isEBookURL == true
                    || mainDocumentURL?.isReaderFileURL == true
                guard isReaderErrorSource else { return }
                let source = result.source.absoluteString
                let messageText = result.message ?? "unknown message"
                let errorText = result.error ?? "n/a"
                Logger.shared.logger.error("[JS] Error: \(messageText) @ \(source):\(result.lineno ?? -1):\(result.colno ?? -1) — error: \(errorText)")
            }),
            ("ebookNavigationVisibility", { @MainActor [weak self] message in
                guard let self else { return }
                guard let payload = message.body as? [String: Any],
                      let shouldHide = payload["hideNavigationDueToScroll"] as? Bool else {
                    return
                }
                let source = payload["source"] as? String
                let direction = payload["direction"] as? String
                let reason = payload["reason"] as? String
                let inputType = payload["inputType"] as? String
                if source == "nonEBookDocumentScroll" {
                    let request = message.frameInfo.request
                    guard message.frameInfo.isMainFrame,
                          let binding = message.javaScriptBindingToken,
                          scriptCaller.currentJavaScriptBindingToken == binding,
                          reason == "documentScrollBottom"
                            || reason == "documentScrollDown"
                            || reason == "documentScrollUp"
                            || reason == "documentScrollUpFromObservedBottom"
                            || reason == "documentTouchScrollSettled",
                          !readerViewModel.state.isProvisionallyNavigating,
                          let messageURL = request.url ?? request.mainDocumentURL,
                          urlsMatchWithoutHash(messageURL, readerViewModel.state.pageURL)
                            || urlsMatchWithoutHash(messageURL, readerContent.cachedContentURL) else {
                        return
                    }
                    let change = ReaderNavigationVisibilityChange(
                        shouldHide: shouldHide,
                        reason: reason,
                        source: source,
                        direction: direction,
                        inputType: inputType
                    )
                    if let navigationVisibilityWillChangeHandler {
                        navigationVisibilityWillChangeHandler(change)
                    } else if reason != "documentScrollUp" && reason != "documentTouchScrollSettled" {
                        // Standalone Reader hosts still receive the ordinary
                        // reveal at arrival and at an unclaimed upward crossing.
                        setHideNavigationDueToScroll(
                            shouldHide,
                            reason: reason,
                            source: source,
                            direction: direction
                        )
                    }
                    guard scriptCaller.currentJavaScriptBindingToken == binding else { return }
                    lastNavigationVisibilityEvent = .init(
                        timestamp: Date(),
                        shouldHide: shouldHide,
                        source: source,
                        direction: direction
                    )
                    return
                }
                // WebKit reserves this sequence before dispatching asynchronous
                // handlers. A delayed forward turn cannot overtake a reversal.
                guard !Task.isCancelled, let binding = message.javaScriptBindingToken,
                      scriptCaller.currentJavaScriptBindingToken == binding else { return }
                if let sequence = message.receiptSequence {
                    if let lastEBookVisibilitySequence, sequence <= lastEBookVisibilitySequence { return }
                    lastEBookVisibilitySequence = sequence
                    if message.frameInfo.isMainFrame {
                        if let id = payload["navigationPaintID"] as? String {
                            readerViewModel.observeEbookPaintOwner(id, receiptSequence: sequence)
                        }
                        if let id = payload["webNavigationVisibilityID"] as? String {
                            readerViewModel.noteEbookWebNavigationVisibility(id, binding: binding)
                        }
                    }
                }
                if source == "toolbar.blankTap" {
                    navigationVisibilityWillChangeHandler?(
                        ReaderNavigationVisibilityChange(
                            shouldHide: shouldHide,
                            reason: nil,
                            source: source,
                            direction: direction
                        )
                    )
                    lastNavigationVisibilityEvent = .init(
                        timestamp: Date(),
                        shouldHide: shouldHide,
                        source: source,
                        direction: direction
                    )
                    return
                }
                if !shouldHide,
                   source?.contains("page-turn") == true,
                   direction != "backward" {
                    navigationVisibilityWillChangeHandler?(
                        ReaderNavigationVisibilityChange(
                            shouldHide: shouldHide,
                            reason: nil,
                            source: source,
                            direction: direction
                        )
                    )
                    lastNavigationVisibilityEvent = .init(
                        timestamp: Date(),
                        shouldHide: shouldHide,
                        source: source,
                        direction: direction
                    )
                    return
                }
                setHideNavigationDueToScroll(
                    shouldHide,
                    reason: nil,
                    source: source,
                    direction: direction
                )
                lastNavigationVisibilityEvent = .init(
                    timestamp: Date(),
                    shouldHide: shouldHide,
                    source: source,
                    direction: direction
                )
            }),
            ("readabilityFramePing", { @MainActor [weak self] message in
                guard let self else { return }
                guard let uuid = (message.body as? [String: String])?["uuid"], let windowURLRaw = (message.body as? [String: String])?["windowURL"] as? String, let windowURL = URL(string: windowURLRaw) else {
                    debugPrint("Unexpectedly received readableFramePing message without valid parameters", message.body as? [String: String])
                    return
                }
                guard !windowURL.isNativeReaderView,
                      let receipt = captureDocumentMutationReceipt(
                        binding: message.javaScriptBindingToken, expectedURL: windowURL
                      ), let content = try? await contentForWindowURL(windowURL, source: "readabilityFramePing"),
                      receipt.isCurrent(), !content.isInvalidated,
                      readerViewModel.scriptCaller === receipt.caller else { return }
                let previousFrame = receipt.caller.frame(forUUID: uuid)
                let frameIdentityChanged = previousFrame == nil
                    || previousFrame?.isMainFrame != message.frameInfo.isMainFrame
                    || previousFrame?.request.url != message.frameInfo.request.url
                let registrationChanged = receipt.caller.addMultiTargetFrame(message.frameInfo, uuid: uuid)
                if registrationChanged && frameIdentityChanged {
                    readerViewModel.refreshSettingsInWebView(
                        content: content, reason: "readability-frame-ping",
                        documentIsCurrent: receipt.isCurrent
                    )
                }
            }),
            ("readabilityModeUnavailable", { @MainActor [weak self] message in
                guard let self else { return }
                guard let result = ReaderModeUnavailableMessage(fromMessage: message) else {
                    return
                }
                // TODO: Reuse guard code across this and readabilityParsed
                guard let url = result.windowURL,
                      url == readerViewModel.state.pageURL else {
                    return
                }
                guard let receipt = captureDocumentMutationReceipt(
                    binding: message.javaScriptBindingToken, expectedURL: url
                ) else { return }
                let caller = receipt.caller
                let receiptBinding = receipt.binding
                let permitsMutation = receipt.permitsMutation
                let receiptIsCurrent = receipt.isCurrent
                guard readabilityMessageCanRepresentTopLevelDocument(
                    pageURL: result.pageURL,
                    windowURL: result.windowURL,
                    isMainFrame: message.frameInfo.isMainFrame
                ), ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                    claimedURL: result.windowURL,
                    frameMainDocumentURL: message.frameInfo.request.mainDocumentURL,
                    frameRequestURL: message.frameInfo.request.url,
                    currentPageURL: readerViewModel.state.pageURL,
                    requiresMainFrame: false,
                    isMainFrame: message.frameInfo.isMainFrame
                ) else {
                    return
                }
                if ReaderHTTPErrorRecoveryPolicy.shouldPreserveReaderState(
                    isMainFrame: message.frameInfo.isMainFrame,
                    statusCode: readerViewModel.state.mainFrameHTTPStatusCode
                ) {
                    return
                }
                if readerModeViewModel.isReaderModeLoading || readerModeViewModel.isReaderModeHandlingURL(url) {
                    return
                }
                guard let content = try? await contentForWindowURL(url, source: "readabilityModeUnavailable") else {
                    return
                }
                guard receiptIsCurrent(), !content.isInvalidated else { return }
                if content.rssContainsFullContent && !content.isReaderModeByDefault {
                    try? await caller.evaluateJavaScript("""
                        if (document.body) {
                            document.body.dataset.mnbReaderModeAvailable = 'true';
                            document.body.dataset.mnbReaderModeAvailableConfidently = 'true';
                            document.body.dataset.mnbReaderModeAvailableFor = window.location.href;
                            document.body.dataset.isNextLoadInReaderMode = 'false';
                        }
                        """, requiring: receiptBinding)
                    guard receiptIsCurrent() else { return }
                    try? await ReaderContentLoader.updateContent(
                        url: url, skipFeedEntries: true, permitsCommit: permitsMutation
                    ) { object in
                        Self.updateReaderModeAvailability(of: object, available: true, hideOffer: true)
                    }
                    return
                }
                if !message.frameInfo.isMainFrame, readerModeViewModel.readabilityContent != nil, readerModeViewModel.readabilityContainerFrameInfo != message.frameInfo {
                    // Don't override a parent window readability result.
                    return
                }
                guard !url.isReaderURLLoaderURL else { return }

                guard receiptIsCurrent() else { return }
                try? await caller.evaluateJavaScript("""
                        if (document.body) {
                            document.body.dataset.isNextLoadInReaderMode = 'false';
                        }
                        """, requiring: receiptBinding)
                
                guard receiptIsCurrent() else { return }
                if readerModeViewModel.isReaderMode {
                    readerModeViewModel.isReaderMode = false
                }
                
                do {
                    guard receiptIsCurrent() else { return }
                    try await ReaderContentLoader.updateContent(
                        url: url, skipFeedEntries: true, permitsCommit: permitsMutation
                    ) { object in
                        Self.updateReaderModeAvailability(of: object, available: false)
                    }
                    
                    guard receiptIsCurrent() else { return }
                    try await { @RealmBackgroundActor in
                        guard permitsMutation() else { return }
                        try await HistoryRecord.refreshDemotedStatus(forURL: url)
                    }()
                } catch {
                    print(error)
                }
            }),
            ("readabilityParsed", { @MainActor [weak self] message in
                guard let self else { return }
                guard let result = ReadabilityParsedMessage(fromMessage: message) else {
                    return
                }
                guard let url = result.windowURL,
                      url == readerViewModel.state.pageURL else {
                    return
                }
                guard let receipt = captureDocumentMutationReceipt(
                    binding: message.javaScriptBindingToken, expectedURL: url
                ) else { return }
                let caller = receipt.caller
                let receiptBinding = receipt.binding
                let permitsMutation = receipt.permitsMutation
                let receiptIsCurrent = receipt.isCurrent
                guard readabilityMessageCanRepresentTopLevelDocument(
                    pageURL: result.pageURL,
                    windowURL: result.windowURL,
                    isMainFrame: message.frameInfo.isMainFrame
                ), ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                    claimedURL: result.windowURL,
                    frameMainDocumentURL: message.frameInfo.request.mainDocumentURL,
                    frameRequestURL: message.frameInfo.request.url,
                    currentPageURL: readerViewModel.state.pageURL,
                    requiresMainFrame: false,
                    isMainFrame: message.frameInfo.isMainFrame
                ) else {
                    return
                }
                if ReaderHTTPErrorRecoveryPolicy.shouldPreserveReaderState(
                    isMainFrame: message.frameInfo.isMainFrame,
                    statusCode: readerViewModel.state.mainFrameHTTPStatusCode
                ) {
                    return
                }
                if !message.frameInfo.isMainFrame, readerModeViewModel.readabilityContent != nil, readerModeViewModel.readabilityContainerFrameInfo != message.frameInfo {
                    // Don't override a parent window readability result.
                    return
                }
                guard receiptIsCurrent() else { return }
                guard let content = try? await contentForWindowURL(url, source: "readabilityParsed"),
                      receiptIsCurrent(), !content.isInvalidated else { return }
                guard !result.outputHTML.isEmpty else {
                    if content.rssContainsFullContent && !content.isReaderModeByDefault {
                        guard receiptIsCurrent() else { return }
                        try? await ReaderContentLoader.updateContent(
                            url: url, skipFeedEntries: true, permitsCommit: permitsMutation
                        ) { object in
                            Self.updateReaderModeAvailability(of: object, available: true, hideOffer: true)
                        }
                        return
                    }
                    guard receiptIsCurrent() else { return }
                    try? await ReaderContentLoader.updateContent(
                        url: url, skipFeedEntries: true, permitsCommit: permitsMutation
                    ) { object in
                        Self.updateReaderModeAvailability(of: object, available: false)
                    }
                    return
                }
                
                guard !url.isNativeReaderView else { return }
                let hasParsedPublicationDate = result.outputHTML.contains("id=\"reader-publication-date\"")
                let publicationDateFallback: String?
                if hasParsedPublicationDate {
                    publicationDateFallback = nil
                } else if let loader = readerModeViewModel.readerPublicationDateLoader {
                    publicationDateFallback = await loader(url)
                } else {
                    publicationDateFallback = await readerContentPublicationDateFallback(for: content)
                }
                guard receiptIsCurrent(), !content.isInvalidated else { return }
                let resolvedOutputHTML = publicationDateFallback.map {
                    buildCanonicalReadabilityHTML(
                        title: result.title,
                        byline: result.byline,
                        publishedTime: $0,
                        content: result.content,
                        contentURL: content.url
                    )
                } ?? result.outputHTML
                if publicationDateFallback != nil {
                }
                let shouldPreserveFullContentOriginal = content.rssContainsFullContent && !content.isReaderModeByDefault
                if shouldPreserveFullContentOriginal {
                    readerModeViewModel.readabilityContent = nil
                    readerModeViewModel.readabilityContainerSelector = nil
                    readerModeViewModel.readabilityContainerFrameInfo = nil
                } else {
                    readerModeViewModel.readabilityContent = resolvedOutputHTML
                    readerModeViewModel.readabilityContainerSelector = result.readabilityContainerSelector
                    readerModeViewModel.readabilityContainerFrameInfo = message.frameInfo
                }
                if !shouldPreserveFullContentOriginal && (content.isReaderModeByDefault || forceReaderModeWhenAvailable) {
                    readerModeViewModel.showReaderView(
                        readerContent: readerContent,
                        scriptCaller: scriptCaller
                    )
                } else if resolvedOutputHTML.lazy.filter({ String($0).hasKanji || String($0).hasKana }).prefix(51).count > 50 {
                    try? await caller.evaluateJavaScript("""
                        if (document.body) {
                            document.body.dataset.mnbReaderModeAvailableConfidently = 'true';
                            document.body.dataset.isNextLoadInReaderMode = 'false';
                        }
                        """, requiring: receiptBinding)
                } else {
                    try? await caller.evaluateJavaScript("""
                        if (document.body) {
                            document.body.dataset.isNextLoadInReaderMode = 'false';
                        }
                        """, requiring: receiptBinding)
                }
                
                do {
                    guard receiptIsCurrent() else { return }
                    try await ReaderContentLoader.updateContent(
                        url: url, skipFeedEntries: true, permitsCommit: permitsMutation
                    ) { object in
                        Self.updateReaderModeAvailability(
                            of: object, available: true, hideOffer: shouldPreserveFullContentOriginal
                        )
                    }
                    guard receiptIsCurrent() else { return }
                    await readerContent.validCachedContent?.realm?.asyncRefresh()
                    guard receiptIsCurrent() else { return }
                    if let observedObject = readerContent.validCachedContent as? Bookmark,
                       observedObject.url.matchesReaderURL(url),
                       !observedObject.isReaderModeAvailable
                           || (shouldPreserveFullContentOriginal && !observedObject.isReaderModeOfferHidden),
                       let observedRealm = observedObject.realm {
                        try await observedRealm.asyncWritePreservingOwnership {
                            guard permitsMutation(), !observedObject.isInvalidated,
                                  !observedObject.isDeleted, observedObject.url.matchesReaderURL(url) else { return }
                            if Self.updateReaderModeAvailability(
                                of: observedObject, available: true, hideOffer: shouldPreserveFullContentOriginal
                            ) {
                                try observedObject.refreshChangeMetadataThrowing(explicitlyModified: true)
                            }
                            guard permitsMutation() else { throw CancellationError() }
                        }
                    }

                    guard receiptIsCurrent() else { return }
                    try await { @RealmBackgroundActor in
                        guard permitsMutation() else { return }
                        try await HistoryRecord.refreshDemotedStatus(forURL: url)
                    }()
                } catch {
                    print(error)
                }
                guard receiptIsCurrent() else { return }
                await readerContent.validCachedContent?.realm?.asyncRefresh()
                guard receiptIsCurrent() else { return }
                readerContent.refreshObservedContentState()
            }),
            ("showOriginal", { @MainActor [weak self] message in
                guard let self, let binding = message.javaScriptBindingToken else { return }
                do {
                    try await showOriginal(requiring: binding)
                } catch is CancellationError {
                    return
                } catch {
                    print(error)
                }
            }),
            //            "youtubeCaptions": { message in
            //                Task { @MainActor in
            //                    guard let result = YoutubeCaptionsMessage(fromMessage: message) else { return }
            //                    debugPrint(result)
            //                }
            //            },
            ("pageMetadataUpdated", { @MainActor [weak self] message in
                guard let self else { return }
                do {
                    guard let result = PageMetadataUpdatedMessage(fromMessage: message) else { return }
                    guard ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                        claimedURL: result.url,
                        frameMainDocumentURL: message.frameInfo.request.mainDocumentURL,
                        frameRequestURL: message.frameInfo.request.url,
                        currentPageURL: readerViewModel.state.pageURL,
                        requiresMainFrame: true,
                        isMainFrame: message.isMainFrame
                    ), let expectedURL = result.url,
                       let receipt = captureDocumentMutationReceipt(
                           binding: message.javaScriptBindingToken, expectedURL: expectedURL
                       ) else { return }
                    try await readerViewModel.pageMetadataUpdated(
                        title: result.title,
                        author: result.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : result.author,
                        expectedDocumentURL: expectedURL,
                        permitsCommit: receipt.permitsMutation
                    )
                } catch is CancellationError {
                    return
                } catch {
                    print(error)
                }
            }),
            ("imageUpdated", { @MainActor [weak self] message in
                guard let self else { return }
                do {
                    guard let result = ImageUpdatedMessage(fromMessage: message) else { return }
                    guard let url = result.mainDocumentURL,
                          ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                            claimedURL: url,
                            frameMainDocumentURL: message.frameInfo.request.mainDocumentURL,
                            frameRequestURL: message.frameInfo.request.url,
                            currentPageURL: readerViewModel.state.pageURL,
                            requiresMainFrame: false,
                            isMainFrame: message.isMainFrame
                          ),
                          let receipt = captureDocumentMutationReceipt(
                            binding: message.javaScriptBindingToken, expectedURL: url
                          ) else { return }
                    try await ReaderContentLoader.updateContent(
                        url: url, permitsCommit: receipt.permitsMutation, publicationFence: receipt.publicationFence,
                        shouldVisit: { $0.imageUrl != result.newImageURL },
                        matchesSnapshot: { $0.imageUrl == $1.imageUrl }
                    ) { content in
                        guard content.imageUrl != result.newImageURL else { return false }
                        content.imageUrl = result.newImageURL
                        return true
                    }
                    guard receipt.isCurrent() else { return }
                    await readerContent.validCachedContent?.realm?.asyncRefresh()
                } catch is CancellationError {
                    return
                } catch {
                    print(error)
                }
            }),
            ("ebookViewerInitialized", { @MainActor [weak self] message in
                guard let self, message.isMainFrame else { return }
                // Use the framework's immutable receipt, never the current
                // document sampled after acknowledgment or package discovery.
                let receiptBinding = message.javaScriptBindingToken
                let stateURL = readerViewModel.state.pageURL
                let url = stateURL.isEBookURL ? stateURL : readerContent.pageURL
                guard url.isEBookURL,
                      let scheme = url.scheme,
                      scheme == "ebook" || scheme == "ebook-url",
                      let receiptURL = message.requestURL ?? message.mainDocumentURL,
                      urlsMatchIgnoringFragment(
                        ReaderContentLoader.getContentURL(fromLoaderURL: receiptURL) ?? receiptURL,
                        ReaderContentLoader.getContentURL(fromLoaderURL: url) ?? url
                      ) else { return }
                let loaderURL = url
                let openingPreparer = ebookOpeningPreparer
                let caller = scriptCaller
                let attempts = ebookInitializationAttempts
                guard !Task.isCancelled, let receiptBinding,
                      caller.currentJavaScriptBindingToken == receiptBinding,
                      let hostID = (message.body as? [String: Any])?["hostID"] as? String,
                      let attempt = attempts.accept(binding: receiptBinding, hostID: hostID) else { return }
                var succeeded = false
                var dispatchedViewerLoad = false
                var initialSectionPrewarmTask: Task<Void, Never>?
                defer {
                    if !succeeded { initialSectionPrewarmTask?.cancel() }
                    attempts.finish(attempt, succeeded: succeeded)
                }
                do {
                    try await ReaderEBookInitialization.perform(
                        receiptBinding: receiptBinding,
                        currentBinding: { caller.currentJavaScriptBindingToken },
                        isCurrentAttempt: { attempts.isCurrent(attempt) },
                        registerFrame: { _ in
                            self.registerEbookViewerFrame(message.frameInfo)
                        },
                        acknowledge: { bindingToken in
                            let acknowledged = try await caller.evaluateJavaScript(
                                "return window.manabiMarkEbookViewerInitializedAck?.(hostID)",
                                arguments: ["hostID": hostID],
                                in: message.frameInfo,
                                requiring: bindingToken
                            )
                            guard acknowledged as? Bool == true else { throw CancellationError() }
                        },
                        prepare: { bindingToken -> ReaderEBookPreparedOpen? in
                            try await openingPreparer?(loaderURL, bindingToken)
                        },
                        restore: { bindingToken -> ReaderContentEbookInitialRestore? in
                            try await ReaderEBookOpeningDocumentContext
                                .$javaScriptBindingToken.withValue(bindingToken) {
                                    try await ReaderContentReadingProgressLoader
                                        .ebookInitialRestoreLoader?(url)
                                }
                        },
                        publish: { bindingToken, preparedOpen, initialRestore in
                            let defaults = UserDefaults.standard
                            let readerFontSize = defaults.object(forKey: "readerFontSize") as? Double ?? 16
                            let writingDirection = EBookWritingDirectionPreference.resolvedRawValue(
                                for: loaderURL,
                                in: defaults
                            )
                            let readerPresentationState: [String: any Sendable] = [
                                "colorScheme": self.colorScheme == .dark ? "dark" : "light",
                                "lightModeTheme": defaults.string(forKey: "lightModeTheme") ?? "white",
                                "darkModeTheme": defaults.string(forKey: "darkModeTheme") ?? "black",
                                "readerFontSize": readerFontSize,
                                "readerContentRTSize": readerFontSize * 0.46,
                                "readerBoldText": defaults.object(forKey: "readerBoldText") as? Bool ?? false,
                                "maxWidthOverride": readerAdaptiveMaxWidthOverrideCSSValue(
                                    readerFontSize: readerFontSize
                                ),
                                "writingDirection": writingDirection,
                            ]
                            var loadArguments: [String: any Sendable] = [
                                "url": loaderURL.absoluteString,
                                "layoutMode": defaults.string(forKey: "ebookViewerLayout") ?? "paginated",
                                "pageTurnStyle": defaults.string(forKey: "ebookPageTurnStyle") ?? "slide",
                                "readerPresentationState": readerPresentationState,
                                "packageSessionID":
                                    preparedOpen?.packageSessionID ?? NSNull(),
                            ]
                            let initialRestoreRequest = ReaderEBookInitialRestoreBridgeRequest(
                                restore: initialRestore
                            )
                            loadArguments["initialRestore"] =
                                initialRestoreRequest?.javaScriptArgument ?? NSNull()
                            if let packageSessionID = preparedOpen?.packageSessionID {
                                initialSectionPrewarmTask = self.readerModeViewModel.ebookInitialSectionPrewarmer?(
                                    loaderURL,
                                    packageSessionID,
                                    initialRestore
                                )
                                if let nativeBootstrap = await self.readerModeViewModel.ebookNativeBootstrapProvider?(
                                    loaderURL,
                                    packageSessionID,
                                    initialRestore
                                ) {
                                    loadArguments["nativeBootstrap"] = nativeBootstrap
                                }
                            }
                            dispatchedViewerLoad = true
                            let ready = try await caller.evaluateJavaScript(
                                ReaderEBookInitialization.loadViewerScript,
                                arguments: loadArguments,
                                in: message.frameInfo,
                                requiring: bindingToken
                            )
                            guard ready as? Bool == true else {
                                throw ReaderEBookInitialization.LoadError.viewerDidNotOpen
                            }
                        },
                        didFinish: { preparedOpen, outcome in
                            if case .success = outcome { succeeded = true }
                            preparedOpen?.finishInitialization(outcome)
                        }
                    )
                } catch is CancellationError {
                    // Navigation, owner revocation and parent cancellation are
                    // expected terminal outcomes. Do not launch detached retry.
                } catch {
                    // A failed preparation never reaches the viewer's terminal callback.
                    // After dispatch, only the owning JS load can release its cover.
                    if !dispatchedViewerLoad, !Task.isCancelled, attempts.isCurrent(attempt),
                       caller.currentJavaScriptBindingToken == receiptBinding,
                       !readerViewModel.ebookViewerIsLoading,
                       (readerViewModel.state.pageURL.isEBookURL
                           ? readerViewModel.state.pageURL : readerContent.pageURL) == loaderURL {
                        readerViewModel.setEbookViewerIsLoading(false)
                    }
                    Logger.shared.logger.error(
                        "Ebook viewer load failed for \(loaderURL.absoluteString): \(String(describing: error))"
                    )
                }
            }),
            ("updateReadingProgress", { @MainActor [weak self] message in
                guard let self else { return }
                guard let result = FractionalCompletionMessage(fromMessage: message) else { return }
                handleNavigationVisibility(for: result)
            }),
            (ReaderWebMediaBridge.messageHandlerName, { @MainActor [weak self] message in
                guard let self, let event = ReaderWebMediaBridge.decode(message: message) else { return }
                switch event {
                case .readyState: break
                case .media(let info):
                    ReaderWebMediaBridge.postCandidateUpdate(info, message: message, scriptCaller: scriptCaller, currentPageURL: readerViewModel.state.pageURL, contentLanguageIdentifier: mediaLanguageIdentifier)
                case .playback(let event):
                    ReaderWebMediaBridge.postPlaybackUpdate(event, message: message, scriptCaller: scriptCaller, currentPageURL: readerViewModel.state.pageURL, contentLanguageIdentifier: mediaLanguageIdentifier)
                }
            }),
            ("videoStatus", { @MainActor [weak self] message in
                guard let self else { return }
                ReaderWebMediaBridge.postExternalSubtitlesUpdate(from: message, scriptCaller: scriptCaller, currentPageURL: readerViewModel.state.pageURL, contentLanguageIdentifier: mediaLanguageIdentifier)
            })
        ])
        .requiringTrustedUserAction("showOriginal")
    }()
    
    init(
        forceReaderModeWhenAvailable: Bool,
        scriptCaller: WebViewScriptCaller,
        readerViewModel: ReaderViewModel,
        readerModeViewModel: ReaderModeViewModel,
        readerContent: ReaderContent,
        navigator: WebViewNavigator,
        hideNavigationDueToScroll: Binding<Bool>,
        showOriginalWillBeginHandler: ReaderShowOriginalWillBeginHandler?,
        navigationVisibilityWillChangeHandler: ReaderNavigationVisibilityWillChangeHandler?,
        ebookOpeningPreparer: ReaderEBookOpeningPreparer? = nil,
        colorScheme: ColorScheme,
        mediaLanguageIdentifier: String? = nil
    ) {
        self.forceReaderModeWhenAvailable = forceReaderModeWhenAvailable
        self.scriptCaller = scriptCaller
        self.readerViewModel = readerViewModel
        self.readerModeViewModel = readerModeViewModel
        self.readerContent = readerContent
        self.navigator = navigator
        self.hideNavigationDueToScroll = hideNavigationDueToScroll
        self.showOriginalWillBeginHandler = showOriginalWillBeginHandler
        self.navigationVisibilityWillChangeHandler = navigationVisibilityWillChangeHandler
        self.ebookOpeningPreparer = ebookOpeningPreparer
        self.colorScheme = colorScheme
        self.mediaLanguageIdentifier = mediaLanguageIdentifier
    }

    func update(
        forceReaderModeWhenAvailable: Bool,
        scriptCaller: WebViewScriptCaller,
        readerViewModel: ReaderViewModel,
        readerModeViewModel: ReaderModeViewModel,
        readerContent: ReaderContent,
        navigator: WebViewNavigator,
        hideNavigationDueToScroll: Binding<Bool>,
        showOriginalWillBeginHandler: ReaderShowOriginalWillBeginHandler?,
        navigationVisibilityWillChangeHandler: ReaderNavigationVisibilityWillChangeHandler?,
        ebookOpeningPreparer: ReaderEBookOpeningPreparer?,
        colorScheme: ColorScheme,
        mediaLanguageIdentifier: String? = nil
    ) {
        let didReplaceOwner = self.scriptCaller !== scriptCaller || self.readerContent !== readerContent
            || self.readerViewModel !== readerViewModel || self.readerModeViewModel !== readerModeViewModel
            || self.navigator !== navigator
        if didReplaceOwner {
            lastNavigationVisibilityEvent = nil
            lastEBookVisibilitySequence = nil
            lastNonEBookReaderProgress = nil
            readabilityOwnerLifetime.withdraw()
            readabilityOwnerLifetime = ReaderReadabilityOwnerLifetime()
            ebookInitializationAttempts.invalidate()
            automaticReadabilityTask?.cancel()
            automaticReadabilityTask = nil
        }
        self.forceReaderModeWhenAvailable = forceReaderModeWhenAvailable
        self.scriptCaller = scriptCaller
        self.readerViewModel = readerViewModel
        self.readerModeViewModel = readerModeViewModel
        self.readerContent = readerContent
        self.navigator = navigator
        self.hideNavigationDueToScroll = hideNavigationDueToScroll
        self.showOriginalWillBeginHandler = showOriginalWillBeginHandler
        self.navigationVisibilityWillChangeHandler = navigationVisibilityWillChangeHandler
        self.ebookOpeningPreparer = ebookOpeningPreparer
        self.colorScheme = colorScheme
        self.mediaLanguageIdentifier = mediaLanguageIdentifier
        if didReplaceOwner { objectWillChange.send() }
    }
    
    // MARK: Readability
    
    @MainActor
    func showOriginal(requiring binding: WebViewScriptCaller.JavaScriptBindingToken) async throws {
        try Task.checkCancellation()
        let readerContent = self.readerContent
        let scriptCaller = self.scriptCaller
        let readerViewModel = self.readerViewModel
        let readerModeViewModel = self.readerModeViewModel
        let navigator = self.navigator
        let willBegin = self.showOriginalWillBeginHandler
        let pageURL = readerContent.pageURL
        let selectionIsCurrent = readerContent.makeSelectionCommitFence(
            requiring: readerContent.currentSelectionID
        )
        let content = readerContent.validCachedContent
        // An invalidated managed row cannot provide its URL, flags or Realm.
        guard readerContent.content == nil || content != nil else { throw CancellationError() }
        let contentURL = content?.url
            ?? ReaderContentLoader.getContentURL(fromLoaderURL: pageURL)
            ?? pageURL
        let contentRealm = content?.realm
        let processingAccount = readerModeViewModel.readerAccountSessionAccess.map(ReaderModeProcessingAccount.init(access:))
        let ownerLifetime = readabilityOwnerLifetime
        guard let bindingIsCurrent = scriptCaller.makeJavaScriptBindingCommitFence(requiring: binding) else {
            throw CancellationError()
        }
        let permitsCommit: @Sendable () -> Bool = {
            ownerLifetime.permitsCommit() && selectionIsCurrent() && bindingIsCurrent()
                && processingAccount?.isCurrent != false
        }
        @MainActor func requireCurrentAction() throws {
            try Task.checkCancellation()
            guard self.readerContent === readerContent,
                  self.scriptCaller === scriptCaller,
                  self.readerViewModel === readerViewModel,
                  self.readerModeViewModel === readerModeViewModel,
                  self.navigator === navigator,
                  readerModeViewModel.readerAccountSessionAccess?.snapshot == processingAccount?.snapshot,
                  readerModeViewModel.readerAccountSessionAccess?.boundaryID == processingAccount?.access.boundaryID,
                  permitsCommit(),
                  readerContent.pageURL.matchesReaderURL(pageURL),
                  scriptCaller.currentJavaScriptBindingToken == binding else {
                throw CancellationError()
            }
            let currentContent = readerContent.validCachedContent
            if let content {
                guard let currentContent, currentContent === content else { throw CancellationError() }
            } else {
                guard readerContent.content == nil else { throw CancellationError() }
            }
        }
        try requireCurrentAction()
        let hasCapturedReadabilityContent =
            readerModeViewModel.readabilityContent?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let shouldRestoreStoredFullContent = content?.rssContainsFullContent == true
        if shouldRestoreStoredFullContent {
            readerModeViewModel.readabilityContent = nil
            try requireCurrentAction()
            readerModeViewModel.readabilityContainerSelector = nil
            try requireCurrentAction()
            readerModeViewModel.readabilityContainerFrameInfo = nil
            try requireCurrentAction()
        }
        try requireCurrentAction()
        await willBegin?(contentURL, pageURL)
        try requireCurrentAction()
        try await ReaderContentLoader.updateContent(
            url: contentURL,
            skipFeedEntries: true,
            account: processingAccount.map { (access: $0.access, snapshot: $0.snapshot) },
            permitsCommit: permitsCommit
        ) { object in
            let update = ReaderHTTPErrorRecoveryPolicy.showOriginalFlagUpdate(
                currentFlags: ReaderHTTPErrorRecoveryPolicy.ReaderModeFlags(
                    isReaderModeByDefault: object.isReaderModeByDefault,
                    isReaderModeAvailable: object.isReaderModeAvailable,
                    isReaderModeOfferHidden: object.isReaderModeOfferHidden
                ),
                hasCapturedReadabilityContent: hasCapturedReadabilityContent,
                hasStoredFullContent: object.rssContainsFullContent
            )
            guard update.didChange else { return false }
            let previousDefault = object.isReaderModeByDefault
            if previousDefault != update.flags.isReaderModeByDefault {
                object.isReaderModeByDefault = update.flags.isReaderModeByDefault
            }
            let availabilityNeedsSync = Self.updateReaderModeAvailability(
                of: object,
                available: update.flags.isReaderModeAvailable,
                hideOffer: update.flags.isReaderModeOfferHidden
            )
            return object.isReaderModeByDefault != previousDefault || availabilityNeedsSync
        }
        try requireCurrentAction()
        await contentRealm?.asyncRefresh()
        try requireCurrentAction()
        navigator.reload()
    }

    private func setHideNavigationDueToScroll(
        _ shouldHide: Bool,
        reason: String? = nil,
        source: String? = nil,
        direction: String? = nil
    ) {
        let previousValue = hideNavigationDueToScroll.wrappedValue
        let isPageTurnVisibilityChange = source?.contains("page-turn") == true
        guard previousValue != shouldHide else {
            if isPageTurnVisibilityChange {
                navigationVisibilityWillChangeHandler?(
                    ReaderNavigationVisibilityChange(
                        shouldHide: shouldHide,
                        reason: reason,
                        source: source,
                        direction: direction
                    )
                )
            }
            return
        }
        navigationVisibilityWillChangeHandler?(
            ReaderNavigationVisibilityChange(
                shouldHide: shouldHide,
                reason: reason,
                source: source,
                direction: direction
            )
        )
        if isPageTurnVisibilityChange {
            hideNavigationDueToScroll.wrappedValue = shouldHide
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                hideNavigationDueToScroll.wrappedValue = shouldHide
            }
        }
    }

    func updateNonEBookNavigationVisibility(url: URL, fractionalCompletion: Float) {
        let previousProgress = lastNonEBookReaderProgress
        lastNonEBookReaderProgress = (url, fractionalCompletion)
        // Restoration advances the baseline before the article owns scrolling.
        guard !readerContent.isReaderProvisionallyNavigating,
              !readerContent.isRenderingReaderHTML,
              !readerModeViewModel.isReaderModeLoading,
              let previousProgress,
              previousProgress.url == url,
              previousProgress.fractionalCompletion != fractionalCompletion else { return }
        let isForwardProgress = fractionalCompletion > previousProgress.fractionalCompletion
        setHideNavigationDueToScroll(
            isForwardProgress,
            reason: "live-scroll",
            source: "updateReadingProgress",
            direction: isForwardProgress ? "forward" : "backward"
        )
    }

    private func handleNavigationVisibility(for result: FractionalCompletionMessage) {
        let normalizedReason = result.reason.lowercased()
        let messageURL = result.mainDocumentURL ?? readerContent.pageURL
        let isEBookProgressMessage = messageURL.isEBookURL || readerContent.pageURL.isEBookURL
        if !isEBookProgressMessage,
           normalizedReason == "navigation" {
            lastNonEBookReaderProgress = (messageURL, result.fractionalCompletion)
            return
        }
        if !isEBookProgressMessage,
           normalizedReason == "live-scroll" {
            updateNonEBookNavigationVisibility(url: messageURL, fractionalCompletion: result.fractionalCompletion)
            return
        }
        if ["navigation", "selection", "live-scroll"].contains(normalizedReason) {
            let recentPageMotionHide = lastNavigationVisibilityEvent.flatMap { event -> (age: TimeInterval, source: String?, direction: String?)? in
                let isPageMotion =
                    event.source?.contains("page-turn") == true
                    || event.source?.contains("relocate") == true
                    || event.source?.contains("goTo") == true
                guard event.shouldHide, isPageMotion else { return nil }
                return (Date().timeIntervalSince(event.timestamp), event.source, event.direction)
            }
            if normalizedReason == "navigation",
               hideNavigationDueToScroll.wrappedValue,
               let recentPageMotionHide,
               recentPageMotionHide.age >= 0,
               recentPageMotionHide.age < 5.0 {
                return
            }
            setHideNavigationDueToScroll(
                false,
                reason: normalizedReason,
                source: "updateReadingProgress",
                direction: nil
            )
        }
    }
}

internal struct ReaderMessageHandlersViewModifier: ViewModifier {
    var forceReaderModeWhenAvailable = false
    var hideNavigationDueToScroll: Binding<Bool> = .constant(false)
    
    @AppStorage("ebookViewerLayout") internal var ebookViewerLayout = "paginated"
    
    @EnvironmentObject internal var scriptCaller: WebViewScriptCaller
    @EnvironmentObject internal var readerViewModel: ReaderViewModel
    @EnvironmentObject internal var readerModeViewModel: ReaderModeViewModel
    @EnvironmentObject internal var readerContent: ReaderContent
    @Environment(\.webViewMessageHandlers) internal var webViewMessageHandlers
    @Environment(\.webViewNavigator) internal var navigator: WebViewNavigator
    @Environment(\.readerShowOriginalWillBeginHandler) internal var showOriginalWillBeginHandler
    @Environment(\.readerNavigationVisibilityWillChangeHandler) internal var navigationVisibilityWillChangeHandler
    @Environment(\.readerEBookOpeningPreparer) internal var ebookOpeningPreparer
    @Environment(\.colorScheme) internal var colorScheme
    @Environment(\.readerMediaLanguageIdentifier) internal var mediaLanguageIdentifier
    
    func body(content: Content) -> some View {
        ReaderMessageHandlersInstaller(
            content: content,
            forceReaderModeWhenAvailable: forceReaderModeWhenAvailable,
            scriptCaller: scriptCaller,
            readerViewModel: readerViewModel,
            readerModeViewModel: readerModeViewModel,
            readerContent: readerContent,
            navigator: navigator,
            hideNavigationDueToScroll: hideNavigationDueToScroll,
            showOriginalWillBeginHandler: showOriginalWillBeginHandler,
            navigationVisibilityWillChangeHandler: navigationVisibilityWillChangeHandler,
            ebookOpeningPreparer: ebookOpeningPreparer,
            colorScheme: colorScheme,
            mediaLanguageIdentifier: mediaLanguageIdentifier,
            webViewMessageHandlers: webViewMessageHandlers
        )
    }
}

@MainActor
private struct ReaderMessageHandlersInstaller<Content: View>: View {
    let content: Content
    var forceReaderModeWhenAvailable: Bool
    @ObservedObject var scriptCaller: WebViewScriptCaller
    @ObservedObject var readerViewModel: ReaderViewModel
    var readerModeViewModel: ReaderModeViewModel
    var readerContent: ReaderContent
    var navigator: WebViewNavigator
    var hideNavigationDueToScroll: Binding<Bool>
    var showOriginalWillBeginHandler: ReaderShowOriginalWillBeginHandler?
    var navigationVisibilityWillChangeHandler: ReaderNavigationVisibilityWillChangeHandler?
    var ebookOpeningPreparer: ReaderEBookOpeningPreparer?
    var colorScheme: ColorScheme
    var mediaLanguageIdentifier: String?
    var webViewMessageHandlers: WebViewMessageHandlers

    @StateObject private var readerMessageHandlers: ReaderMessageHandlers
    @State private var lastPushedHideNavigationDueToScroll: Bool?
    @State private var lastPushedHideNavigationPageURL: URL?

    init(
        content: Content,
        forceReaderModeWhenAvailable: Bool,
        scriptCaller: WebViewScriptCaller,
        readerViewModel: ReaderViewModel,
        readerModeViewModel: ReaderModeViewModel,
        readerContent: ReaderContent,
        navigator: WebViewNavigator,
        hideNavigationDueToScroll: Binding<Bool>,
        showOriginalWillBeginHandler: ReaderShowOriginalWillBeginHandler?,
        navigationVisibilityWillChangeHandler: ReaderNavigationVisibilityWillChangeHandler?,
        ebookOpeningPreparer: ReaderEBookOpeningPreparer?,
        colorScheme: ColorScheme,
        mediaLanguageIdentifier: String?,
        webViewMessageHandlers: WebViewMessageHandlers
    ) {
        self.content = content
        self.forceReaderModeWhenAvailable = forceReaderModeWhenAvailable
        self.scriptCaller = scriptCaller
        self.readerViewModel = readerViewModel
        self.readerModeViewModel = readerModeViewModel
        self.readerContent = readerContent
        self.navigator = navigator
        self.hideNavigationDueToScroll = hideNavigationDueToScroll
        self.showOriginalWillBeginHandler = showOriginalWillBeginHandler
        self.navigationVisibilityWillChangeHandler = navigationVisibilityWillChangeHandler
        self.ebookOpeningPreparer = ebookOpeningPreparer
        self.colorScheme = colorScheme
        self.mediaLanguageIdentifier = mediaLanguageIdentifier
        self.webViewMessageHandlers = webViewMessageHandlers
        _readerMessageHandlers = StateObject(wrappedValue: ReaderMessageHandlers(
            forceReaderModeWhenAvailable: forceReaderModeWhenAvailable,
            scriptCaller: scriptCaller,
            readerViewModel: readerViewModel,
            readerModeViewModel: readerModeViewModel,
            readerContent: readerContent,
            navigator: navigator,
            hideNavigationDueToScroll: hideNavigationDueToScroll,
            showOriginalWillBeginHandler: showOriginalWillBeginHandler,
            navigationVisibilityWillChangeHandler: navigationVisibilityWillChangeHandler,
            ebookOpeningPreparer: ebookOpeningPreparer,
            colorScheme: colorScheme,
            mediaLanguageIdentifier: mediaLanguageIdentifier
        ))
    }

    private struct UpdateIdentity: Equatable {
        let forceReaderModeWhenAvailable: Bool
        let scriptCallerID: ObjectIdentifier
        let readerViewModelID: ObjectIdentifier
        let readerModeViewModelID: ObjectIdentifier
        let readerContentID: ObjectIdentifier
        let navigatorID: ObjectIdentifier
        let colorScheme: ColorScheme
        let mediaLanguageIdentifier: String?
        let ebookURL: URL?
        let ebookBinding: WebViewScriptCaller.JavaScriptBindingToken?
    }

    var body: some View {
        let _ = {
            readerMessageHandlers.hideNavigationDueToScroll = hideNavigationDueToScroll
            readerMessageHandlers.showOriginalWillBeginHandler = showOriginalWillBeginHandler
            readerMessageHandlers.navigationVisibilityWillChangeHandler = navigationVisibilityWillChangeHandler
            readerMessageHandlers.ebookOpeningPreparer = ebookOpeningPreparer
            readerMessageHandlers.colorScheme = colorScheme
            readerMessageHandlers.mediaLanguageIdentifier = mediaLanguageIdentifier
        }()
        let state = readerViewModel.state
        let isViewer = !state.isProvisionallyNavigating && state.pageURL.isEBookURL
            && (state.pageURL.scheme == "ebook" || state.pageURL.scheme == "ebook-url")
        let updateIdentity = UpdateIdentity(
            forceReaderModeWhenAvailable: forceReaderModeWhenAvailable,
            scriptCallerID: ObjectIdentifier(scriptCaller),
            readerViewModelID: ObjectIdentifier(readerViewModel),
            readerModeViewModelID: ObjectIdentifier(readerModeViewModel),
            readerContentID: ObjectIdentifier(readerContent),
            navigatorID: ObjectIdentifier(navigator),
            colorScheme: colorScheme,
            mediaLanguageIdentifier: mediaLanguageIdentifier,
            ebookURL: isViewer ? state.pageURL : nil,
            ebookBinding: isViewer && scriptCaller.hasAsyncCaller ? scriptCaller.currentJavaScriptBindingToken : nil
        )
        content
            .environment(\.webViewMessageHandlers, readerMessageHandlers.webViewMessageHandlers + webViewMessageHandlers)
            .task(id: updateIdentity) { @MainActor in
                guard !Task.isCancelled else { return }
                readerMessageHandlers.update(
                    forceReaderModeWhenAvailable: forceReaderModeWhenAvailable,
                    scriptCaller: scriptCaller,
                    readerViewModel: readerViewModel,
                    readerModeViewModel: readerModeViewModel,
                    readerContent: readerContent,
                    navigator: navigator,
                    hideNavigationDueToScroll: hideNavigationDueToScroll,
                    showOriginalWillBeginHandler: showOriginalWillBeginHandler,
                    navigationVisibilityWillChangeHandler: navigationVisibilityWillChangeHandler,
                    ebookOpeningPreparer: ebookOpeningPreparer,
                    colorScheme: colorScheme,
                    mediaLanguageIdentifier: mediaLanguageIdentifier
                )
                if let binding = updateIdentity.ebookBinding, let url = updateIdentity.ebookURL {
                    await readerMessageHandlers.announceEBookHostReady(binding: binding, url: url)
                }
            }
            .task(id: hideNavigationDueToScroll.wrappedValue) {
                await pushHideNavigationStateToWebView(reason: "binding", force: false)
            }
            .task(id: readerContent.pageURL) {
                await pushHideNavigationStateToWebView(reason: "pageURL", force: true)
            }
    }

    @MainActor
    private func pushHideNavigationStateToWebView(reason: String, force: Bool) async {
        let pageURL = readerContent.pageURL
        guard pageURL.isEBookURL, let binding = scriptCaller.currentJavaScriptBindingToken else { return }
        let shouldHide = hideNavigationDueToScroll.wrappedValue
        let visibilityID = readerViewModel.ebookWebNavigationVisibilityID(for: binding)
        if reason == "binding", !force, !shouldHide {
            await Task.yield()
            let settledPageURL = readerContent.pageURL
            let settledShouldHide = hideNavigationDueToScroll.wrappedValue
            if settledPageURL != pageURL || settledShouldHide != shouldHide {
                return
            }
        }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let lastNativeLookupTapAtMs = UserDefaults.standard.double(forKey: "MAY15LastNativeLookupTapAtMs")
        let nativeLookupTapAgeMs = lastNativeLookupTapAtMs > 0 ? nowMs - lastNativeLookupTapAtMs : nil
        let isRecentNativeLookupHide =
            reason == "binding"
            && shouldHide
            && lastNativeLookupTapAtMs > 0
            && nowMs - lastNativeLookupTapAtMs < 750
        if isRecentNativeLookupHide {
            return
        }
        do {
            try await scriptCaller.evaluateJavaScript(
                "return window.manabiSetHideNavigationDueToScroll?.(hidden, 'swift.bindingPush', visibilityID);",
                arguments: ["hidden": shouldHide, "visibilityID": (visibilityID as (any Sendable)?) ?? NSNull()],
                requiring: binding
            )
            lastPushedHideNavigationDueToScroll = shouldHide
            lastPushedHideNavigationPageURL = pageURL
        } catch {
            // Ignore boot timing races.
        }
    }
}
