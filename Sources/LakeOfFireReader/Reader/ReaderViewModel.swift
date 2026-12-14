import SwiftUI
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import SwiftUIWebView
import SwiftSoup
import RealmSwift
import Combine
import RealmSwiftGaps
import WebKit

let readerViewModelQueue = DispatchQueue(label: "ReaderViewModelQueue")



@MainActor
public class ReaderViewModel: NSObject, ObservableObject {
    private final class CurrentDocumentStateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pageURL: URL = WebViewState.empty.pageURL
        private var mainFrameHTTPStatusCode: Int?

        func update(pageURL: URL, mainFrameHTTPStatusCode: Int?) {
            lock.lock()
            self.pageURL = pageURL
            self.mainFrameHTTPStatusCode = mainFrameHTTPStatusCode
            lock.unlock()
        }

        func snapshot() -> (pageURL: URL, mainFrameHTTPStatusCode: Int?) {
            lock.lock()
            defer { lock.unlock() }
            return (pageURL, mainFrameHTTPStatusCode)
        }
    }

    private static var inFlightContentTasks: [String: Task<(any ReaderContentProtocol)?, Error>] = [:]
    private let currentDocumentStateBox = CurrentDocumentStateBox()

    public var navigator: WebViewNavigator?
    @Published public var state: WebViewState = .empty {
        didSet {
            currentDocumentStateBox.update(
                pageURL: state.pageURL,
                mainFrameHTTPStatusCode: state.mainFrameHTTPStatusCode
            )
            if oldValue.pageURL != state.pageURL {
                setEbookPageTurnStyles([])
                if ebookViewerLoadedProbeSummary != nil {
                    ebookViewerLoadedProbeSummary = nil
                }
                ebookViewerIsLoading = false
                ebookViewerHasClearedLoading = false
                resetEbookNativeMarkReadStateForDocumentChange()
            }
        }
    }
    @Published public private(set) var ebookPageTurnStyles: [String] = []
    @Published public private(set) var ebookViewerLoadedProbeSummary: String?
    @Published public private(set) var ebookViewerIsLoading: Bool = false
    @Published public private(set) var ebookViewerHasClearedLoading: Bool = false
    @Published public private(set) var ebookChromeInsetsResyncID: UInt64 = 0
    @Published public private(set) var ebookNativeOverlayPercentLabel: String = ""
    @Published public private(set) var ebookNativeOverlayNavigationHidden: Bool = false
    @Published public private(set) var ebookNativeOverlayTitleLocationLabel: String = ""
    @Published public private(set) var ebookNativeOverlayTitleLocationVisible: Bool = false
    @Published public private(set) var ebookNativeOverlayBookTitleLabel: String = ""
    @Published public private(set) var ebookNativeOverlayPagesLeftLabel: String = ""
    @Published public private(set) var ebookNativeOverlaySource: String = ""
    @Published public private(set) var ebookNativeOverlayRelocateBackEnabled: Bool = false
    @Published public private(set) var ebookNativeOverlayRelocateForwardEnabled: Bool = false
    @Published public private(set) var ebookNativeOverlayCanGoLeft: Bool = false
    @Published public private(set) var ebookNativeOverlayCanGoRight: Bool = false
    @Published public private(set) var ebookNativeOverlayCurrentPageNumber: Int?
    @Published public private(set) var ebookNativeOverlayTotalPages: Int?
    @Published public private(set) var ebookNativeMarkReadAvailable: Bool = false
    @Published public private(set) var ebookNativeMarkReadHasBeenAvailable: Bool = false
    @Published public private(set) var ebookNativeMarkReadIsRead: Bool = false
    @Published public private(set) var ebookNativeMarkReadCanUnmark: Bool = false
    @Published public private(set) var ebookNativeMarkReadIsBusy: Bool = false
    @Published public private(set) var ebookNativeMarkReadStateVersion: UInt64 = 0
    @Published public private(set) var ebookNativeMarkReadStateReason: String = ""
    @Published public private(set) var ebookNativeMarkReadRequestOutcome: String = "none"
    @Published public private(set) var ebookNativeMarkReadRequestErrorCode: String = ""
    public var scriptCaller = WebViewScriptCaller()
    @Published var webViewUserScripts: [WebViewUserScript]? = nil
    @Published var webViewSystemScripts: [WebViewUserScript]? = nil
    
    @AppStorage("lightModeTheme") private var lightModeTheme: LightModeTheme = .white
    @AppStorage("darkModeTheme") private var darkModeTheme: DarkModeTheme = .black
    @AppStorage("readerFontSize") private var readerFontSize: Double?
    
    @RealmBackgroundActor
    private var cancellables = Set<AnyCancellable>()

    @MainActor
    private var transientMarkReadExpiryTask: Task<Void, Never>?

    @MainActor
    public var transientMarkReadProducerUnavailableExpiryNanoseconds: UInt64 = 300_000_000

    @MainActor
    public var transientMarkReadInvalidationExpiryNanoseconds: UInt64 = 1_500_000_000

    public static func isTransientEbookNativeMarkReadInvalidationReason(_ reason: String) -> Bool {
        reason.hasPrefix("invalidation:page-turn")
            || reason.hasPrefix("invalidation:renderer.relocate")
            || reason.hasPrefix("invalidation:renderer.goTo")
            || reason.hasPrefix("invalidation:chapter-pass-changed")
            || reason.hasPrefix("invalidation:unspecified")
            || reason == "producer-unavailable"
    }

    @MainActor
    private func resetEbookNativeMarkReadStateForDocumentChange() {
        transientMarkReadExpiryTask?.cancel()
        transientMarkReadExpiryTask = nil
        if ebookNativeMarkReadAvailable {
            ebookNativeMarkReadAvailable = false
        }
        if ebookNativeMarkReadHasBeenAvailable {
            ebookNativeMarkReadHasBeenAvailable = false
        }
        if ebookNativeMarkReadIsRead {
            ebookNativeMarkReadIsRead = false
        }
        if ebookNativeMarkReadCanUnmark {
            ebookNativeMarkReadCanUnmark = false
        }
        if ebookNativeMarkReadIsBusy {
            ebookNativeMarkReadIsBusy = false
        }
        if !ebookNativeMarkReadStateReason.isEmpty {
            ebookNativeMarkReadStateReason = ""
        }
        if ebookNativeMarkReadRequestOutcome != "none" {
            ebookNativeMarkReadRequestOutcome = "none"
        }
        if !ebookNativeMarkReadRequestErrorCode.isEmpty {
            ebookNativeMarkReadRequestErrorCode = ""
        }
    }

    @MainActor
    private static let builtInReaderScripts = [
        ReaderDocStateUserScript().userScript,
        ReaderUnhandledTapUserScript().userScript,
    ]
    
    @MainActor
    public var allScripts: [WebViewUserScript] {
        Self.builtInReaderScripts + [ReaderSVGImageReadinessBridge.userScript]
            + (webViewSystemScripts ?? []) + (webViewUserScripts ?? [])
    }

    @MainActor
    public func setEbookViewerLoadedProbeSummary(_ summary: String?) {
        ebookViewerLoadedProbeSummary = summary
        if summary == nil {
            setEbookPageTurnStyles([])
            ebookViewerIsLoading = false
            ebookViewerHasClearedLoading = false
            resetEbookNativeMarkReadStateForDocumentChange()
        }
    }

    @MainActor
    public func setEbookViewerIsLoading(_ isLoading: Bool) {
        if ebookViewerIsLoading != isLoading {
            ebookViewerIsLoading = isLoading
        }
        if !isLoading && !ebookViewerHasClearedLoading {
            ebookViewerHasClearedLoading = true
        }
    }

    @MainActor
    public func setEbookPageTurnStyles(_ styles: [String]) {
        let supportedStyles = ["instant", "slide"].filter { styles.contains($0) }
        if ebookPageTurnStyles != supportedStyles {
            ebookPageTurnStyles = supportedStyles
        }
    }

    @MainActor
    public func triggerEbookChromeInsetsResync() {
        ebookChromeInsetsResyncID &+= 1
    }

    @MainActor
    public func setEbookNativeOverlayState(
        percentLabel: String,
        navigationHidden: Bool,
        titleLocationLabel: String,
        titleLocationVisible: Bool,
        bookTitleLabel: String,
        pagesLeftLabel: String,
        source: String,
        relocateBackEnabled: Bool,
        relocateForwardEnabled: Bool,
        canGoLeft: Bool = false,
        canGoRight: Bool = false
    ) {
        if ebookNativeOverlayPercentLabel != percentLabel {
            ebookNativeOverlayPercentLabel = percentLabel
        }
        if ebookNativeOverlayNavigationHidden != navigationHidden {
            ebookNativeOverlayNavigationHidden = navigationHidden
        }
        if ebookNativeOverlayTitleLocationLabel != titleLocationLabel {
            ebookNativeOverlayTitleLocationLabel = titleLocationLabel
        }
        if ebookNativeOverlayTitleLocationVisible != titleLocationVisible {
            ebookNativeOverlayTitleLocationVisible = titleLocationVisible
        }
        if ebookNativeOverlayBookTitleLabel != bookTitleLabel {
            ebookNativeOverlayBookTitleLabel = bookTitleLabel
        }
        if ebookNativeOverlayPagesLeftLabel != pagesLeftLabel {
            ebookNativeOverlayPagesLeftLabel = pagesLeftLabel
        }
        if ebookNativeOverlaySource != source {
            ebookNativeOverlaySource = source
        }
        if ebookNativeOverlayRelocateBackEnabled != relocateBackEnabled {
            ebookNativeOverlayRelocateBackEnabled = relocateBackEnabled
        }
        if ebookNativeOverlayRelocateForwardEnabled != relocateForwardEnabled {
            ebookNativeOverlayRelocateForwardEnabled = relocateForwardEnabled
        }
        if ebookNativeOverlayCanGoLeft != canGoLeft {
            ebookNativeOverlayCanGoLeft = canGoLeft
        }
        if ebookNativeOverlayCanGoRight != canGoRight {
            ebookNativeOverlayCanGoRight = canGoRight
        }
    }

    @MainActor
    public func setEbookNativeOverlayPageState(
        currentPageNumber: Int?,
        totalPages: Int?
    ) {
        if ebookNativeOverlayCurrentPageNumber != currentPageNumber {
            ebookNativeOverlayCurrentPageNumber = currentPageNumber
        }
        if ebookNativeOverlayTotalPages != totalPages {
            ebookNativeOverlayTotalPages = totalPages
        }
    }

    @MainActor
    public func clearEbookNativeOverlayState(source: String) {
        setEbookNativeOverlayState(
            percentLabel: "",
            navigationHidden: false,
            titleLocationLabel: "",
            titleLocationVisible: false,
            bookTitleLabel: "",
            pagesLeftLabel: "",
            source: source,
            relocateBackEnabled: false,
            relocateForwardEnabled: false
        )
        setEbookNativeOverlayPageState(currentPageNumber: nil, totalPages: nil)
        ebookViewerIsLoading = false
        ebookViewerHasClearedLoading = false
        transientMarkReadExpiryTask?.cancel()
        transientMarkReadExpiryTask = nil
        if ebookNativeMarkReadHasBeenAvailable {
            ebookNativeMarkReadHasBeenAvailable = false
        }
    }

    @MainActor
    public func setEbookNativeMarkReadState(
        available: Bool,
        isRead: Bool,
        canUnmark: Bool = false,
        isBusy: Bool,
        reason: String,
        requestOutcome: String = "none",
        requestErrorCode: String = ""
    ) {
        ebookNativeMarkReadStateVersion &+= 1
        ebookNativeMarkReadStateReason = reason
        ebookNativeMarkReadRequestOutcome = requestOutcome
        ebookNativeMarkReadRequestErrorCode = requestErrorCode
        if ebookNativeMarkReadAvailable != available {
            ebookNativeMarkReadAvailable = available
        }
        transientMarkReadExpiryTask?.cancel()
        transientMarkReadExpiryTask = nil
        if available {
            if !ebookNativeMarkReadHasBeenAvailable {
                ebookNativeMarkReadHasBeenAvailable = true
            }
        } else if Self.isTransientEbookNativeMarkReadInvalidationReason(reason) {
            if ebookNativeMarkReadHasBeenAvailable {
                let delayNanoseconds: UInt64 = reason == "producer-unavailable"
                    ? transientMarkReadProducerUnavailableExpiryNanoseconds
                    : transientMarkReadInvalidationExpiryNanoseconds
                transientMarkReadExpiryTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: delayNanoseconds)
                    guard let self, !Task.isCancelled else { return }
                    if !self.ebookNativeMarkReadAvailable && self.ebookNativeMarkReadHasBeenAvailable {
                        self.ebookNativeMarkReadHasBeenAvailable = false
                    }
                }
            }
        } else {
            if ebookNativeMarkReadHasBeenAvailable {
                ebookNativeMarkReadHasBeenAvailable = false
            }
        }
        if ebookNativeMarkReadIsRead != isRead {
            ebookNativeMarkReadIsRead = isRead
        }
        if ebookNativeMarkReadCanUnmark != canUnmark {
            ebookNativeMarkReadCanUnmark = canUnmark
        }
        if ebookNativeMarkReadIsBusy != isBusy {
            ebookNativeMarkReadIsBusy = isBusy
        }
    }
    
    public init(
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration,
        systemScripts: [WebViewUserScript]
    ) {
        super.init()
        let defaultSystemScripts = systemScripts + LibraryConfiguration.defaultSystemScripts
        webViewSystemScripts = defaultSystemScripts
        
        Task { @RealmBackgroundActor [weak self, realmConfiguration] in
            guard let self = self else { return }
            let libraryRealm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)

            libraryRealm.objects(LibraryConfiguration.self)
                .collectionPublisher
                .subscribe(on: readerViewModelQueue)
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(0.3), scheduler: readerViewModelQueue)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @RealmBackgroundActor [weak self] in
                        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
                        let existingConfiguration = realm.objects(LibraryConfiguration.self)
                            .where { !$0.isDeleted }
                            .sorted { lhs, rhs in
                                if lhs.createdAt != rhs.createdAt {
                                    return lhs.createdAt < rhs.createdAt
                                }
                                return lhs.id.uuidString < rhs.id.uuidString
                            }
                            .first
                        guard let existingConfiguration else {
                            await { @MainActor [weak self] in
                                guard let self else { return }
                                if self.webViewSystemScripts != defaultSystemScripts {
                                    self.webViewSystemScripts = defaultSystemScripts
                                }
                                if !(self.webViewUserScripts ?? []).isEmpty {
                                    self.webViewUserScripts = []
                                }
                            }()
                            return
                        }
                        let ref = ThreadSafeReference(to: existingConfiguration)
                        try await { @MainActor [weak self] in
                            let realm = try await Realm.open(configuration: realmConfiguration)
                            guard let libraryConfiguration = realm.resolve(ref) else { return }
                            let webViewSystemScripts = systemScripts + libraryConfiguration.systemScripts
                            let webViewUserScripts = libraryConfiguration.getActiveWebViewUserScripts()
                            guard let self else { return }
                            if self.webViewSystemScripts != webViewSystemScripts {
                                self.webViewSystemScripts = webViewSystemScripts
                            }
                            if self.webViewUserScripts != webViewUserScripts {
                                self.webViewUserScripts = webViewUserScripts
                            }
                        }()
                    }
                })
                .store(in: &cancellables)

            libraryRealm.objects(UserScript.self)
                .collectionPublisher
                .subscribe(on: readerViewModelQueue)
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(1), scheduler: readerViewModelQueue)
                .receive(on: readerViewModelQueue)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        try await self?.updateScripts(realmConfiguration: realmConfiguration)
                    }
                })
                .store(in: &self.cancellables)
        }
    }
    
    @RealmBackgroundActor
    private func updateScripts(realmConfiguration: Realm.Configuration) async throws {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        let existingConfiguration = realm.objects(LibraryConfiguration.self)
            .where { !$0.isDeleted }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
            .first
        guard let existingConfiguration else {
            await { @MainActor [weak self] in
                guard let self else { return }
                if !(self.webViewUserScripts ?? []).isEmpty {
                    self.webViewUserScripts = []
                }
            }()
            return
        }
        let ref = ThreadSafeReference(to: existingConfiguration)
        try await { @MainActor [weak self] in
            let realm = try await Realm.open(configuration: realmConfiguration)
            guard let scripts = realm.resolve(ref)?.getActiveWebViewUserScripts() else { return }
            guard let self = self else { return }
            if self.webViewUserScripts != scripts {
                self.webViewUserScripts = scripts
            }
        }()
    }
    
    @MainActor
    public func onNavigationCommitted(content: any ReaderContentProtocol, newState: WebViewState) async throws {
        // The loader only hands off saved HTML. The final article commit
        // records the visit, so rendering need not wait for a shell write.
        guard !newState.pageURL.isReaderURLLoaderURL else { return }
        if let historyRecord = content as? HistoryRecord {
            try Task.checkCancellation()
            guard let contentRef = ReaderContentLoader.ContentReference(content: historyRecord) else { return }
            let historyRef = ThreadSafeReference(to: historyRecord)
            let historyURL = historyRecord.url
            try await { @RealmBackgroundActor in
                try Task.checkCancellation()
                let realm = try await RealmBackgroundActor.shared.cachedRealm(
                    for: contentRef.realmConfiguration,
                    storageAdmission: contentRef.storageAdmission
                )
                while realm.isInWriteTransaction {
                    try Task.checkCancellation()
                    try await realm.asyncWritePreservingOwnership {}
                }
                guard let content = realm.resolve(historyRef) else { return }
                try await realm.asyncWritePreservingOwnership {
                    try contentRef.validateStorage()
                    try Task.checkCancellation()
                    guard !content.isInvalidated, !content.isDeleted, content.url == historyURL else { return }
                    let timestamp = Date()
                    content.lastVisitedAt = timestamp
                    try content.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                }
            }()
        }
    }
    
    public func onNavigationFinished(
        content: any ReaderContentProtocol,
        newState: WebViewState,
        documentIsCurrent: @escaping @MainActor () -> Bool = { true },
        completion: ((WebViewState) -> Void)? = nil
    ) {
        guard !Task.isCancelled, !content.isInvalidated, documentIsCurrent(),
              content.url.matchesReaderURL(newState.pageURL),
              state.pageURL.matchesReaderURL(newState.pageURL),
              let binding = scriptCaller.currentJavaScriptBindingToken else { return }
        let caller = scriptCaller
        Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !content.isInvalidated, documentIsCurrent(),
                  self.scriptCaller === caller, caller.currentJavaScriptBindingToken == binding,
                  content.url.matchesReaderURL(newState.pageURL),
                  self.state.pageURL.matchesReaderURL(newState.pageURL) else { return }
            refreshSettingsInWebView(content: content, newState: newState,
                                    reason: "navigation-finished", documentIsCurrent: documentIsCurrent)
            
            completion?(newState)
        }
    }
    
    // TODO: Move to Loader probably
    @MainActor
    public static func getContent(
        forURL pageURL: URL,
        countsAsHistoryVisit: Bool = false,
        source: String = "ReaderViewModel.getContent"
    ) async throws -> (any ReaderContentProtocol)? {
        try await ReaderContentLoader.getContent(
            forURL: pageURL,
            countsAsHistoryVisit: countsAsHistoryVisit,
            source: source
        )
    }
    
    @MainActor
    private func refreshTitleInWebView(
        content: any ReaderContentProtocol,
        newState: WebViewState? = nil,
        requiring expectedBinding: WebViewScriptCaller.JavaScriptBindingToken? = nil
    ) async throws {
        let state = newState ?? self.state
        guard !Task.isCancelled, !content.isInvalidated,
              self.state.pageURL.matchesReaderURL(state.pageURL),
              let binding = expectedBinding ?? scriptCaller.currentJavaScriptBindingToken,
              scriptCaller.currentJavaScriptBindingToken == binding else { return }
        if !content.url.isEBookURL && !content.isFromClipboard && content.rssContainsFullContent && !content.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if content.url.absoluteString == state.pageURL.absoluteString, !state.isLoading && !state.isProvisionallyNavigating {
                try await scriptCaller.evaluateJavaScript(
                    """
                    if (document.body?.classList.contains('readability-mode')) {
                        if (typeof title === 'string' && document.title !== title) {
                            document.title = title
                        }
                    }
                    """,
                    arguments: ["title": content.title],
                    requiring: binding
                )
            }
        }
    }
    
    @MainActor
    public func pageMetadataUpdated(
        title: String?,
        author: String? = nil,
        expectedDocumentURL: URL? = nil
    ) async throws {
        if ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(state.mainFrameHTTPStatusCode) {
            return
        }
        if let expectedDocumentURL,
           !urlsMatchWithoutHash(expectedDocumentURL, state.pageURL) {
            return
        }
        let targetURL = expectedDocumentURL ?? state.pageURL
        let documentStateBox = currentDocumentStateBox
        let documentIsStillCurrent: @Sendable () -> Bool = {
            let snapshot = documentStateBox.snapshot()
            guard !ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(snapshot.mainFrameHTTPStatusCode) else {
                return false
            }
            return urlsMatchWithoutHash(targetURL, snapshot.pageURL)
        }
        guard !targetURL.isNativeReaderView,
              let sanitizedTitle = title?
                  .replacingOccurrences(of: "\u{fffc}", with: "")
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !sanitizedTitle.isEmpty else { return }
        let newTitle: String
        if targetURL.isEBookURL {
            newTitle = sanitizedTitle
        } else {
            newTitle = fixAnnoyingTitlesWithPipes(title: sanitizedTitle, url: targetURL)
        }
        let contentRefs = try await { @RealmBackgroundActor in
            let contents = try await ReaderContentLoader.loadAll(url: targetURL)
            return contents.compactMap { ReaderContentLoader.ContentReference(content: $0) }
        }()
        for contentRef in contentRefs {
            guard documentIsStillCurrent() else { return }
            guard let content = try await contentRef.resolveOnMainActor() else { continue }
            let shouldStripClipboardIndicator = content.isFromClipboard || content.url.isSnippetURL
            let finalTitle = newTitle.removingClipboardIndicatorIfNeeded(shouldStripClipboardIndicator)
            let existingTitle = content.title
                .replacingOccurrences(of: "\u{fffc}", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedAuthor = author ?? content.author
            if !finalTitle.isEmpty, existingTitle != finalTitle || content.author != resolvedAuthor {
                guard documentIsStillCurrent() else { return }
                try await content.asyncWrite { _, content in
                    guard !Task.isCancelled, documentIsStillCurrent() else { return }
                    let currentTitle = content.title
                        .replacingOccurrences(of: "\u{fffc}", with: "")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let currentResolvedAuthor = author ?? content.author
                    guard currentTitle != finalTitle || content.author != currentResolvedAuthor else { return }
                    content.title = finalTitle
                    if let author {
                        content.author = author
                    }
                    try content.refreshChangeMetadataThrowing(explicitlyModified: true)
                }
                guard documentIsStillCurrent() else { return }
                try await refreshTitleInWebView(content: content)
            } else if targetURL.isEBookURL {
                guard documentIsStillCurrent() else { return }
                try await refreshTitleInWebView(content: content)
            }
        }
    }
    
    @MainActor
    public func refreshSettingsInWebView(content: any ReaderContentProtocol, newState: WebViewState? = nil) {
        refreshSettingsInWebView(content: content, newState: newState, reason: "unspecified")
    }

    @MainActor
    public func refreshSettingsInWebView(
        content: any ReaderContentProtocol,
        newState: WebViewState? = nil,
        reason: String,
        documentIsCurrent: @escaping @MainActor () -> Bool = { true }
    ) {
        let refreshState = newState ?? state
        guard !Task.isCancelled, !content.isInvalidated, documentIsCurrent(),
              content.url.matchesReaderURL(refreshState.pageURL),
              state.pageURL.matchesReaderURL(refreshState.pageURL),
              let binding = scriptCaller.currentJavaScriptBindingToken else { return }
        let caller = scriptCaller
        Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, !content.isInvalidated, documentIsCurrent(),
                  self.scriptCaller === caller, caller.currentJavaScriptBindingToken == binding,
                  content.url.matchesReaderURL(refreshState.pageURL),
                  self.state.pageURL.matchesReaderURL(refreshState.pageURL) else { return }
            let maxWidthOverride = readerAdaptiveMaxWidthOverrideCSSValue(readerFontSize: readerFontSize)
            let reasonJSON = (try? JSONEncoder().encode(reason))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "\"unspecified\""
            try await caller.evaluateJavaScript("""
                (() => {
                    const settingsTraceReason = \(reasonJSON);
                    const traceAll = globalThis.__manabiTimelineTraceAll === true;
                    const mark = (event, payload = '', force = false) => {
                        if (!traceAll && !force) { return; }
                        const label = `MANABI swiftSettings.refreshSettingsInWebView.${event}${payload ? ' ' + payload : ''}`;
                        try { performance.mark(label); } catch (_) {}
                    };
                    const signature = [
                        'light=\(lightModeTheme)',
                        'dark=\(darkModeTheme)',
                        'maxWidth=\(maxWidthOverride)'
                    ].join('|');
                    if (document.body?.dataset?.mnbReaderViewModelSettingsSignature === signature) {
                        mark('skipSameSignature', `reason=${settingsTraceReason} maxWidth=\(maxWidthOverride)`);
                        return;
                    }
                    mark('start', `reason=${settingsTraceReason} maxWidth=\(maxWidthOverride)`);
                    let changedCount = 0;
                    if (document.body?.getAttribute('data-mnb-light-theme') !== '\(lightModeTheme)') {
                        document.body?.setAttribute('data-mnb-light-theme', '\(lightModeTheme)');
                        changedCount += 1;
                    }
                    if (document.body?.getAttribute('data-mnb-dark-theme') !== '\(darkModeTheme)') {
                        document.body?.setAttribute('data-mnb-dark-theme', '\(darkModeTheme)');
                        changedCount += 1;
                    }
                    if (document.body?.style?.getPropertyValue('--mnb-reader-max-width-override') !== '\(maxWidthOverride)') {
                        document.body?.style?.setProperty('--mnb-reader-max-width-override', '\(maxWidthOverride)');
                        changedCount += 1;
                    }
                    if (document.body?.dataset) {
                        document.body.dataset.mnbReaderViewModelSettingsSignature = signature;
                    }
                    if (changedCount > 0 || traceAll) {
                        mark('finish', `reason=${settingsTraceReason} maxWidth=\(maxWidthOverride) changedCount=${changedCount}`, changedCount > 0);
                    }
                })();
                //# sourceURL=lake-reader-view-model-settings-sync.js

                """, duplicateInMultiTargetFrames: true, requiring: binding)
            guard !Task.isCancelled, !content.isInvalidated, documentIsCurrent(),
                  self.scriptCaller === caller, caller.currentJavaScriptBindingToken == binding,
                  content.url.matchesReaderURL(refreshState.pageURL),
                  self.state.pageURL.matchesReaderURL(refreshState.pageURL) else { return }
            try await self.refreshTitleInWebView(content: content, newState: refreshState, requiring: binding)
        }
    }
}

private extension String {
    var debugTitleFragment: String {
        let normalized = replacingOccurrences(of: "\n", with: "\\n")
        if normalized.isEmpty {
            return "\"\""
        }
        return "\"\(normalized.truncate(120, trailing: "…"))\""
    }
}

private extension Optional where Wrapped == String {
    var debugTitleFragment: String {
        guard let value = self else { return "<nil>" }
        return value.debugTitleFragment
    }
}
