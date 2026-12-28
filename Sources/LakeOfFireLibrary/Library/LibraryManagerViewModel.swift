import LakeOfFireWeb
import SwiftUI
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireReader
import LakeOfFireContent
import LakeOfFireCore
import RealmSwift
import Combine
import OPML
import UniformTypeIdentifiers
import CoreTransferable
import RealmSwiftGaps
import LakeKit

public enum LibraryRoute: Hashable, Codable {
    case userScripts
}

public enum LibrarySidebarDestination: Hashable {
    case userScripts
    case category(UUID)
}

@available(iOS 16.0, macOS 13.0, *)
struct OPMLExportShareItem: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(
            exportedContentType: UTType(exportedAs: "public.opml", conformingTo: .xml)
        ) { item in
            item.data
        }
        .suggestedFileName("ManabiReaderUserLibrary.opml")
    }
}

//
//extension Array<LibraryRoute>: RawRepresentable {
////extension LibraryRoute: RawRepresentable {
////public extension Array<LibraryRoute> {
//    public init?(rawValue: String) {
//        guard let data = rawValue.data(using: .utf8),
//              let result = try? JSONDecoder().decode([Element].self, from: data)
//        else {
//            return nil
//        }
//        self = result
//    }
//
//    public var rawValue: String {
//        guard let data = try? JSONEncoder().encode(self),
//              let result = String(data: data, encoding: .utf8)
//        else {
//            return "[]"
//        }
//        return result
//    }
//}
struct LibraryManagerViewModelEnvironmentModifier: ViewModifier {
    @available(iOS 16, macOS 13, *)
    struct ActiveLibraryManagerViewModelEnvironmentModifier: ViewModifier {
        // This wrapper only supplies identity. Library screens and the sheet
        // presenter observe the model where its changing values are read.
        private let libraryViewModel = LibraryManagerViewModel.shared
        
        func body(content: Content) -> some View {
            content
                .environmentObject(libraryViewModel)
        }
    }
    
    func body(content: Content) -> some View {
        if #available(iOS 16, macOS 13, *) {
            content
                .modifier(ActiveLibraryManagerViewModelEnvironmentModifier())
        } else {
            content
        }
    }
}

public extension View {
    func libraryManagerViewModelEnvironment() -> some View {
        modifier(LibraryManagerViewModelEnvironmentModifier())
    }
}

struct LibraryManagerSheetModifier: ViewModifier {
    let isActive: Bool
    
    @available(iOS 16, macOS 13, *)
    struct ActiveLibrarySheetModifier: ViewModifier {
        let isActive: Bool
        
        @ObservedObject private var libraryViewModel = LibraryManagerViewModel.shared
        
        func body(content: Content) -> some View {
            content
                .sheet(isPresented: $libraryViewModel.isLibraryPresented.gatedBy(isActive)) {
                    if #available(iOS 16.4, macOS 13.1, *) {
                        LibraryManagerView()
#if os(iOS)
                            .presentationDragIndicator(.visible)
#endif
#if os(macOS)
                            .frame(minWidth: 650, minHeight: 500)
#endif
                    }
                }
        }
    }
    
    func body(content: Content) -> some View {
        if #available(iOS 16, macOS 13, *) {
            content
                .modifier(ActiveLibrarySheetModifier(isActive: isActive))
        } else {
            content
        }
    }
}

public extension View {
    func libraryManagerSheet(isActive: Bool) -> some View {
        modifier(LibraryManagerSheetModifier(isActive: isActive))
    }
}

@available(iOS 16.0, macOS 13.0, *)
@MainActor
public class LibraryManagerViewModel: NSObject, ObservableObject {
    public static let shared = LibraryManagerViewModel(observation: .onDemand)
    
    @Published public var isLibraryPresented = false {
        didSet {
            if isLibraryPresented {
                startObservingRealmIfNeeded()
            }
        }
    }
    enum ObservationMode { case disabled, onDemand, immediate }
    private let observation: ObservationMode
    private(set) var hasStartedRealmObservation = false
    
