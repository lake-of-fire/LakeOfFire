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
    private static var inFlightContentTasks: [String: Task<(any ReaderContentProtocol)?, Error>] = [:]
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

    private let currentDocumentStateBox = CurrentDocumentStateBox()
    private struct PageMetadataTarget: Sendable {
        let typeName: String
        let key: String
        let url: URL
        let createdAt: Date
        let title: String
        let author: String

        init(_ row: any ReaderContentProtocol) {
            typeName = row.objectSchema.className
            key = row.compoundKey
            url = row.url
            createdAt = row.createdAt
            title = row.title
            author = row.author
        }

        func identifies(_ row: any ReaderContentProtocol) -> Bool {
            typeName == row.objectSchema.className && key.utf8.elementsEqual(row.compoundKey.utf8)
                && url == row.url && createdAt == row.createdAt
        }

        func matches(_ row: any ReaderContentProtocol) -> Bool {
            identifies(row) && title.utf8.elementsEqual(row.title.utf8)
                && author.utf8.elementsEqual(row.author.utf8)
        }
    }

    private var pageMetadataHandoff: (url: URL, binding: WebViewScriptCaller.JavaScriptBindingToken?,
                                      targets: [PageMetadataTarget])?
    private var updatingPageMetadata = false
    private var pageMetadataWaiters: [CheckedContinuation<Void, Never>] = []

    public var navigator: WebViewNavigator?
    @Published public var state: WebViewState = .empty {
        didSet {
            currentDocumentStateBox.update(pageURL: state.pageURL, mainFrameHTTPStatusCode: state.mainFrameHTTPStatusCode)
            if state.pageURL != oldValue.pageURL {
                setEbookViewerLoadedProbeSummary(nil)
            }
        }
    }
    @Published public private(set) var ebookViewerLoadedProbeSummary: String?
    @Published public private(set) var ebookViewerIsLoading = false
    @Published public private(set) var ebookViewerHasClearedLoading = false
    @Published public private(set) var ebookChromeInsetsResyncID: UInt64 = 0
    @Published public private(set) var ebookPageTurnStyles: [String] = []
    @Published public private(set) var ebookNativeOverlayCanGoLeft = false
    @Published public private(set) var ebookNativeOverlayCanGoRight = false
    @Published public private(set) var ebookNativeOverlayPercentLabel: String = ""
    @Published public private(set) var ebookNativeOverlayNavigationHidden: Bool = false
    @Published public private(set) var ebookNativeOverlayTitleLocationLabel: String = ""
    @Published public private(set) var ebookNativeOverlayTitleLocationVisible: Bool = false
    @Published public private(set) var ebookNativeOverlayBookTitleLabel: String = ""
    @Published public private(set) var ebookNativeOverlayPagesLeftLabel: String = ""
    @Published public private(set) var ebookNativeOverlaySource: String = ""
    @Published public private(set) var ebookNativeOverlayRelocateBackEnabled: Bool = false
    @Published public private(set) var ebookNativeOverlayRelocateForwardEnabled: Bool = false
    @Published public private(set) var ebookNativeOverlayCurrentPageNumber: Int?
    @Published public private(set) var ebookNativeOverlayTotalPages: Int?
    @Published public private(set) var ebookNativeMarkReadAvailable: Bool = false
    @Published public private(set) var ebookNativeMarkReadHasBeenAvailable: Bool = false
    @Published public private(set) var ebookNativeMarkReadIsRead: Bool = false
    @Published public private(set) var ebookNativeMarkReadCanUnmark: Bool = false
    @Published public private(set) var ebookNativeMarkReadIsBusy: Bool = false
    private var latestMarkReadReceiptSequence: UInt64 = 0
    private var navigationPaintID: String?
    private var ebookWebNavigationVisibility: (id: String, binding: WebViewScriptCaller.JavaScriptBindingToken)?
    private var latestPaintOwnerSequence: UInt64 = 0
    private var latestNavigationPaintSequence: UInt64 = 0
    private var latestLoadingSequence: UInt64 = 0
    private var latestOverlaySequence: UInt64 = 0
    private var navigationPaintExpiry: Task<Void, Never>?
    @Published private var ebookNavigationPaint: (target: Bool, painted: Bool)?
    public private(set) var ebookNativeSettledPageActionID: UUID?
    @Published public private(set) var ebookNativeMarkReadStateVersion: UInt64 = 0
    @Published public private(set) var ebookNativeMarkReadStateReason: String = ""
    public private(set) var ebookNativeMarkReadRequestAction = "none"
    @Published public private(set) var ebookNativeMarkReadRequestOutcome: String = "none"
    @Published public private(set) var ebookNativeMarkReadRequestErrorCode: String = ""
    public var scriptCaller = WebViewScriptCaller()
    @Published private(set) var webViewUserScripts: [WebViewUserScript] = []
    private var systemScriptsProvider: (@MainActor () -> [WebViewUserScript])?
    private var ebookSystemScriptsProvider: (@MainActor () -> [WebViewUserScript])?
    private lazy var systemScripts: [WebViewUserScript] = {
        defer { systemScriptsProvider = nil }
        return (systemScriptsProvider?() ?? []) + LibraryConfiguration.defaultSystemScripts
    }()
    private var cachedEbookSystemScripts: [WebViewUserScript]?

    @MainActor
    private func ebookScriptsIfConfigured() -> [WebViewUserScript]? {
        if let cachedEbookSystemScripts { return cachedEbookSystemScripts }
        guard let provider = ebookSystemScriptsProvider else { return nil }
        ebookSystemScriptsProvider = nil
        let scripts = provider()
        cachedEbookSystemScripts = scripts
        return scripts
    }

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
            || reason.hasPrefix("invalidation:font-family-change")
            || reason.hasPrefix("invalidation:same-page")
            || reason.hasPrefix("invalidation:unspecified")
            || reason == "producer-unavailable"
    }

    // WebKit schedules handlers asynchronously. Paint and label packets
    // have independent ordering because neither contains the other's state.
    public func acceptEbookOverlayReceipt(_ sequence: UInt64) -> Bool {
        guard sequence > latestOverlaySequence else { return false }
        latestOverlaySequence = sequence
        return true
    }

    public func ebookPaintedNavigationHidden(for target: Bool) -> Bool? {
        guard let paint = ebookNavigationPaint, paint.target == target else { return nil }
        return paint.painted
    }

    // Sample the web visibility receipt, since paint and label messages can
    // reach Swift before the visibility binding for that turn changes.
    public func noteEbookWebNavigationVisibility(
        _ id: String,
        binding: WebViewScriptCaller.JavaScriptBindingToken
    ) {
        ebookWebNavigationVisibility = (id, binding)
    }

    public func ebookWebNavigationVisibilityID(for binding: WebViewScriptCaller.JavaScriptBindingToken) -> String? {
        guard ebookWebNavigationVisibility?.binding == binding else { return nil }
        return ebookWebNavigationVisibility?.id
    }

    // Visibility and label callbacks can arrive before the paint message
    // posted immediately before them. Keep that message admissible only
    // for the same turn, even across hidden → visible → hidden bursts.
    public func observeEbookPaintOwner(_ id: String, receiptSequence: UInt64) {
        guard receiptSequence > latestPaintOwnerSequence, !id.isEmpty else { return }
        latestPaintOwnerSequence = receiptSequence
        guard navigationPaintID != id else { return }
        clearEbookNavigationPaint()
        navigationPaintID = id
    }

    public func setEbookNavigationPaint(id: String, target: Bool, painted: Bool, receiptSequence: UInt64) {
        observeEbookPaintOwner(id, receiptSequence: receiptSequence)
        guard navigationPaintID == id, receiptSequence > latestNavigationPaintSequence else { return }
        latestNavigationPaintSequence = receiptSequence
        navigationPaintExpiry?.cancel()
        ebookNavigationPaint = (target, painted)
        // A replacement chapter may never report its predecessor's last
        // frame. Bound the override even if WebKit drops the completion.
        navigationPaintExpiry = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self,
                  self.latestNavigationPaintSequence == receiptSequence else { return }
            self.ebookNavigationPaint = nil
            self.navigationPaintExpiry = nil
        }
    }

    private func clearEbookNavigationPaint() {
        navigationPaintID = nil
        navigationPaintExpiry?.cancel()
        navigationPaintExpiry = nil
        if ebookNavigationPaint != nil { ebookNavigationPaint = nil }
    }

    @MainActor
    private func resetEbookNativeMarkReadStateForDocumentChange() {
        ebookNativeSettledPageActionID = nil
        clearEbookNavigationPaint()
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
        ebookNativeMarkReadRequestAction = "none"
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
        svgImageReadinessScript,
    ]

    private static let svgImageReadinessScript: WebViewUserScript = {
        let url = ["foliate-js", "Resources/foliate-js", "Resources/Resources/foliate-js"]
            .lazy.compactMap { directory in
                Bundle.module.url(forResource: "ebook-svg-image-readiness", withExtension: "js", subdirectory: directory)
            }.first
        guard let url, let source = try? String(contentsOf: url, encoding: .utf8) else {
            preconditionFailure("Missing EPUB image readiness script")
        }
        return WebViewUserScript(
            source: "\(source)();",
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false,
            in: .page
        )
    }()
    
    @MainActor
    public static var startupEBookShellUserScripts: [WebViewUserScript] {
        builtInReaderScripts + ReaderWebMediaBridge.userScripts
    }

    @MainActor
    public var allScripts: [WebViewUserScript] {
        Self.startupEBookShellUserScripts + systemScripts + webViewUserScripts
    }

    @MainActor
    public static func readerCoreUserScripts(systemScripts: [WebViewUserScript]) -> [WebViewUserScript] {
        Self.startupEBookShellUserScripts + systemScripts + LibraryConfiguration.defaultSystemScripts
    }

    /// Returns scheme-scoped scripts without eagerly initializing web-only
    /// bundles (`manabi-reader-main.bundle.js`, Readability) during cold ebook launch.
    @MainActor
    public func scripts(for domain: URL?) -> [WebViewUserScript] {
        // Match the script's allowed scheme, not the file extension. A web
        // URL ending in .epub can serve an HTML page or redirect elsewhere.
        if domain?.scheme?.lowercased() == "ebook", let scripts = ebookScriptsIfConfigured() {
            return Self.startupEBookShellUserScripts + scripts + webViewUserScripts
        }
        return allScripts
    }

    @MainActor
    public func registerEBookSystemScriptsProvider(_ provider: @escaping @MainActor () -> [WebViewUserScript]) {
        ebookSystemScriptsProvider = provider
        cachedEbookSystemScripts = nil
    }

    @MainActor
    public func setEbookPageTurnStyles(_ styles: [String]) {
        let supported = ["instant", "slide"].filter { styles.contains($0) }
        if ebookPageTurnStyles != supported { ebookPageTurnStyles = supported }
    }

    @MainActor
    public func setEbookViewerLoadedProbeSummary(_ summary: String?) {
        if ebookViewerLoadedProbeSummary != summary {
            ebookViewerLoadedProbeSummary = summary
        }
        if summary == nil {
            setEbookPageTurnStyles([])
            setEbookTurnAvailability(left: false, right: false)
            resetEbookViewerLoading()
            resetEbookNativeMarkReadStateForDocumentChange()
        }
    }

    public func setEbookViewerIsLoading(_ isLoading: Bool, receiptSequence: UInt64? = nil) {
        // A loading-only update cannot supersede labels, but it must fence
        // the loading bit of an older complete overlay snapshot (and vice versa).
        if let receiptSequence {
            guard receiptSequence > latestLoadingSequence else { return }
            latestLoadingSequence = receiptSequence
        }
        if ebookViewerIsLoading != isLoading {
            ebookViewerIsLoading = isLoading
        }
        // A terminal failure can be the first event. Later chapter loads
        // must not put the same book back into its initial display state.
        if !isLoading && !ebookViewerHasClearedLoading {
            ebookViewerHasClearedLoading = true
        }
    }

    private func resetEbookViewerLoading() {
        if ebookViewerIsLoading { ebookViewerIsLoading = false }
        if ebookViewerHasClearedLoading { ebookViewerHasClearedLoading = false }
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
        canGoLeft: Bool? = nil,
        canGoRight: Bool? = nil
    ) {
        // Native chrome visibility changes do not carry a new renderer snapshot.
        if let canGoLeft, let canGoRight { setEbookTurnAvailability(left: canGoLeft, right: canGoRight) }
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
    }

    @MainActor
    private func setEbookTurnAvailability(left: Bool, right: Bool) {
        if ebookNativeOverlayCanGoLeft != left { ebookNativeOverlayCanGoLeft = left }
        if ebookNativeOverlayCanGoRight != right { ebookNativeOverlayCanGoRight = right }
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
            relocateForwardEnabled: false,
            canGoLeft: false,
            canGoRight: false
        )
        setEbookPageTurnStyles([])
        setEbookNativeOverlayPageState(currentPageNumber: nil, totalPages: nil)
        resetEbookViewerLoading()
        resetEbookNativeMarkReadStateForDocumentChange()
    }

    @MainActor
    @discardableResult
    public func setEbookNativeMarkReadState(
        available: Bool,
        isRead: Bool,
        canUnmark: Bool = false,
        isBusy: Bool,
        reason: String,
        requestAction: String = "none",
        requestOutcome: String = "none",
        requestErrorCode: String = "",
        settledPageActionID: UUID? = nil,
        receiptSequence: UInt64? = nil
    ) -> Bool {
        // WebKit reserves a process-wide sequence before scheduling each
        // callback. A late relocation invalidation must not erase the sample
        // that followed it, or a late sample restore an expired Undo.
        if let receiptSequence {
            guard receiptSequence > latestMarkReadReceiptSequence else { return false }
            latestMarkReadReceiptSequence = receiptSequence
        }
        ebookNativeMarkReadRequestAction = requestAction
        ebookNativeSettledPageActionID = available && !isBusy ? settledPageActionID : nil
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
            // Same-page sync suspension is ended by an explicit publication
            // or by a page/document change, never by a layout timeout.
            if ebookNativeMarkReadHasBeenAvailable && reason != "invalidation:same-page-reconciling" {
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
        let canUnmarkCurrentPage = available && isRead && canUnmark
        if ebookNativeMarkReadCanUnmark != canUnmarkCurrentPage {
            ebookNativeMarkReadCanUnmark = canUnmarkCurrentPage
        }
        if ebookNativeMarkReadIsBusy != isBusy {
            ebookNativeMarkReadIsBusy = isBusy
        }
        return true
    }
    
    public convenience init(
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration,
        systemScripts: [WebViewUserScript]
    ) {
        self.init(realmConfiguration: realmConfiguration, systemScriptsProvider: { systemScripts })
    }

    public init(
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration,
        systemScriptsProvider: @escaping @MainActor () -> [WebViewUserScript],
        ebookSystemScriptsProvider: (@MainActor () -> [WebViewUserScript])? = nil
    ) {
        self.systemScriptsProvider = systemScriptsProvider
        self.ebookSystemScriptsProvider = ebookSystemScriptsProvider
        super.init()
        let storageAdmission = RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        Task { @RealmBackgroundActor [weak self, realmConfiguration] in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                for: realmConfiguration, storageAdmission: storageAdmission
            )
            guard let self else { return }

            // Membership, source and domain restrictions can change independently.
            func changes<T: Object>(_ type: T.Type) -> AnyPublisher<Void, Never> {
                guard realm.schema[type.className()] != nil else {
                    return Empty().eraseToAnyPublisher()
                }
                return realm.objects(type).collectionPublisher
                    .subscribe(on: readerViewModelQueue)
                    .map { @Sendable _ in }
                    .replaceError(with: ())
                    .eraseToAnyPublisher()
            }
            changes(LibraryConfiguration.self)
                .merge(with: changes(UserScript.self), changes(UserScriptAllowedDomain.self))
                .debounceLeadingTrailing(for: .seconds(0.3), scheduler: readerViewModelQueue)
                .sink { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        let stillOwnsStorage = {
                            storageAdmission.matchesCurrentStorageIdentity {
                                RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration)
                            }
                        }
                        guard stillOwnsStorage() else { return }
                        let current = try await RealmWriteExecutionProtection.open(configuration: realmConfiguration)
                        guard let self, stillOwnsStorage() else { return }
                        let scripts = Self.activeUserScripts(in: current)
                        if self.webViewUserScripts != scripts {
                            self.webViewUserScripts = scripts
                        }
                    }
                }
                .store(in: &self.cancellables)
        }
    }

    // Build isolation worlds from live rows on MainActor. Reader only needs
    // to read membership. The Library manager owns consolidation and repair.
    static func activeUserScripts(in realm: Realm) -> [WebViewUserScript] {
        guard realm.schema[LibraryConfiguration.className()] != nil,
              realm.schema[UserScript.className()] != nil else { return [] }
        realm.refresh()
        let library = realm.objects(LibraryConfiguration.self)
            .where { !$0.isDeleted }
            .min { lhs, rhs in
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        return library?.getActiveWebViewUserScripts() ?? []
    }

    @MainActor
    public func onNavigationCommitted(content: any ReaderContentProtocol, newState: WebViewState) async throws {
        guard !newState.pageURL.isInternalReaderLoadingURL else { return }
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
                try await realm.asyncRefresh()
                try await realm.asyncWritePreservingOwnership {
                    try contentRef.validateStorage()
                    try Task.checkCancellation()
                    guard let content = realm.resolve(historyRef),
                          !content.isDeleted, content.url == historyURL else { return }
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
    public func refreshTitleInWebView(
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
                    (function() {
                        if (document.body?.classList.contains('readability-mode')) {
                            const __title = typeof title !== 'undefined' ? title : arguments?.title
                            if (typeof __title === 'string' && document.title !== __title) {
                                document.title = __title
                            }
                        }
                    })()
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
        expectedDocumentURL: URL? = nil,
        permitsCommit: (@Sendable () -> Bool)? = nil
    ) async throws {
        let sanitizedIncomingTitle = title?
            .replacingOccurrences(of: String("\u{fffc}").trimmingCharacters(in: .whitespacesAndNewlines), with: "")
        if ReaderHTTPErrorRecoveryPolicy.isHTTPErrorStatus(state.mainFrameHTTPStatusCode) {
            return
        }
        if let expectedDocumentURL,
           !urlsMatchWithoutHash(expectedDocumentURL, state.pageURL) {
            return
        }
        let targetURL = expectedDocumentURL ?? state.pageURL
        let documentStateBox = currentDocumentStateBox
        let binding = scriptCaller.currentJavaScriptBindingToken
        let bindingIsCurrent = binding.flatMap { scriptCaller.makeJavaScriptBindingCommitFence(requiring: $0) }
        let documentIsStillCurrent: @Sendable () -> Bool = {
            guard !Task.isCancelled, permitsCommit?() != false,
                  binding == nil || bindingIsCurrent?() == true else { return false }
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
        // The web title observer and EPUB metadata callback can arrive
        // together. Discover the next update after the previous write, so a
        // title-only callback cannot cause the author's update to be dropped.
        if updatingPageMetadata {
            await withCheckedContinuation { pageMetadataWaiters.append($0) }
        }
        updatingPageMetadata = true
        defer {
            if pageMetadataWaiters.isEmpty {
                updatingPageMetadata = false
                pageMetadataHandoff = nil
            } else {
                pageMetadataWaiters.removeFirst().resume()
            }
        }
        guard documentIsStillCurrent() else { return }
        // Reuse only expected values from this document's preceding callback.
        // A queued callback must not adopt an intervening user edit as its baseline.
        let prior = pageMetadataHandoff.flatMap { handoff in
            handoff.url == targetURL && handoff.binding == binding ? handoff.targets : nil
        }
        let (contentRefs, targets) = try await { @RealmBackgroundActor in
            var refreshed = [ReaderContentLoader.ContentReference]()
            var expected = [PageMetadataTarget]()
            func changedTitle(for content: any ReaderContentProtocol) -> String? {
                let finalTitle = newTitle.removingClipboardIndicatorIfNeeded(content.isFromClipboard || content.url.isSnippetURL)
                guard !finalTitle.isEmpty else { return nil }
                let existingTitle = content.title
                    .replacingOccurrences(of: "\u{fffc}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !existingTitle.utf8.elementsEqual(finalTitle.utf8)
                        || author.map({ !content.author.utf8.elementsEqual($0.utf8) }) == true else { return nil }
                return finalTitle
            }
            try await ReaderContentLoader.updateContent(
                url: targetURL, permitsCommit: documentIsStillCurrent,
                shouldVisit: { content in
                    guard prior?.contains(where: { $0.matches(content) }) != false else { return false }
                    expected.append(PageMetadataTarget(content))
                    return changedTitle(for: content) != nil
                },
                matchesSnapshot: { previous, current in
                    previous.title.utf8.elementsEqual(current.title.utf8)
                        && (author == nil || previous.author.utf8.elementsEqual(current.author.utf8))
                }
            ) { content in
                guard let finalTitle = changedTitle(for: content) else { return false }
                content.title = finalTitle
                if let author { content.author = author }
                if let index = expected.firstIndex(where: { $0.identifies(content) }) {
                    expected[index] = PageMetadataTarget(content)
                }
                if !content.url.isEBookURL, let ref = ReaderContentLoader.ContentReference(content: content) {
                    refreshed.append(ref)
                }
                return true
            }
            return (refreshed, expected)
        }()
        pageMetadataHandoff = (targetURL, binding, targets)
        for ref in contentRefs {
            guard documentIsStillCurrent(), scriptCaller.currentJavaScriptBindingToken == binding else { return }
            guard let content = try await ref.resolveOnMainActor(), !content.isInvalidated, !content.isDeleted,
                  documentIsStillCurrent(), scriptCaller.currentJavaScriptBindingToken == binding else { continue }
            try await refreshTitleInWebView(content: content, requiring: binding)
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