    @Published private var preparedOPMLExport: (opml: OPML, fileURL: URL, data: Data)?
    var exportedOPML: OPML? { preparedOPMLExport?.opml }
    var exportedOPMLFileURL: URL? { preparedOPMLExport?.fileURL }
    var exportedOPMLShareItem: OPMLExportShareItem? {
        preparedOPMLExport.map { OPMLExportShareItem(data: $0.data) }
    }
    @Published var opmlExportFailed = false
    
//    @AppStorage("LibraryManagerViewModel.presentedCategories") var presentedCategories = [LibraryRoute]()
    @Published var selectedFeed: Feed?
    
    private var exportOPMLTask: Task<Void, Never>?
    private var reprepareOPMLTask: Task<Void, Never>?
    private var exportOPMLGeneration = 0
    private var libraryConfigurationRefreshTask: Task<Void, Never>?
    private var libraryConfigurationRefreshGeneration: UInt64 = 0
    private var opmlExportUIRegistrations = Set<UUID>()
    private var opmlOwnerChangeSubscription: AnyCancellable?
    // Each successful generation has a readiness-checked file and immutable
    // share bytes. Retired files remain available while export UI is mounted.
    private var retiredOPMLExportFileURLs = Set<URL>()
    // A write can create bytes before throwing. Those bytes were never
    // published to ShareLink, so they need no UI lifetime; retain only cleanup
    // ownership until removal succeeds or reports that the path is already gone.
    private var failedOPMLExportFileURLs = Set<URL>()
    private let realmConfiguration: Realm.Configuration
    var exportUserOPML: @Sendable () async throws -> OPML
    var writeOPMLFile: @MainActor (Data, URL) throws -> Void = { data, url in
        try data.write(to: url, options: [.atomic])
    }
    var removeOPMLFile: @MainActor (URL) throws -> Void = { url in
        try FileManager.default.removeItem(at: url)
    }
    
    @RealmBackgroundActor
    private var cancellables = Set<AnyCancellable>()
    
    @Published var selectedScript: UserScript?
    @Published public var selectedSidebarDestination: LibrarySidebarDestination?
    @Published public var navigationPath = NavigationPath()
    // The standalone macOS Library window does not use the sheet presentation flag.
    var libraryConfiguration: LibraryConfiguration?
    
    @RealmBackgroundActor
    private var objectNotificationToken: NotificationToken?
    
    var exportableOPML: OPML {
        return exportedOPML ?? OPML(entries: [])
    }

    @MainActor
    public func showLibraryRoot() {
        startObservingRealmIfNeeded()
        selectedSidebarDestination = nil
        selectedFeed = nil
        selectedScript = nil
        navigationPath = NavigationPath()
    }

    @MainActor
    public func showCategory(_ categoryID: UUID) {
        startObservingRealmIfNeeded()
        selectedSidebarDestination = .category(categoryID)
        selectedScript = nil
        if selectedFeed?.categoryID != categoryID {
            selectedFeed = nil
        }
        navigationPath = NavigationPath()
    }

    @MainActor
    public func selectFeed(_ feed: Feed, inCategory categoryID: UUID) {
        guard !feed.isInvalidated, !feed.isDeleted, feed.categoryID == categoryID else { return }
        startObservingRealmIfNeeded()
        selectedSidebarDestination = .category(categoryID)
        selectedScript = nil
        selectedFeed = feed
        var path = NavigationPath()
        path.append(feed)
        navigationPath = path
    }

    @MainActor
    public func showUserScripts() {
        startObservingRealmIfNeeded()
        selectedSidebarDestination = .userScripts
        selectedFeed = nil
        navigationPath = NavigationPath()
    }

    public override convenience init() {
        self.init(observation: .immediate)
    }

    convenience init(observesRealm: Bool) {
        self.init(observation: observesRealm ? .immediate : .disabled)
    }

    init(observation: ObservationMode) {
        self.observation = observation
        let realmConfiguration = LibraryDataManager.realmConfiguration
        self.realmConfiguration = realmConfiguration
        exportUserOPML = {
            try await LibraryDataManager.shared.exportUserOPML(
                realmConfiguration: realmConfiguration
            )
        }
        super.init()
        observeOPMLOwner()
        if observation == .immediate { startObservingRealmIfNeeded() }
    }

    private func observeOPMLOwner() {
        opmlOwnerChangeSubscription = LibraryDataManager.currentUsernameChanges.sink { [weak self] _ in
            self?.invalidateOPMLExport()
        }
    }

    func startObservingRealmIfNeeded() {
        guard observation != .disabled, !hasStartedRealmObservation else { return }
        hasStartedRealmObservation = true
        let realmConfiguration = self.realmConfiguration
        let storageAdmission = RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        Task { @RealmBackgroundActor [weak self] in
            let realm: Realm
            do {
                realm = try await RealmBackgroundActor.shared.cachedRealm(
                    for: realmConfiguration, storageAdmission: storageAdmission
                )
            } catch {
                // The next presentation can retry an open that made no subscriptions.
                await MainActor.run { [weak self] in self?.hasStartedRealmObservation = false }
                if !(error is CancellationError) {
                    debugPrint("Failed to open library for observation", error)
                }
                return
            }
            guard let self else { return }

            // Script contents and their independently edited domain records are
            // part of OPML too; neither edit needs to mutate LibraryConfiguration.
            let exportableTypes: [ObjectBase.Type] = [
                FeedCategory.self, FeedDirectory.self, Feed.self, LibraryConfiguration.self,
                UserScript.self, UserScriptAllowedDomain.self,
            ]
            for objectType in exportableTypes {
                guard let objectType = objectType as? Object.Type else { continue }
                realm.objects(objectType)
                    .collectionPublisher
                    .subscribe(on: libraryDataQueue)
                    .map { @Sendable _ in }
                    .receive(on: RunLoop.main)
                    .handleEvents(receiveOutput: { @Sendable [weak self] changes in
                        Task { @MainActor [weak self] in
                            self?.invalidateOPMLExport()
                        }
                    })
                    .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable _ in })
                    .store(in: &cancellables)
            }
            
            realm.objects(UserScript.self)
                .collectionPublisher
                .subscribe(on: libraryDataQueue)
                .dropFirst()
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(0.2), scheduler: RunLoop.main)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.objectWillChange.send()
                    }
                })
                .store(in: &cancellables)
            
            realm.objects(LibraryConfiguration.self)
                .collectionPublisher
                .subscribe(on: libraryDataQueue)
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(0.3), scheduler: RunLoop.main)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.scheduleLibraryConfigurationRefresh(
                            realmConfiguration: realmConfiguration,
                            storageAdmission: storageAdmission
                        )
                    }
                })
                .store(in: &cancellables)
        }
    }

    @MainActor
    private func scheduleLibraryConfigurationRefresh(
        realmConfiguration: Realm.Configuration,
        storageAdmission: RealmStorageAdmission
    ) {
        libraryConfigurationRefreshGeneration &+= 1
        let generation = libraryConfigurationRefreshGeneration
        let previousTask = libraryConfigurationRefreshTask
        libraryConfigurationRefreshTask = Task { @MainActor [weak self] in
            if let previousTask {
                await previousTask.value
            }
            guard let self,
                  !Task.isCancelled,
                  self.libraryConfigurationRefreshGeneration == generation else { return }
            do {
                let frozenLibraryConfiguration: LibraryConfiguration? = try await { @RealmBackgroundActor in
                    try Task.checkCancellation()
                    guard storageAdmission.matchesCurrentStorageIdentity({
                        RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration)
                    }) else {
                        throw RealmBackgroundActorError.realmFileChangedDuringOpen
                    }
                    let bgRealm = try await RealmBackgroundActor.shared.cachedRealm(
                        for: realmConfiguration,
                        storageAdmission: storageAdmission
                    )
                    bgRealm.refresh()
                    try Task.checkCancellation()
                    let liveConfigurations = Array(
                        bgRealm.objects(LibraryConfiguration.self).where { !$0.isDeleted }
                    ).sorted { lhs, rhs in
                        if lhs.createdAt != rhs.createdAt {
                            return lhs.createdAt < rhs.createdAt
                        }
                        return lhs.id.uuidString < rhs.id.uuidString
                    }
                    let resolvedConfiguration: LibraryConfiguration?
                    if liveConfigurations.isEmpty {
                        resolvedConfiguration = nil
                    } else if liveConfigurations.count > 1
                        || LibraryConfiguration.needsMembershipReconciliation(liveConfigurations[0], in: bgRealm) {
                        resolvedConfiguration = try await LibraryConfiguration.getConsolidatedOrCreate(
                            realmConfiguration: realmConfiguration
                        )
                    } else {
                        resolvedConfiguration = liveConfigurations[0]
                    }
                    try Task.checkCancellation()
                    guard storageAdmission.matchesCurrentStorageIdentity({
                        RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration)
                    }) else {
                        throw RealmBackgroundActorError.realmFileChangedDuringOpen
                    }
                    return resolvedConfiguration?.freeze()
                }()
                guard !Task.isCancelled,
                      self.libraryConfigurationRefreshGeneration == generation,
                      storageAdmission.matchesCurrentStorageIdentity({
                          RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration)
                      }) else { return }
#if os(macOS)
                self.objectWillChange.send()
#else
                if self.isLibraryPresented {
                    self.objectWillChange.send()
                }
#endif
                self.libraryConfiguration = frozenLibraryConfiguration
            } catch is CancellationError {
                return
            } catch {
                debugPrint("Failed to refresh library configuration", error)
            }
        }
    }
    
    @MainActor
    func invalidateOPMLExport() {
        removeFailedOPMLExportFiles()
        let hasExportState = exportedOPML != nil || exportedOPMLFileURL != nil ||
            exportOPMLTask != nil || reprepareOPMLTask != nil || opmlExportFailed ||
            !retiredOPMLExportFileURLs.isEmpty || !failedOPMLExportFileURLs.isEmpty
        let shouldReprepare = !opmlExportUIRegistrations.isEmpty && hasExportState
        guard hasExportState else { return }
        exportOPMLGeneration += 1
        let generation = exportOPMLGeneration
        retirePreparedOPMLExport()
        opmlExportFailed = false
        exportOPMLTask?.cancel()
        exportOPMLTask = nil
        reprepareOPMLTask?.cancel()
        reprepareOPMLTask = nil
        if opmlExportUIRegistrations.isEmpty {
            removeRetiredOPMLExportFiles()
        }
        if shouldReprepare {
            reprepareOPMLTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled,
                      let self,
                      !self.opmlExportUIRegistrations.isEmpty,
                      self.exportOPMLGeneration == generation else { return }
                self.reprepareOPMLTask = nil
                self.ensureOPMLExportPrepared()
            }
        }
    }

    var opmlExportUIRegistrationCount: Int {
        opmlExportUIRegistrations.count
    }

    @MainActor
    func registerOPMLExportUI(_ registrationID: UUID) {
        startObservingRealmIfNeeded()
        guard opmlExportUIRegistrations.insert(registrationID).inserted else { return }
        reprepareOPMLTask?.cancel()
        reprepareOPMLTask = nil
        ensureOPMLExportPrepared()
    }

    @MainActor
    func unregisterOPMLExportUI(_ registrationID: UUID) {
        guard opmlExportUIRegistrations.remove(registrationID) != nil,
              opmlExportUIRegistrations.isEmpty else { return }
        reprepareOPMLTask?.cancel()
        reprepareOPMLTask = nil
        removeRetiredOPMLExportFiles()
        removeFailedOPMLExportFiles()
    }

    @MainActor
    private func retirePreparedOPMLExport() {
        guard let fileURL = preparedOPMLExport?.fileURL else {
            preparedOPMLExport = nil
            return
        }
        preparedOPMLExport = nil
        retiredOPMLExportFileURLs.insert(fileURL)
        if opmlExportUIRegistrations.isEmpty {
            removeRetiredOPMLExportFiles()
        }
    }

    @MainActor
    private func removeRetiredOPMLExportFiles() {
        let urls = retiredOPMLExportFileURLs
        for url in urls where removeOwnedOPMLExportFile(url) {
            retiredOPMLExportFileURLs.remove(url)
        }
    }

    @MainActor
    private func removeFailedOPMLExportFiles() {
        let urls = failedOPMLExportFileURLs
        for url in urls where removeOwnedOPMLExportFile(url) {
            failedOPMLExportFileURLs.remove(url)
        }
    }

    @MainActor
    private func removeOwnedOPMLExportFile(_ url: URL) -> Bool {
        do {
            try removeOPMLFile(url)
            return true
        } catch {
            // Explicit removal errors are authoritative. In particular, a
            // permission error must stay retryable even when an independent
            // path probe would claim absence.
            return Self.isMissingOPMLFileError(error)
        }
    }

    private static func isMissingOPMLFileError(_ error: Error) -> Bool {
        let error = error as NSError
        return (error.domain == NSCocoaErrorDomain &&
                error.code == CocoaError.Code.fileNoSuchFile.rawValue) ||
            (error.domain == NSPOSIXErrorDomain &&
             error.code == Int(POSIXErrorCode.ENOENT.rawValue))
    }

    @MainActor
    func ensureOPMLExportPrepared() {
        guard !opmlExportFailed else { return }
        guard exportedOPML == nil || exportedOPMLFileURL == nil else { return }
        guard exportOPMLTask == nil else { return }
        refreshOPMLExport()
    }

    @MainActor
    func refreshOPMLExport() {
        invalidateOPMLExport()
        // This explicit retry starts the export itself; discard any reprepare
        // scheduled by invalidation so a quick second failure stays failed.
        reprepareOPMLTask?.cancel()
        reprepareOPMLTask = nil
        let exportGeneration = exportOPMLGeneration
        let exportUserOPML = exportUserOPML
        exportOPMLTask = Task.detached {
            do {
                try Task.checkCancellation()
                let opml = try await exportUserOPML()
                Task { @MainActor [weak self] in
                    guard let self, self.exportOPMLGeneration == exportGeneration else { return }
                    try Task.checkCancellation()
                    self.exportOPMLTask = nil
                    
                    // Verify each generation's file before publishing it. ShareLink
                    // receives the same bytes as a value it can retain independently.
                    let resultURL = FileManager.default.temporaryDirectory
                        .appending(component: "ManabiReaderUserLibrary-\(UUID().uuidString)", directoryHint: .notDirectory)
                        .appendingPathExtension("opml")
                    do {
                        let data = opml.xml.data(using: .utf8) ?? Data()
                        try self.writeOPMLFile(data, resultURL)
                        guard FileManager.default.fileExists(atPath: resultURL.path) else {
                            throw CocoaError(.fileNoSuchFile)
                        }
                        self.preparedOPMLExport = (opml, resultURL, data)
                    } catch {
                        // A failed atomic write may still have created a
                        // temporary path. Own that unpublished artifact until
                        // removal succeeds; unlike retired successful exports,
                        // it is never retained for ShareLink consumers.
                        self.failedOPMLExportFileURLs.insert(resultURL)
                        self.removeFailedOPMLExportFiles()
                        self.opmlExportFailed = true
                    }
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard self?.exportOPMLGeneration == exportGeneration else { return }
                    self?.exportOPMLTask = nil
                    self?.opmlExportFailed = true
                }
            }
        }
    }
    
    @RealmBackgroundActor
    func add(rssURL: URL, title: String?, toCategory categoryRef: ThreadSafeReference<FeedCategory>? = nil) async throws {
        let (feedID, categoryID) = try await LibraryDataManager.shared.addRSSFeed(
            rssURL: rssURL, title: title, toCategory: categoryRef, realmConfiguration: realmConfiguration
        )
        try await { @MainActor in
            let realm = try await RealmWriteExecutionProtection.open(configuration: realmConfiguration)
            await realm.asyncRefresh()
            guard let category = realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID),
                  !category.isDeleted,
                  let feed = realm.object(ofType: Feed.self, forPrimaryKey: feedID) else { return }
            selectFeed(feed, inCategory: categoryID)
        }()
    }
    
    @RealmBackgroundActor
    func duplicate(feed: ThreadSafeReference<Feed>, inCategory category: ThreadSafeReference<FeedCategory>, overwriteExisting: Bool) async throws {
        guard let newFeedID = try await LibraryDataManager.shared.duplicateFeed(
            feed,
            inCategory: category,
            overwriteExisting: overwriteExisting,
            realmConfiguration: realmConfiguration
        ) else { return }
        try await { @MainActor in
            let realm = try await RealmWriteExecutionProtection.open(configuration: realmConfiguration)
            await realm.asyncRefresh()
            guard let newFeed = realm.object(ofType: Feed.self, forPrimaryKey: newFeedID),
                  let categoryID = newFeed.categoryID,
                  let category = realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID),
                  !category.isDeleted else { return }
            selectFeed(newFeed, inCategory: categoryID)
        }()
    }
}
