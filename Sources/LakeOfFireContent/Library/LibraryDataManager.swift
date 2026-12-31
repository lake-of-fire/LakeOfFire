import Foundation
import LakeOfFireCore
import OPML
import RealmSwift
import BigSyncKit
import Combine
import SwiftUIWebView
import BackgroundAssets
import OrderedCollections
import SwiftUIDownloads
import RealmSwiftGaps

public let libraryDataQueue = DispatchQueue(label: "LibraryDataQueue")

enum LibraryConfigurationConsolidationError: Error {
    case missingPrimaryAfterConsolidation
    case configurationChangedDuringImport
}

enum LibraryFeedCreationError: LocalizedError {
    case categoryUnavailable

    var errorDescription: String? {
        "The selected library category is no longer available."
    }
}

private struct LibraryAdmissionKey: Comparable, Sendable {
    let createdAt: Date
    let resolutionRank: Int
    let sourceConfigurationID: String
    let sourceOrdinal: Int
    let targetID: String

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        if lhs.resolutionRank != rhs.resolutionRank {
            return lhs.resolutionRank < rhs.resolutionRank
        }
        if lhs.sourceConfigurationID != rhs.sourceConfigurationID {
            return lhs.sourceConfigurationID < rhs.sourceConfigurationID
        }
        if lhs.sourceOrdinal != rhs.sourceOrdinal {
            return lhs.sourceOrdinal < rhs.sourceOrdinal
        }
        return lhs.targetID < rhs.targetID
    }
}

private struct LibraryAdmissionCandidate: Sendable {
    let id: UUID
    let key: LibraryAdmissionKey
}


func orderedUniqueIdentifiers<Identifier: Hashable>(
    _ identifiers: [Identifier]
) -> [Identifier] {
    var seen = Set<Identifier>()
    return identifiers.filter { seen.insert($0).inserted }
}

/// Retains the existing consolidation placement rule while eliminating duplicate
/// identifiers: incoming-only identifiers are inserted as one ordered block after
/// the last identifier already shared with the primary, or appended when there is
/// no shared identifier.
/// Consolidates library identity using immutable admission keys.
///
/// Preserve existing user order, admit each new ID once using `(createdAt, UUID)`,
/// retain unresolved IDs across partial delivery, and never use `modifiedAt` as
/// survivor, ownership, or relationship-order input.
func mergeLibraryConfigurationIdentifiers<Identifier: Hashable>(
    primary: [Identifier],
    incoming: [Identifier]
) -> [Identifier] {
    var result = orderedUniqueIdentifiers(primary)
    let incoming = orderedUniqueIdentifiers(incoming)
    let existingIdentifiers = Set(result)
    let newIdentifiers = incoming.filter {
        !existingIdentifiers.contains($0)
    }
    guard !newIdentifiers.isEmpty else { return result }

    let incomingIdentifiers = Set(incoming)
    if let insertionAnchor = result.lastIndex(where: {
        incomingIdentifiers.contains($0)
    }) {
        result.insert(contentsOf: newIdentifiers, at: insertionAnchor + 1)
    } else {
        result.append(contentsOf: newIdentifiers)
    }
    return result
}

//extension URL: FailableCustomPersistable {
//    public typealias PersistedType = String
//
//    public init?(persistedValue: String) {
//        if persistedValue.isEmpty || URL(string: persistedValue) == nil {
//            self.init(string: "about:blank")
//        } else {
//            self.init(string: persistedValue)
//        }
//    }
//
//    public var persistableValue: String {
//        absoluteString
//    }
//
//    public static func _rlmDefaultValue() -> Self {
//        .init(string: "about:blank")!
//    }
//}

public class LibraryConfiguration: Object, UnownedSyncableObject, ChangeMetadataRecordable {
    public static var securityApplicationGroupIdentifier = ""
    public static var downloadstDirectoryName = "library-configuration"
    public static var opmlURLs = [URL]()

    @Persisted(primaryKey: true) public var id = UUID()
    @Persisted public var opmlLastImportedAt: Date?
    
    @Persisted public var categoryIDs: RealmSwift.List<UUID>
    @Persisted public var userScriptIDs: RealmSwift.List<UUID>
    
    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var isDeleted = false
    
    public static let defaultSystemScripts: [WebViewUserScript] = [
        Readability.shared.userScript,
        ReadabilityImagesUserScript.shared.userScript,
    ]

    public lazy var systemScripts: [WebViewUserScript] = Self.defaultSystemScripts

    public var needsSyncToAppServer: Bool {
        return false
    }
    
    public func getUserCategories() -> [FeedCategory]? {
        return getCategories()?.filter { $0.opmlURL == nil }
    }
    
    public func getActiveCategories() -> [FeedCategory]? {
        return getCategories()?.filter { !$0.isArchived }
    }

    @MainActor
    public var downloadables: Set<Downloadable> {
        Self.configuredDownloadables
    }

    /// Download descriptors depend only on process configuration, not managed
    /// Realm fields. Keeping their construction static avoids sending a managed
    /// `LibraryConfiguration` across actors merely to read this value.
    @MainActor
    public static var configuredDownloadables: Set<Downloadable> {
        guard !Self.securityApplicationGroupIdentifier.isEmpty else { fatalError("securityApplicationGroupIdentifier unset") }
        return Set(Self.opmlURLs.compactMap { url in
            if let downloadable = DownloadController.shared.assuredDownloads.first(where: { $0.url == url }) {
                return downloadable
            } else {
                return Downloadable(
                    name: "App Data (\(url.lastPathComponent))",
                    destination: .documents(
                        parentDirectoryName: Self.downloadstDirectoryName,
                        groupIdentifier: Self.securityApplicationGroupIdentifier
                    ),
                    url: url)
            }
        })
    }
    
    public func getCategories(includingDeleted: Bool = false) -> [FeedCategory]? {
        guard !isInvalidated, let realm else {
            if !isInvalidated {
                print("Warning: Unexpectedly unmanaged object")
            }
            return nil
        }
        let categories = categoryIDs.compactMap { realm.object(ofType: FeedCategory.self, forPrimaryKey: $0) }
        if includingDeleted {
            return categories.map { $0 }
        }
        return categories.filter { !$0.isDeleted }
    }
    
    public func getUserScripts() -> [UserScript]? {
        guard !isInvalidated, let realm else {
            if !isInvalidated {
                print("Warning: Unexpectedly unmanaged object")
            }
            return nil
        }
        return userScriptIDs.compactMap { realm.object(ofType: UserScript.self, forPrimaryKey: $0) } .filter { !$0.isDeleted }
    }

    @RealmBackgroundActor
    public static func needsMembershipReconciliation(
        _ primary: LibraryConfiguration,
        in realm: Realm
    ) -> Bool {
        var seenCategoryIDs = Set<UUID>()
        for id in primary.categoryIDs {
            if !seenCategoryIDs.insert(id).inserted {
                return true
            }
            if let category = realm.object(ofType: FeedCategory.self, forPrimaryKey: id),
               category.isDeleted || category.isArchived {
                return true
            }
        }
        for category in realm.objects(FeedCategory.self).where({ !$0.isDeleted && !$0.isArchived }) {
            if !seenCategoryIDs.contains(category.id) {
                return true
            }
        }
        var seenScriptIDs = Set<UUID>()
        for id in primary.userScriptIDs {
            if !seenScriptIDs.insert(id).inserted {
                return true
            }
            if let script = realm.object(ofType: UserScript.self, forPrimaryKey: id),
               script.isDeleted {
                return true
            }
        }
        for script in realm.objects(UserScript.self).where({ !$0.isDeleted }) {
            if !seenScriptIDs.contains(script.id) {
                return true
            }
        }
        return false
    }

    /// Reconciles current script membership while the caller owns this Realm's
    /// writer. Replacing the value list avoids index invalidation when synced
    /// duplicate references all point at one deleted script.
    func reconcileUserScriptIDs(at timestamp: Date = Date()) throws {
        guard let realm, !isDeleted else { return }
        precondition(realm.isInWriteTransaction)
        let currentIDs = Array(userScriptIDs)
        let scripts = Array(realm.objects(UserScript.self))
        let deletedIDs = Set(scripts.filter(\.isDeleted).map(\.id))
        var finalIDs = orderedUniqueIdentifiers(currentIDs).filter {
            !deletedIDs.contains($0)
        }
        var present = Set(finalIDs)
        for script in scripts where !script.isDeleted {
            if present.insert(script.id).inserted {
                finalIDs.append(script.id)
            }
        }
        guard finalIDs != currentIDs else { return }
        userScriptIDs.removeAll()
        userScriptIDs.append(objectsIn: finalIDs)
        try refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
    }

//    @available(macOS 13.0, iOS 16.1, *)
//    public func pendingBackgroundAssetDownloads() -> Set<BADownload> {
//        let downloadables = downloadables
//        Task.detached { @MainActor in
//            await DownloadController.shared.ensureDownloaded(downloadables)
//        }
//        return Set(downloadables.compactMap({ $0.backgroundAssetDownload(applicationGroupIdentifier: Self.securityApplicationGroupIdentifier)}))
//    }
    
    public func getActiveWebViewUserScripts() -> [WebViewUserScript]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        return Array(getUserScripts()?.filter { !$0.isArchived }.compactMap { $0.getWebViewUserScript() } ?? [])
    }
//    
//    public static func get() throws -> LibraryConfiguration? {
//        let realm = try Realm(configuration: LibraryDataManager.realmConfiguration)
//        if let configuration = realm.objects(LibraryConfiguration.self).sorted(by: \.modifiedAt, ascending: true).first(where: { !$0.isDeleted }) {
//            return configuration
//        }
//        return nil
//    }
//    
//    @RealmBackgroundActor
//    public static func get() async throws -> LibraryConfiguration? {
//        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: LibraryDataManager.realmConfiguration) else { return nil }
//        if let configuration = realm.objects(LibraryConfiguration.self).sorted(by: \.modifiedAt, ascending: true).first(where: { !$0.isDeleted }) {
//            return configuration
//        }
//        return nil
//    }
//    
//    @MainActor
//    public static func getOnMain() async throws -> LibraryConfiguration? {
//        let realm = try await Realm(configuration: LibraryDataManager.realmConfiguration, actor: MainActor.shared)
//        if let configuration = realm.objects(LibraryConfiguration.self).sorted(by: \.modifiedAt, ascending: true).first(where: { !$0.isDeleted }) {
//            return configuration
//        }
//        return nil
//    }
    
    @RealmBackgroundActor
    public static func getConsolidatedOrCreate(
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration
    ) async throws -> LibraryConfiguration {
        try await getConsolidatedOrCreate(
            realmConfiguration: realmConfiguration, repairingMembership: true
        )
    }

    /// Import publishes only its own relationships after identity matching.
    /// General library repair must not remove archived slots or admit unrelated
    /// orphan rows before an additive import can reject an ambiguous identity.
    @RealmBackgroundActor
    static func getConsolidatedOrCreate(
        realmConfiguration: Realm.Configuration,
        repairingMembership: Bool
    ) async throws -> LibraryConfiguration {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(
            for: realmConfiguration
        )
        let resolvedPrimaryID = try await realm.asyncWritePreservingOwnership {
            try consolidateOrCreate(in: realm, repairingMembership: repairingMembership, at: Date()).id
        }

        if let primary = realm.object(
            ofType: LibraryConfiguration.self,
            forPrimaryKey: resolvedPrimaryID
        ), !primary.isDeleted {
            return primary
        }
        if let replacement = Array(
            realm.objects(LibraryConfiguration.self).where { !$0.isDeleted }
        ).sorted(by: { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }).first {
            return replacement
        }
        throw LibraryConfigurationConsolidationError
            .missingPrimaryAfterConsolidation
    }

    /// Selects and repairs the primary inside the caller's owned write. Newly
    /// inserted members participate in ordinary repair. Supply their IDs to
    /// initialize membership when there is no configuration to repair.
    @RealmBackgroundActor
    fileprivate static func consolidateOrCreate(
        in realm: Realm,
        repairingMembership: Bool = true,
        newCategoryID: UUID? = nil,
        newScriptID: UUID? = nil,
        at timestamp: Date
    ) throws -> LibraryConfiguration {
        // Selection and consolidation share the same owned transaction.
        // A queued caller must not choose a provisional primary, miss a
        // predecessor's committed configuration, or return an unmanaged
        // fallback after a foreign transaction rolls back.
        let configurations = Array(
            realm.objects(LibraryConfiguration.self).where { !$0.isDeleted }
        ).sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        let primary: LibraryConfiguration
        let createdPrimary: Bool
        if let existing = configurations.first {
            primary = existing
            createdPrimary = false
        } else {
            let configuration = LibraryConfiguration()
            if let newCategoryID { configuration.categoryIDs.append(newCategoryID) }
            if let newScriptID { configuration.userScriptIDs.append(newScriptID) }
            realm.add(configuration)
            if !repairingMembership {
                try configuration.refreshChangeMetadataThrowing(
                    explicitlyModified: true,
                    at: timestamp
                )
                return configuration
            }
            primary = configuration
            createdPrimary = true
        }
        let duplicateIDs = configurations.dropFirst().map(\.id)
        if !repairingMembership, duplicateIDs.isEmpty {
            return primary
        }

        func normalizedExistingCategories() -> [UUID] {
            orderedUniqueIdentifiers(Array(primary.categoryIDs)).filter { id in
                guard let category = realm.object(
                    ofType: FeedCategory.self,
                    forPrimaryKey: id
                ) else {
                    // Preserve unresolved current relationships across bounded
                    // CloudKit delivery; absence is not a deletion decision.
                    return true
                }
                return !category.isDeleted && (!repairingMembership || !category.isArchived)
            }
        }

        func normalizedExistingScripts() -> [UUID] {
            // Disabled scripts remain library members so they can be
            // re-enabled and exported. Execution filters them separately.
            orderedUniqueIdentifiers(Array(primary.userScriptIDs)).filter { id in
                guard let script = realm.object(
                    ofType: UserScript.self,
                    forPrimaryKey: id
                ) else {
                    return true
                }
                return !script.isDeleted
            }
        }

        var finalCategoryIDs = normalizedExistingCategories()
        var finalScriptIDs = normalizedExistingScripts()
        let existingCategoryIDs = Set(finalCategoryIDs)
        let existingScriptIDs = Set(finalScriptIDs)
        var categoryCandidates: [UUID: LibraryAdmissionCandidate] = [:]
        var scriptCandidates: [UUID: LibraryAdmissionCandidate] = [:]

        func register(
            id: UUID,
            key: LibraryAdmissionKey,
            in candidates: inout [UUID: LibraryAdmissionCandidate]
        ) {
            if let existing = candidates[id], existing.key <= key {
                return
            }
            candidates[id] = LibraryAdmissionCandidate(id: id, key: key)
        }

        for duplicateID in duplicateIDs {
            guard let configuration = realm.object(
                ofType: LibraryConfiguration.self,
                forPrimaryKey: duplicateID
            ), !configuration.isDeleted else {
                continue
            }

            for (ordinal, id) in configuration.categoryIDs.enumerated()
                where !existingCategoryIDs.contains(id) {
                if let category = realm.object(
                    ofType: FeedCategory.self,
                    forPrimaryKey: id
                ) {
                    guard !category.isDeleted, (!repairingMembership || !category.isArchived) else { continue }
                    register(
                        id: id,
                        key: LibraryAdmissionKey(
                            createdAt: category.createdAt,
                            resolutionRank: 0,
                            sourceConfigurationID: "",
                            sourceOrdinal: 0,
                            targetID: id.uuidString
                        ),
                        in: &categoryCandidates
                    )
                } else {
                    register(
                        id: id,
                        key: LibraryAdmissionKey(
                            createdAt: configuration.createdAt,
                            resolutionRank: 1,
                            sourceConfigurationID: configuration.id.uuidString,
                            sourceOrdinal: ordinal,
                            targetID: id.uuidString
                        ),
                        in: &categoryCandidates
                    )
                }
            }

            for (ordinal, id) in configuration.userScriptIDs.enumerated()
                where !existingScriptIDs.contains(id) {
                if let script = realm.object(
                    ofType: UserScript.self,
                    forPrimaryKey: id
                ) {
                    guard !script.isDeleted else { continue }
                    register(
                        id: id,
                        key: LibraryAdmissionKey(
                            createdAt: script.createdAt,
                            resolutionRank: 0,
                            sourceConfigurationID: "",
                            sourceOrdinal: 0,
                            targetID: id.uuidString
                        ),
                        in: &scriptCandidates
                    )
                } else {
                    register(
                        id: id,
                        key: LibraryAdmissionKey(
                            createdAt: configuration.createdAt,
                            resolutionRank: 1,
                            sourceConfigurationID: configuration.id.uuidString,
                            sourceOrdinal: ordinal,
                            targetID: id.uuidString
                        ),
                        in: &scriptCandidates
                    )
                }
            }
        }

        // Orphan eligibility is evaluated inside the final transaction. Only
        // stable IDs cross suspension; stale managed objects and pre-await
        // archive/deletion decisions are never reused.
        for category in realm.objects(FeedCategory.self).where({
            !$0.isDeleted && !$0.isArchived
        }) where repairingMembership && !existingCategoryIDs.contains(category.id) {
            register(
                id: category.id,
                key: LibraryAdmissionKey(
                    createdAt: category.createdAt,
                    resolutionRank: 0,
                    sourceConfigurationID: "",
                    sourceOrdinal: 0,
                    targetID: category.id.uuidString
                ),
                in: &categoryCandidates
            )
        }
        for script in realm.objects(UserScript.self).where({
            !$0.isDeleted
        }) where repairingMembership && !existingScriptIDs.contains(script.id) {
            register(
                id: script.id,
                key: LibraryAdmissionKey(
                    createdAt: script.createdAt,
                    resolutionRank: 0,
                    sourceConfigurationID: "",
                    sourceOrdinal: 0,
                    targetID: script.id.uuidString
                ),
                in: &scriptCandidates
            )
        }

        finalCategoryIDs.append(
            contentsOf: categoryCandidates.values.sorted {
                $0.key < $1.key
            }.map(\.id)
        )
        finalScriptIDs.append(
            contentsOf: scriptCandidates.values.sorted {
                $0.key < $1.key
            }.map(\.id)
        )
        finalCategoryIDs = orderedUniqueIdentifiers(finalCategoryIDs)
        finalScriptIDs = orderedUniqueIdentifiers(finalScriptIDs)

        let currentCategoryIDs = Array(primary.categoryIDs)
        let currentScriptIDs = Array(primary.userScriptIDs)
        var primaryChanged = false
        if finalCategoryIDs != currentCategoryIDs {
            primary.categoryIDs.removeAll()
            primary.categoryIDs.append(objectsIn: finalCategoryIDs)
            primaryChanged = true
        }
        if finalScriptIDs != currentScriptIDs {
            primary.userScriptIDs.removeAll()
            primary.userScriptIDs.append(objectsIn: finalScriptIDs)
            primaryChanged = true
        }
        if createdPrimary || primaryChanged {
            try primary.refreshChangeMetadataThrowing(
                explicitlyModified: true,
                at: timestamp
            )
        }

        for duplicateID in duplicateIDs {
            guard let duplicate = realm.object(
                ofType: LibraryConfiguration.self,
                forPrimaryKey: duplicateID
            ), !duplicate.isDeleted else {
                continue
            }
            duplicate.isDeleted = true
            try duplicate.refreshChangeMetadataThrowing(
                explicitlyModified: true,
                at: timestamp
            )
        }
        return primary
    }

    public override init() {
        super.init()
    }
}

extension OPMLEntry {
    func attributeBoolValue(_ name: String) -> Bool? {
        guard let value = attributes?.first(where: { $0.name == name })?.value else { return nil }
        return value == "true"
    }
    
    func attributeStringValue(_ name: String) -> String? {
        return attributes?.first(where: { $0.name == name })?.value
    }

    public func attributeUUIDValue(_ name: String) -> UUID? {
        return attributeStringValue(name).flatMap(UUID.init(uuidString:))
    }
}

public class LibraryDataManager: NSObject {
    public static let shared = LibraryDataManager()
    
    public static var realmConfiguration: Realm.Configuration = .defaultConfiguration

    @MainActor private static let usernameChanges = PassthroughSubject<Void, Never>()

    @MainActor public static var currentUsername: String? = nil {
        didSet {
            guard currentUsername != oldValue else { return }
            usernameChanges.send()
        }
    }

    /// Withdraws exports at an account boundary, including when username
    /// lookup is still pending and the previous export had no owner name.
    @MainActor public static func clearOPMLOwnerForAccountChange() {
        if currentUsername == nil { usernameChanges.send() }
        else { currentUsername = nil }
    }

    /// Publishes owner invalidation synchronously, after any username change.
    @MainActor public static var currentUsernameChanges: AnyPublisher<Void, Never> {
        usernameChanges.eraseToAnyPublisher()
    }

    private var importOPMLTask: Task<(), Error>?

    static func isCurrentAppVersionAtLeast(_ minimumVersion: String) -> Bool {
        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            ?? "0"
        return compareVersion(currentVersion, minimumVersion) != .orderedAscending
    }

    static func compareVersion(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhsComponents = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let rhsComponents = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(lhsComponents.count, rhsComponents.count) {
            let lhsValue = index < lhsComponents.count ? lhsComponents[index] : 0
            let rhsValue = index < rhsComponents.count ? rhsComponents[index] : 0
            if lhsValue < rhsValue { return .orderedAscending }
            if lhsValue > rhsValue { return .orderedDescending }
        }
        return .orderedSame
    }
    
    @RealmBackgroundActor
    var realmCancellables = Set<AnyCancellable>()
    @MainActor
    var cancellables = Set<AnyCancellable>()

    private static let attributeCharacterSet: CharacterSet = CharacterSet.alphanumerics
        .union(.punctuationCharacters)
        .union(.symbols)
        .union(.whitespaces)
        .subtracting(CharacterSet(charactersIn: "%"))
    private static let allowedDomainAttributeCharacterSet: CharacterSet = attributeCharacterSet
        .subtracting(CharacterSet(charactersIn: ","))
    
    public override convenience init() {
        self.init(observesChanges: true)
    }

    /// Optional startup gate installed by the host app so automatic OPML
    /// imports wait until initial CloudKit dataset admission has settled on a
    /// fresh device (preventing false dataset conflicts from default OPML rows).
    nonisolated(unsafe) public static var waitForStartupWriteAdmission: (@Sendable () async -> Void)?

    /// Allows explicit operations without subscribing to process-global services.
    public init(observesChanges: Bool) {
        super.init()
        guard observesChanges else { return }

        // TODO: Optimize a lil by only importing changed downloads, not reapplying all downloads on any one changing. Tho it's nice to ensure DLs continuously correctly placed.
        Task { @MainActor in
            DownloadController.shared.$finishedDownloads
                .debounceLeadingTrailing(for: .seconds(0.25), scheduler: RunLoop.main)
                .sink(receiveValue: { [weak self] feedDownloads in
                    guard let self = self else { return }
                    importOPMLTask?.cancel()
                    importOPMLTask = Task { @RealmBackgroundActor [weak self] in
                        let opmlDownloads = feedDownloads.filter({ $0.url.lastPathComponent.hasSuffix(".opml") })
                        //                    let libraryConfiguration = try await LibraryConfiguration.get()
                        for download in opmlDownloads {
                            try Task.checkCancellation()
                            //                        if (download.finishedDownloadingDuringCurrentLaunchAt == nil && (download.lastDownloaded ?? Date.distantPast) > libraryConfiguration?.opmlLastImportedAt ?? Date.distantPast) || ((download.finishedDownloadingDuringCurrentLaunchAt ?? .distantPast) > (download.finishedLoadingDuringCurrentLaunchAt ?? .distantPast)) {
                            // ^ Re-enable reloading on every launch:
                            if download.finishedLoadingDuringCurrentLaunchAt == nil || (download.finishedDownloadingDuringCurrentLaunchAt ?? .distantPast) > (download.finishedLoadingDuringCurrentLaunchAt ?? .distantPast) {
                                if let gate = LibraryDataManager.waitForStartupWriteAdmission {
                                    await gate()
                                    try Task.checkCancellation()
                                }
                                do {
                                    try await self?.importOPML(download: download)
                                } catch is CancellationError {
                                    throw CancellationError()
                                } catch {
                                    print("Failed to import downloaded library OPML: \(error)")
                                }
                            }
                        }
                    }
                })
                .store(in: &cancellables)
        }
        
        //        DownloadController.shared.finishedDownloads.publisher
        //            .print("FOOBAR ")
        //            .collect()
        //            .removeDuplicates()
        //            .combineLatest(DownloadController.shared.failedDownloads.publisher.collect().removeDuplicates())
        //            .compactMap { (finishedDownloads: [Downloadable], failedDownloads: [Downloadable]) -> [Downloadable]? in
        //                if LibraryConfiguration.getOrCreate().downloadables.allSatisfy({
        //                    finishedDownloads.contains($0) || failedDownloads.contains($0)
        //                }) {
        //                    return finishedDownloads.filter {
        //                        LibraryConfiguration.getOrCreate().downloadables.contains($0)
        //                    }
        //                }
        //                return nil
        //            }
        //            .removeDuplicates()
        //            .sink(receiveValue: { [weak self] feedDownloads in
        //                Task.detached { [weak self] in
        //                    for download in feedDownloads {
        //                        print(download.url)
        //                        do {
        //                            try self?.importOPML(download: download)
        //                        } catch {
        //                            print("Failed to import OPML downloaded from \(download.url). Error: \(error.localizedDescription)")
        //                        }
        //                    }
        //                }
        //            })
        //            .store(in: &cancellables)
        
        let realmConfiguration = Self.realmConfiguration
        Task { @RealmBackgroundActor in
            guard realmConfiguration.fileURL != nil || realmConfiguration.inMemoryIdentifier != nil else { return }
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
            
            realm.objects(LibraryConfiguration.self)
                .collectionPublisher
                .subscribe(on: libraryDataQueue)
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(0.3), scheduler: libraryDataQueue)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @RealmBackgroundActor [weak self] in
                        guard let self = self else { return }
                        do {
                            try await refreshScripts(realmConfiguration: realmConfiguration)
                        } catch {
                            print("Failed to reconcile library scripts: \(error)")
                        }
                    }
                })
                .store(in: &realmCancellables)
            
            realm.objects(UserScript.self)
                .collectionPublisher
                .subscribe(on: libraryDataQueue)
                .map { @Sendable _ in }
                .debounceLeadingTrailing(for: .seconds(0.3), scheduler: libraryDataQueue)
                .sink(receiveCompletion: { @Sendable _ in }, receiveValue: { @Sendable [weak self] _ in
                    Task { @RealmBackgroundActor [weak self] in
                        guard let self = self else { return }
                        do {
                            try await refreshScripts(realmConfiguration: realmConfiguration)
                        } catch {
                            print("Failed to reconcile library scripts: \(error)")
                        }
                    }
                })
                .store(in: &realmCancellables)
        }
    }
    
    @RealmBackgroundActor
    func refreshScripts(realmConfiguration: Realm.Configuration) async throws {
        // Realm collection publishers emit an initial empty snapshot. Do not
        // create a library configuration merely because an observer was
        // attached to a freshly opened, explicitly scoped Realm. A later
        // script/configuration write will publish again and perform the normal
        // consolidation, while callers that intentionally create library data
        // still use the explicit configuration passed to their operation.
        let realm = try await RealmBackgroundActor.shared.cachedRealm(
            for: realmConfiguration
        )
        let hasCommittedLibraryData = {
            if !realm.isInWriteTransaction { realm.refresh() }
            let snapshot = realm.freeze()
            return !snapshot.objects(LibraryConfiguration.self).where({ !$0.isDeleted }).isEmpty
                || !snapshot.objects(UserScript.self).where({ !$0.isDeleted }).isEmpty
        }()
        guard hasCommittedLibraryData else {
            return
        }
        try await realm.asyncWritePreservingOwnership {
            let timestamp = Date()
            let configuration = try LibraryConfiguration.consolidateOrCreate(in: realm, at: timestamp)
            try configuration.reconcileUserScriptIDs(at: timestamp)
        }
    }

    @RealmBackgroundActor
    public func createEmptyCategory(
        addToLibrary: Bool,
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration
    ) async throws -> UUID {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        return try await realm.asyncWritePreservingOwnership {
            try createCategory(in: realm, addToLibrary: addToLibrary, at: Date()).id
        }
    }

    @RealmBackgroundActor
    private func createCategory(
        in realm: Realm,
        addToLibrary: Bool,
        title: String? = nil,
        at timestamp: Date
    ) throws -> FeedCategory {
        let category = FeedCategory()
        if let title { category.title = title }
        realm.add(category, update: .modified)
        try category.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
        if addToLibrary {
            _ = try LibraryConfiguration.consolidateOrCreate(in: realm, newCategoryID: category.id, at: timestamp)
        }
        return category
    }

    @RealmBackgroundActor
    public func createEmptyFeed(
        inCategory category: ThreadSafeReference<FeedCategory>,
        realmConfiguration: Realm.Configuration = ReaderContentLoader.feedEntryRealmConfiguration
    ) async throws -> UUID? {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        try await waitForReferenceResolution(in: realm)
        guard let category = realm.resolve(category) else { return nil }
        return try await realm.asyncWritePreservingOwnership {
            guard !category.isInvalidated, !category.isDeleted else { return nil }
            return try createFeed(in: realm, categoryID: category.id, at: Date())
        }
    }

    /// Realm forbids resolving a ThreadSafeReference in a write. If a
    /// suspended writer owns the cached handle, queue behind it before
    /// resolving once, then recheck the resolved row in the actual write.
    @RealmBackgroundActor
    private func waitForReferenceResolution(in realm: Realm) async throws {
        while realm.isInWriteTransaction {
            try Task.checkCancellation()
            try await realm.asyncWritePreservingOwnership {}
        }
    }

    @RealmBackgroundActor
    public func addRSSFeed(
        rssURL: URL,
        title: String?,
        toCategory category: ThreadSafeReference<FeedCategory>?,
        realmConfiguration: Realm.Configuration
    ) async throws -> (feedID: UUID, categoryID: UUID) {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        let selectedCategory: FeedCategory?
        if let category {
            try await waitForReferenceResolution(in: realm)
            guard let resolved = realm.resolve(category) else {
                throw LibraryFeedCreationError.categoryUnavailable
            }
            selectedCategory = resolved
        } else {
            selectedCategory = nil
        }
        return try await realm.asyncWritePreservingOwnership {
            let timestamp = Date()
            let categoryID: UUID
            if let existing = selectedCategory {
                guard !existing.isInvalidated, !existing.isDeleted else {
                    throw LibraryFeedCreationError.categoryUnavailable
                }
                categoryID = existing.id
            } else {
                categoryID = try createCategory(
                    in: realm, addToLibrary: true, title: "My Library", at: timestamp
                ).id
            }
            let feedID = try createFeed(
                in: realm, categoryID: categoryID, rssURL: rssURL, title: title, at: timestamp
            )
            return (feedID, categoryID)
        }
    }

    @RealmBackgroundActor
    private func createFeed(
        in realm: Realm,
        categoryID: UUID,
        rssURL: URL? = nil,
        title: String? = nil,
        at timestamp: Date
    ) throws -> UUID {
        let feed = Feed()
        feed.categoryID = categoryID
        feed.meaningfulContentMinLength = 0
        if let rssURL { feed.rssUrl = rssURL }
        if let title { feed.title = title }
        realm.add(feed, update: .modified)
        try feed.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
        return feed.id
    }

    @RealmBackgroundActor
    public func getOrCreateAppFeed(
        rssURL: URL,
        isReaderModeByDefault: Bool,
        rssContainsFullContent: Bool,
        title: String? = nil,
        iconURL: URL? = nil,
        realmConfiguration: Realm.Configuration = ReaderContentLoader.feedEntryRealmConfiguration
    ) async throws -> Feed? {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        let feedID = try await realm.asyncWritePreservingOwnership {
            // Selection, no-op decisions and duplicate retirement belong to
            // this writer. A live preflight can otherwise retain a provisional
            // feed invalidated by a predecessor's rollback, or create a second
            // feed after that rollback restores the original canonical row.
            let existingAppFeeds = Array(realm.objects(Feed.self)
                .where { !$0.isDeleted && $0.categoryID == nil }
                .filter { $0.rssUrl == rssURL })
            let timestamp = Date()
            let feed: Feed
            if let existing = existingAppFeeds.first {
                feed = existing
                let shouldUpdateTitle = title.map { feed.title != $0 } ?? false
                let shouldUpdateIcon = iconURL.map { feed.iconUrl != $0 } ?? false
                if feed.meaningfulContentMinLength != 0 ||
                    feed.isReaderModeByDefault != isReaderModeByDefault ||
                    feed.rssContainsFullContent != rssContainsFullContent ||
                    !feed.deleteOrphans || feed.isArchived ||
                    shouldUpdateTitle || shouldUpdateIcon {
                    feed.deleteOrphans = true
                    feed.isArchived = false
                    feed.meaningfulContentMinLength = 0
                    feed.isReaderModeByDefault = isReaderModeByDefault
                    feed.rssContainsFullContent = rssContainsFullContent
                    if let title { feed.title = title }
                    if let iconURL { feed.iconUrl = iconURL }
                    try feed.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                }
                for duplicate in existingAppFeeds.dropFirst() {
                    duplicate.isDeleted = true
                    try duplicate.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                }
            } else {
                feed = Feed()
                feed.deleteOrphans = true
                feed.rssUrl = rssURL
                if let title { feed.title = title }
                if let iconURL { feed.iconUrl = iconURL }
                feed.meaningfulContentMinLength = 0
                feed.isReaderModeByDefault = isReaderModeByDefault
                feed.rssContainsFullContent = rssContainsFullContent
                realm.add(feed, update: .modified)
                try feed.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            }
            return feed.id
        }
        guard let feed = realm.object(ofType: Feed.self, forPrimaryKey: feedID),
              !feed.isDeleted else { return nil }
        return feed
    }
    
    @RealmBackgroundActor
    public func duplicateFeed(
        _ feed: ThreadSafeReference<Feed>,
        inCategory category: ThreadSafeReference<FeedCategory>,
        overwriteExisting: Bool,
        realmConfiguration: Realm.Configuration = ReaderContentLoader.feedEntryRealmConfiguration
    ) async throws -> UUID? {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        try await waitForReferenceResolution(in: realm)
        guard let category = realm.resolve(category), let feed = realm.resolve(feed) else { return nil }
        return try await realm.asyncWritePreservingOwnership {
            guard !category.isInvalidated, !category.isDeleted, !feed.isInvalidated, !feed.isDeleted else { return nil }
            let existing = category.getFeeds()?.first { $0.rssUrl == feed.rssUrl && $0.id != feed.id }
            let value = try JSONDecoder().decode(Feed.self, from: JSONEncoder().encode(feed))
            value.id = (overwriteExisting ? existing?.id : nil) ?? UUID()
            value.isDeleted = false
            value.isArchived = false
            value.categoryID = category.id
            value.directoryID = overwriteExisting ? existing?.directoryID : nil
            value.ordinal = overwriteExisting ? existing?.ordinal : nil
            let duplicatedFeed = realm.create(Feed.self, value: value, update: .modified)
            try duplicatedFeed.refreshChangeMetadataThrowing(explicitlyModified: true)
            return duplicatedFeed.id
        }
    }
    
    @RealmBackgroundActor
    public func createEmptyScript(
        addToLibrary: Bool,
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration
    ) async throws -> UUID {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        let script = UserScript()
        script.title = ""
        let scriptID = script.id
        try await realm.asyncWritePreservingOwnership {
            let timestamp = Date()
            realm.add(script, update: .modified)
            try script.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            if addToLibrary {
                _ = try LibraryConfiguration.consolidateOrCreate(in: realm, newScriptID: scriptID, at: timestamp)
            }
        }
        return scriptID
    }
    
    @RealmBackgroundActor
    public func syncFromServers(isWaiting: Bool) async throws {
        // Creating/consolidating the Realm row remains part of this operation, but
        // the descriptors themselves contain no Realm-backed state.
        _ = try await LibraryConfiguration.getConsolidatedOrCreate()
        Task { @MainActor in
            await DownloadController.shared.ensureDownloaded(
                LibraryConfiguration.configuredDownloadables
            )
        }
    }
    
    public func importOPML(
        fileURLs: [URL],
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration
    ) async {
        _ = await importOPMLWithResult(fileURLs: fileURLs, realmConfiguration: realmConfiguration)
    }

    /// Continues past individual file errors and returns the outcome for the entire selection.
    public func importOPMLWithResult(
        fileURLs: [URL],
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration
    ) async -> OPMLImportResult {
        await importOPML(
            fileURLs: fileURLs,
            realmConfiguration: realmConfiguration,
            afterImportingFile: nil
        )
    }

    // Keep the completed-file boundary observable without replacing the real
    // single-file importer or relying on Realm notification timing in tests.
    @discardableResult
    func importOPML(
        fileURLs: [URL],
        realmConfiguration: Realm.Configuration,
        afterImportingFile: (@Sendable (URL) async -> Void)?
    ) async -> OPMLImportResult {
        var completedFileURLs: [URL] = []
        var failures: [OPMLImportResult.Failure] = []
        var wasCancelled = false
        for fileURL in fileURLs {
            do {
                try Task.checkCancellation()
                try await importOPML(fileURL: fileURL, realmConfiguration: realmConfiguration)
                completedFileURLs.append(fileURL)
                await afterImportingFile?(fileURL)
            } catch is CancellationError {
                wasCancelled = true
                break
            } catch {
                let message = error.localizedDescription
                failures.append(.init(fileURL: fileURL, message: message))
                print("Failed to import OPML from local file \(fileURL.absoluteString). Error: \(message)")
            }
        }
        return OPMLImportResult(
            totalFileCount: fileURLs.count,
            completedFileURLs: completedFileURLs,
            failures: failures,
            wasCancelled: wasCancelled || Task.isCancelled
        )
    }
    
    @RealmBackgroundActor
    public func importOPML(fileURL: URL, fromDownload download: Downloadable? = nil, realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration) async throws {
        // XML owns decoding: transcoding here leaves declarations such as UTF-16
        // attached to UTF-8 bytes, rejecting valid subscription files.
        let opml = try OPML(Data(contentsOf: fileURL))
        var allImportedCategories = OrderedSet<FeedCategory>()
        var allImportedDirectories = OrderedSet<FeedDirectory>()
        var allImportedFeeds = OrderedSet<Feed>()
        var allImportedScripts = OrderedSet<UserScript>()
        let configuration = try await LibraryConfiguration.getConsolidatedOrCreate(
            realmConfiguration: realmConfiguration, repairingMembership: download != nil
        )
        guard let realm = configuration.realm else { return }
        let configurationID = configuration.id
        
        var additiveCategoryIDs = Set<UUID>()
        for entry in opml.entries {
            try Task.checkCancellation()
            let (importedCategories, importedDirectories, importedFeeds, importedScripts) = try await importOPMLEntry(entry, opml: opml, download: download, realmConfiguration: realmConfiguration,
                recordAdditiveCategory: { additiveCategoryIDs.insert($0) })
            allImportedCategories.formUnion(importedCategories)
            allImportedDirectories.formUnion(importedDirectories)
            allImportedFeeds.formUnion(importedFeeds)
            allImportedScripts.formUnion(importedScripts)
        }
        
        let allImportedCategoryIDs = allImportedCategories.map { $0.id }
        let allImportedDirectoryIDs = allImportedDirectories.map { $0.id }
        let allImportedFeedIDs = allImportedFeeds.map { $0.id }
        let allImportedScriptIDs = allImportedScripts.map { $0.id }
        
        // Script entries and subtrees are outside the import domain. Their
        // absence is not deletion evidence: retain persisted scripts and their
        // journal state. OPML-origin scripts remain excluded from execution by
        // UserScript.getWebViewUserScript().

        // Delete orphan categories
        try Task.checkCancellation()
        if let downloadURL = download?.url {
            let importedIDs = Set(allImportedCategoryIDs)
            let candidateIDs = Array(
                realm.objects(FeedCategory.self)
                    .filter { !$0.isDeleted && $0.opmlURL == downloadURL }
                    .map(\.id)
            )
            try await realm.asyncWritePreservingOwnership {
                let timestamp = Date()
                for categoryID in candidateIDs where !importedIDs.contains(categoryID) {
                    guard let category = realm.object(
                        ofType: FeedCategory.self,
                        forPrimaryKey: categoryID
                    ), !category.isDeleted,
                       category.opmlURL == downloadURL else {
                        continue
                    }
                    category.isDeleted = true
                    try category.refreshChangeMetadataThrowing(
                        explicitlyModified: true,
                        at: timestamp
                    )
                }
            }
            try Task.checkCancellation()
        }
        
        // Delete orphan feeds
        try Task.checkCancellation()
        if let downloadURL = download?.url {
            let importedIDs = Set(allImportedFeedIDs)
            let candidateIDs = Array(
                realm.objects(Feed.self)
                    .filter { !$0.isDeleted && $0.getCategory()?.opmlURL == downloadURL }
                    .map(\.id)
            )
            try await realm.asyncWritePreservingOwnership {
                let timestamp = Date()
                for feedID in candidateIDs where !importedIDs.contains(feedID) {
                    guard let feed = realm.object(
                        ofType: Feed.self,
                        forPrimaryKey: feedID
                    ), !feed.isDeleted,
                       feed.getCategory()?.opmlURL == downloadURL else {
                        continue
                    }
                    feed.isDeleted = true
                    try feed.refreshChangeMetadataThrowing(
                        explicitlyModified: true,
                        at: timestamp
                    )
                }
            }
            try Task.checkCancellation()
        }

        // Delete orphan directories
        try Task.checkCancellation()
        if let downloadURL = download?.url {
            let importedIDs = Set(allImportedDirectoryIDs)
            let candidateIDs = Array(
                realm.objects(FeedDirectory.self)
                    .filter { !$0.isDeleted && $0.opmlURL == downloadURL }
                    .map(\.id)
            )
            try await realm.asyncWritePreservingOwnership {
                let timestamp = Date()
                for directoryID in candidateIDs where !importedIDs.contains(directoryID) {
                    guard let directory = realm.object(
                        ofType: FeedDirectory.self,
                        forPrimaryKey: directoryID
                    ), !directory.isDeleted,
                       directory.opmlURL == downloadURL else {
                        continue
                    }
                    directory.isDeleted = true
                    try directory.refreshChangeMetadataThrowing(
                        explicitlyModified: true,
                        at: timestamp
                    )
                }
            }
            try Task.checkCancellation()
        }
       
        try await Self.reconcileImportedLibraryRelationships(
            configurationID: configurationID,
            categoryIDs: allImportedCategoryIDs,
            scriptIDs: allImportedScriptIDs,
            downloadURL: download?.url,
            preservingCategoryOrder: additiveCategoryIDs,
            in: realm
        )
    }

    /// Imported objects are durable before this final publication. Carry their
    /// identities into one writer turn, then derive every list position from its
    /// current state. A suspended caller never retains a Realm list index.
    @RealmBackgroundActor
    static func reconcileImportedLibraryRelationships(
        configurationID: UUID,
        categoryIDs: [UUID],
        scriptIDs: [UUID],
        downloadURL: URL?,
        preservingCategoryOrder: Set<UUID> = [],
        in realm: Realm
    ) async throws {
        try await realm.asyncWritePreservingOwnership {
            guard let configuration = realm.object(
                ofType: LibraryConfiguration.self,
                forPrimaryKey: configurationID
            ), !configuration.isDeleted else {
                throw LibraryConfigurationConsolidationError
                    .configurationChangedDuringImport
            }

            func reconciledIdentifiers(
                current: [UUID],
                imported: [UUID],
                sourceNeighborIDs: Set<UUID>,
                reorderImported: Bool,
                preservingOrder: Set<UUID> = []
            ) -> [UUID] {
                var result = orderedUniqueIdentifiers(current)
                let desired = orderedUniqueIdentifiers(imported)
                let present = Set(result)
                let additions = desired.filter { !present.contains($0) }
                let insertion = result.lastIndex(where: {
                    sourceNeighborIDs.contains($0)
                }).map { $0 + 1 } ?? result.count
                result.insert(contentsOf: additions, at: insertion)
                if reorderImported {
                    let reordered = desired.filter { !preservingOrder.contains($0) }
                    let desiredSet = Set(reordered)
                    let positions = result.indices.filter {
                        desiredSet.contains(result[$0])
                    }
                    for (position, identifier) in zip(positions, reordered) {
                        result[position] = identifier
                    }
                }
                return result
            }

            let currentCategoryIDs = Array(configuration.categoryIDs)
            let currentScriptIDs = Array(configuration.userScriptIDs)
            let importedCategoryIDs = categoryIDs.filter {
                realm.object(ofType: FeedCategory.self, forPrimaryKey: $0)
                    .map { !$0.isDeleted } ?? false
            }
            let importedScriptIDs = scriptIDs.filter {
                realm.object(ofType: UserScript.self, forPrimaryKey: $0)
                    .map { !$0.isDeleted } ?? false
            }
            let categoryNeighbors = Set(currentCategoryIDs.filter {
                guard let downloadURL,
                      let category = realm.object(
                        ofType: FeedCategory.self, forPrimaryKey: $0
                      ) else { return false }
                return !category.isDeleted && category.opmlURL == downloadURL
            })
            let scriptNeighbors = Set(currentScriptIDs.filter {
                guard let downloadURL,
                      let script = realm.object(
                        ofType: UserScript.self, forPrimaryKey: $0
                      ) else { return false }
                return !script.isDeleted && script.opmlURL == downloadURL
            })
            let finalCategoryIDs = reconciledIdentifiers(
                current: currentCategoryIDs,
                imported: importedCategoryIDs,
                sourceNeighborIDs: categoryNeighbors,
                reorderImported: true,
                preservingOrder: preservingCategoryOrder
            )
            let finalScriptIDs = reconciledIdentifiers(
                current: currentScriptIDs,
                imported: importedScriptIDs,
                sourceNeighborIDs: scriptNeighbors,
                reorderImported: downloadURL != nil
            )
            guard finalCategoryIDs != currentCategoryIDs
                    || finalScriptIDs != currentScriptIDs else { return }
            if finalCategoryIDs != currentCategoryIDs {
                configuration.categoryIDs.removeAll()
                configuration.categoryIDs.append(objectsIn: finalCategoryIDs)
            }
            if finalScriptIDs != currentScriptIDs {
                configuration.userScriptIDs.removeAll()
                configuration.userScriptIDs.append(objectsIn: finalScriptIDs)
            }
            try configuration.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
    }

    @RealmBackgroundActor
    public func importOPML(download: Downloadable) async throws {
        let realmConfiguration = LibraryDataManager.realmConfiguration
        try Task.checkCancellation()
        try await importOPML(fileURL: download.localDestination, fromDownload: download, realmConfiguration: realmConfiguration)
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        let importedAt = try await realm.asyncWritePreservingOwnership {
            let timestamp = Date()
            let configuration = try LibraryConfiguration.consolidateOrCreate(in: realm, at: timestamp)
            configuration.opmlLastImportedAt = timestamp
            try configuration.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            return timestamp
        }
        await { @MainActor in
            download.finishedLoadingDuringCurrentLaunchAt = importedAt
        }()
    }


    /// Ordinary local OPML has no durable record IDs. Match only within its
    /// current local container and add missing rows without editing reused rows.
    @RealmBackgroundActor
    private static func importStandardOPMLNode(
        _ entry: OPMLEntry,
        opml: OPML,
        category: FeedCategory?,
        directory: FeedDirectory?,
        ordinal: Int?,
        in realm: Realm
    ) async throws -> (category: FeedCategory, directory: FeedDirectory?, feed: Feed?) {
        try await realm.asyncWritePreservingOwnership {
            try Task.checkCancellation()
            func requireUnique<T>(_ matches: [T]) throws -> T? {
                guard matches.count <= 1 else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [
                        NSLocalizedDescriptionKey: "This OPML item matches more than one local library item."
                    ])
                }
                return matches.first
            }
            if let category {
                guard !category.isInvalidated, !category.isDeleted, category.opmlURL == nil,
                      category.realm == realm else { throw CocoaError(.fileReadNoPermission) }
            }
            if let directory {
                guard !directory.isInvalidated, !directory.isDeleted, directory.opmlURL == nil,
                      directory.realm == realm, directory.categoryID == category?.id else {
                    throw CocoaError(.fileReadNoPermission)
                }
            }
            let timestamp = Date()
            let selectedCategory: FeedCategory
            if let category {
                selectedCategory = category
            } else {
                let title = entry.feedURL == nil ? (entry.title ?? entry.text) : "My Library"
                let matches = Array(realm.objects(FeedCategory.self).filter {
                    !$0.isDeleted && $0.opmlURL == nil && $0.title == title
                })
                if let existing = try requireUnique(matches) {
                    selectedCategory = existing
                } else {
                    let created = FeedCategory()
                    if entry.feedURL == nil {
                        try Self.applyAttributes(opml: opml, opmlEntry: entry, category: created)
                    } else {
                        created.title = title
                    }
                    realm.add(created)
                    try created.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                    selectedCategory = created
                }
            }
            if let feedURL = entry.feedURL {
                let matches = Array(realm.objects(Feed.self).filter {
                    !$0.isDeleted && $0.categoryID == selectedCategory.id
                        && $0.directoryID == directory?.id && $0.rssUrl == feedURL
                })
                if let existing = try requireUnique(matches) {
                    return (selectedCategory, directory, existing)
                }
                let created = Feed()
                try Self.applyAttributes(opml: opml, opmlEntry: entry, feed: created,
                                         categoryID: selectedCategory.id, directoryID: directory?.id,
                                         ordinal: ordinal)
                realm.add(created)
                try created.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                return (selectedCategory, directory, created)
            }
            guard category != nil else { return (selectedCategory, nil, nil) }
            let title = entry.title ?? entry.text
            let matches = Array(realm.objects(FeedDirectory.self).filter {
                !$0.isDeleted && $0.opmlURL == nil && $0.categoryID == selectedCategory.id
                    && $0.parentDirectoryID == directory?.id && $0.title == title
            })
            if let existing = try requireUnique(matches) {
                return (selectedCategory, existing, nil)
            }
            let created = FeedDirectory()
            try Self.applyAttributes(opml: opml, opmlEntry: entry, directory: created,
                                     categoryID: selectedCategory.id, parentDirectoryID: directory?.id,
                                     ordinal: ordinal, downloadURL: nil)
            realm.add(created)
            try created.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            return (selectedCategory, created, nil)
        }
    }

    @RealmBackgroundActor
    func importOPMLEntry(
        _ opmlEntry: OPMLEntry,
        opml: OPML,
        download: Downloadable?,
        category: FeedCategory? = nil,
        directory: FeedDirectory? = nil,
        ordinal: Int? = nil,
        realmConfiguration: Realm.Configuration,
        importedCategories: OrderedSet<FeedCategory> = OrderedSet(),
        importedDirectories: OrderedSet<FeedDirectory> = OrderedSet(),
        importedFeeds: OrderedSet<Feed> = OrderedSet(),
        importedScripts: OrderedSet<UserScript> = OrderedSet(),
        recordAdditiveCategory: @RealmBackgroundActor (UUID) -> Void = { _ in },
        standardImportAllowed: Bool = true,
        previousCategoryCatalogURL: URL? = nil
    ) async throws -> (OrderedSet<FeedCategory>, OrderedSet<FeedDirectory>, OrderedSet<Feed>, OrderedSet<UserScript>) {
        // Library documents never deliver executable behavior.
        if opmlEntry.attributeStringValue("script") != nil
            || opmlEntry.attributeBoolValue("isUserScriptList") == true {
            return (importedCategories, importedDirectories, importedFeeds, importedScripts)
        }
        var category = category
        var directory = directory
        var previousCategoryCatalogURL = previousCategoryCatalogURL
        let categoryID = category?.id
        let directoryID = directory?.id
        var importedCategories = importedCategories
        var importedDirectories = importedDirectories
        var importedFeeds = importedFeeds
        var importedScripts = importedScripts
        var uuid: UUID?
        if let rawUUID = opmlEntry.attributeStringValue("uuid") {
            uuid = UUID(uuidString: rawUUID)
        }
        if let minimumVersion = opmlEntry.attributeStringValue("minAppVersion"),
           !Self.isCurrentAppVersionAtLeast(minimumVersion) {
            return (importedCategories, importedDirectories, importedFeeds, importedScripts)
        }
        let realm = try await RealmWriteExecutionProtection.openRealm(
            configuration: realmConfiguration,
            actor: RealmBackgroundActor.shared
        )

        if download == nil, standardImportAllowed,
           opmlEntry.attributeStringValue("uuid") == nil {
            let node = try await Self.importStandardOPMLNode(
                opmlEntry, opml: opml, category: category, directory: directory,
                ordinal: ordinal, in: realm
            )
            if category == nil {
                importedCategories.append(node.category)
                recordAdditiveCategory(node.category.id)
            }
            category = node.category
            directory = node.directory
            if let feed = node.feed {
                importedFeeds.append(feed)
            } else if let directory = node.directory {
                importedDirectories.append(directory)
            }
        } else if opmlEntry.feedURL != nil {
            if let uuid = uuid, let feed = realm.object(ofType: Feed.self, forPrimaryKey: uuid) {
                let feedCategory = feed.getCategory()
                let feedURLChangedInManagedOPML = opmlEntry.feedURL.map { feed.rssUrl != $0 } == true
                    && download.map { LibraryConfiguration.opmlURLs.contains($0.url) } == true
                if feedCategory == nil || feedCategory?.opmlURL == download?.url || feed.isDeleted || feedURLChangedInManagedOPML {
                    if feedURLChangedInManagedOPML,
                       feed.title.localizedCaseInsensitiveContains("niponica")
                        || feed.rssUrl.absoluteString.localizedCaseInsensitiveContains("niponica")
                        || (opmlEntry.feedURL?.absoluteString.localizedCaseInsensitiveContains("niponica") ?? false) {
                        ()
                    }
                    if Self.hasChanges(opml: opml, opmlEntry: opmlEntry, feed: feed, categoryID: categoryID, directoryID: directoryID, ordinal: ordinal) {
                        try Task.checkCancellation()
                        let categoryID = categoryID ?? feedCategory?.id
//                        await realm.asyncRefresh()
                        try await realm.asyncWritePreservingOwnership {
                            try Self.applyAttributes(opml: opml, opmlEntry: opmlEntry, feed: feed, categoryID: categoryID, directoryID: directoryID, ordinal: ordinal)
                        }
                    }
                    importedFeeds.append(feed)
                }
            } else if opmlEntry.feedURL != nil {
                let feed = Feed()
                if let uuid = uuid, feed.realm == nil {
                    feed.id = uuid
                    try Task.checkCancellation()
//                    await realm.asyncRefresh()
                    try await realm.asyncWritePreservingOwnership {
                        try Self.applyAttributes(opml: opml, opmlEntry: opmlEntry, feed: feed, categoryID: categoryID, directoryID: directoryID, ordinal: ordinal)
                        realm.add(feed, update: .modified)
                        try feed.refreshChangeMetadataThrowing(explicitlyModified: true)
                    }
                    importedFeeds.append(feed)
                }
            }
        } else if uuid != nil || !(opmlEntry.children?.isEmpty ?? true) {
            // Exported containers retain their UUID when their last child is removed.
//            let opmlTitle = opmlEntry.title ?? opmlEntry.text
            if category == nil, !(opmlEntry.attributes?.contains(where: { $0.name == "isUserScriptList" }) ?? false) {
                if let uuid, let existingCategory = realm.object(ofType: FeedCategory.self, forPrimaryKey: uuid) {
                    let migratesManagedCatalog = existingCategory.opmlURL.map { existingURL in
                        download.map {
                            LibraryConfiguration.opmlURLs.contains($0.url)
                                && !LibraryConfiguration.opmlURLs.contains(existingURL)
                        } ?? false
                    } ?? false
                    if existingCategory.opmlURL == download?.url || existingCategory.isDeleted || migratesManagedCatalog {
                        category = existingCategory
                        previousCategoryCatalogURL = existingCategory.opmlURL
                        let hasChanges = Self.hasChanges(opml: opml, opmlEntry: opmlEntry, category: existingCategory, downloadURL: download?.url)
                        if hasChanges {
                            try await realm.asyncWritePreservingOwnership {
                                try Self.applyAttributes(opml: opml, opmlEntry: opmlEntry, category: existingCategory, downloadURL: download?.url)
                            }
                        }
                        importedCategories.append(existingCategory)
                    } else {
                        // Do not hijack or mutate categories owned by another catalog or by the user.
                        return (importedCategories, importedDirectories, importedFeeds, importedScripts)
                    }
                } else if let uuid = uuid {
                    category = FeedCategory()
                    if let category = category {
                        category.id = uuid
                        if let downloadURL = download?.url {
                            category.opmlURL = downloadURL
                        }
                        try Self.applyAttributes(opml: opml, opmlEntry: opmlEntry, category: category, downloadURL: download?.url)
//                        await realm.asyncRefresh()
                        try await realm.asyncWritePreservingOwnership {
                            realm.add(category, update: .modified)
                            try category.refreshChangeMetadataThrowing(explicitlyModified: true)
                        }
                        importedCategories.append(category)
                    }
                }
            } else if category != nil, !(opmlEntry.attributes?.contains(where: { $0.name == "isUserScriptList" }) ?? false) {
                let downloadURL = download?.url
                if let uuid, let existingDirectory = realm.object(ofType: FeedDirectory.self, forPrimaryKey: uuid) {
                    // Only a directory owned by this category's prior catalog can
                    // move with it or receive a local edit while retaining its source.
                    let belongsToPriorCatalog = previousCategoryCatalogURL.map {
                        existingDirectory.categoryID == categoryID && existingDirectory.opmlURL == $0
                    } ?? false
                    guard existingDirectory.opmlURL == downloadURL
                        || existingDirectory.isDeleted || belongsToPriorCatalog else {
                        return (importedCategories, importedDirectories, importedFeeds, importedScripts)
                    }
                    let admittedSourceURL = downloadURL ?? (existingDirectory.isDeleted ? nil : existingDirectory.opmlURL)
                    directory = existingDirectory
                    if Self.hasChanges(
                        opml: opml,
                        opmlEntry: opmlEntry,
                        directory: existingDirectory,
                        categoryID: categoryID,
                        parentDirectoryID: directoryID,
                        ordinal: ordinal,
                        downloadURL: admittedSourceURL
                    ) {
                        try await realm.asyncWritePreservingOwnership {
                            try Self.applyAttributes(
                                opml: opml,
                                opmlEntry: opmlEntry,
                                directory: existingDirectory,
                                categoryID: categoryID,
                                parentDirectoryID: directoryID,
                                ordinal: ordinal,
                                downloadURL: admittedSourceURL
                            )
                        }
                    }
                    importedDirectories.append(existingDirectory)
                } else if let uuid {
                    directory = FeedDirectory()
                    if let directory {
                        directory.id = uuid
                        try Self.applyAttributes(
                            opml: opml,
                            opmlEntry: opmlEntry,
                            directory: directory,
                            categoryID: categoryID,
                            parentDirectoryID: directoryID,
                            ordinal: ordinal,
                            downloadURL: downloadURL
                        )
                        try await realm.asyncWritePreservingOwnership {
                            realm.add(directory, update: .modified)
                            try directory.refreshChangeMetadataThrowing(explicitlyModified: true)
                        }
                        importedDirectories.append(directory)
                    }
                }
            }
        }
        
        for (childIndex, childEntry) in (opmlEntry.children ?? []).enumerated() {
            try Task.checkCancellation()
            let (newCategories, newDirectories, newFeeds, newScripts) = try await importOPMLEntry(
                childEntry,
                opml: opml,
                download: download,
                category: category,
                directory: directory,
                ordinal: childIndex,
                realmConfiguration: realmConfiguration,
                importedCategories: importedCategories,
                importedDirectories: importedDirectories,
                importedFeeds: importedFeeds,
                importedScripts: importedScripts,
                recordAdditiveCategory: recordAdditiveCategory,
                standardImportAllowed: standardImportAllowed
                    && (opmlEntry.attributeStringValue("uuid") == nil || uuid != nil),
                previousCategoryCatalogURL: previousCategoryCatalogURL
            )
            importedCategories.append(contentsOf: newCategories)
            importedDirectories.append(contentsOf: newDirectories)
            importedFeeds.append(contentsOf: newFeeds)
            importedScripts.append(contentsOf: newScripts)
        }
        return (importedCategories, importedDirectories, importedFeeds, importedScripts)
    }
    
    static func decodedScriptBody(from entry: OPMLEntry) -> String {
        guard let rawScript = entry.attributeStringValue("script") else {
            return ""
        }
        return rawScript.removingPercentEncoding ?? rawScript
    }

    static func decodedScriptDomains(from entry: OPMLEntry) throws -> [String] {
        var seen = Set<String>()
        var result = [String]()
        for rawDomain in entry.attributeStringValue("allowedDomains")?.split(separator: ",") ?? [] {
            guard let domain = rawDomain.removingPercentEncoding else {
                throw CocoaError(.fileReadCorruptFile)
            }
            if seen.insert(domain).inserted {
                result.append(domain)
            }
        }
        return result
    }

    static func applyScriptDomains(opml: OPML, opmlEntry: OPMLEntry, script: UserScript) throws {
        guard let realm = script.realm else { return }
        let domains = try Self.decodedScriptDomains(from: opmlEntry)
        let timestamp = Date()
        func removeAllowedDomainID(_ domainID: UUID) {
            while let index = script.allowedDomainIDs.firstIndex(of: domainID) {
                script.allowedDomainIDs.remove(at: index)
            }
        }
        let allowedDomainIDs = Array(script.allowedDomainIDs)
        var didChangeScript = false
        for existingDomainID in allowedDomainIDs {
            guard let existingDomain = realm.object(
                ofType: UserScriptAllowedDomain.self,
                forPrimaryKey: existingDomainID
            ) else {
                removeAllowedDomainID(existingDomainID)
                didChangeScript = true
                continue
            }
            if !domains.contains(existingDomain.domain) {
                if !existingDomain.isDeleted {
                    existingDomain.isDeleted = true
                    try existingDomain.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                }
                removeAllowedDomainID(existingDomainID)
                didChangeScript = true
            } else if existingDomain.isDeleted {
                existingDomain.isDeleted = false
                try existingDomain.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            }
        }
        let existingDomains = script.getAllowedDomains()?.map { $0.domain } ?? []
        for domain in domains {
            if !existingDomains.contains(domain) {
                let newDomain = UserScriptAllowedDomain()
                newDomain.domain = domain
                realm.add(newDomain, update: .modified)
                try newDomain.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                script.allowedDomainIDs.append(newDomain.id)
                didChangeScript = true
            }
        }
        if didChangeScript {
            try script.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
        }
    }
    
    static func hasChanges(opml: OPML, opmlEntry: OPMLEntry, script: UserScript) throws -> Bool {
        // Validate before any early return, including otherwise unchanged imports.
        let newAllowedDomains = try Self.decodedScriptDomains(from: opmlEntry)
        if script.title != opmlEntry.text {
            return true
        }
        let newScript = Self.decodedScriptBody(from: opmlEntry)
        if script.script != newScript {
            return true
        }
        let allowedDomains = script.getAllowedDomains() ?? []
        if Set(allowedDomains.map(\.id)) != Set(script.allowedDomainIDs)
            || Set(allowedDomains.map(\.domain)) != Set(newAllowedDomains) {
            return true
        }
        let newInjectAtStart = opmlEntry.attributeBoolValue("injectAtStart") ?? false
        if script.injectAtStart != newInjectAtStart {
            return true
        }
        let newMainFrameOnly = opmlEntry.attributeBoolValue("mainFrameOnly") ?? false
        if script.mainFrameOnly != newMainFrameOnly {
            return true
        }
        let newSandboxed = opmlEntry.attributeBoolValue("sandboxed") ?? false
        if script.sandboxed != newSandboxed {
            return true
        }
        let newIsArchived = opmlEntry.attributeBoolValue("isArchived") ?? false
        if script.isArchived != newIsArchived {
            return true
        }
        let newPreviewURL = URL(string: opmlEntry.attributeStringValue("previewURL") ?? "about:blank")
        if script.previewURL != newPreviewURL {
            return true
        }
        let newOpmlOwnerName = opml.ownerName ?? script.opmlOwnerName
        if script.opmlOwnerName != newOpmlOwnerName {
            return true
        }
        if script.isDeleted {
            return true
        }
        return false
    }
    
    static func applyAttributes(opml: OPML, opmlEntry: OPMLEntry, script: UserScript) throws {
        // Must be kept in sync with respective hasChanges
        // New imports reach this path without hasChanges; reject before mutation.
        _ = try Self.decodedScriptDomains(from: opmlEntry)
        var didChange = false
        
        if script.title != opmlEntry.text {
            script.title = opmlEntry.text
            didChange = true
        }
        let newScript = Self.decodedScriptBody(from: opmlEntry)
        if script.script != newScript {
            script.script = newScript
            didChange = true
        }
        let newInjectAtStart = opmlEntry.attributeBoolValue("injectAtStart") ?? false
        if script.injectAtStart != newInjectAtStart {
            script.injectAtStart = newInjectAtStart
            didChange = true
        }
        let newMainFrameOnly = opmlEntry.attributeBoolValue("mainFrameOnly") ?? false
        if script.mainFrameOnly != newMainFrameOnly {
            script.mainFrameOnly = newMainFrameOnly
            didChange = true
        }
        let newSandboxed = opmlEntry.attributeBoolValue("sandboxed") ?? false
        if script.sandboxed != newSandboxed {
            script.sandboxed = newSandboxed
            didChange = true
        }
        let newIsArchived = opmlEntry.attributeBoolValue("isArchived") ?? false
        if script.isArchived != newIsArchived {
            script.isArchived = newIsArchived
            didChange = true
        }
        let newPreviewURL = URL(string: opmlEntry.attributeStringValue("previewURL") ?? "about:blank")
        if script.previewURL != newPreviewURL {
            script.previewURL = newPreviewURL
            didChange = true
        }
        let newOpmlOwnerName = opml.ownerName ?? script.opmlOwnerName
        if script.opmlOwnerName != newOpmlOwnerName {
            script.opmlOwnerName = newOpmlOwnerName
            didChange = true
        }
        
        if script.isDeleted {
            script.isDeleted = false
            didChange = true
        }
        if didChange {
            try script.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
    }
    
    static func hasChanges(opml: OPML, opmlEntry: OPMLEntry, category: FeedCategory, downloadURL: URL? = nil) -> Bool {
        if opmlEntry.attributeUUIDValue("uuid") != category.id {
            return true
        }
        let newOpmlTitle = opmlEntry.title ?? opmlEntry.text
        if category.title != newOpmlTitle {
            return true
        }
        let newOpmlOwnerName = opml.ownerName ?? category.opmlOwnerName
        if category.opmlOwnerName != newOpmlOwnerName {
            return true
        }
        if let downloadURL {
            if category.opmlURL != downloadURL {
                return true
            }
        } else if category.isDeleted && category.opmlURL != nil {
            return true
        }
        let newBackgroundImageURL = opmlEntry.attributeStringValue("backgroundImageUrl")
        if let newBackgroundImageURL = newBackgroundImageURL, let newURL = URL(string: newBackgroundImageURL), category.backgroundImageUrl != newURL {
            return true
        }
        if category.isDeleted {
            return true
        }
        if opmlEntry.attributeBoolValue("isCommented") ?? false {
            if !category.isArchived {
                return true
            }
        } else if category.isArchived {
            return true
        }
        return false
    }
    
    static func applyAttributes(opml: OPML, opmlEntry: OPMLEntry, category: FeedCategory, downloadURL: URL? = nil) throws {
        // Must be kept in sync with the respective hasChanges
        var didChange = false
        
        let newBackgroundImageURL = opmlEntry.attributeStringValue("backgroundImageUrl")
        let newOpmlTitle = opmlEntry.title ?? opmlEntry.text
        
        if category.title != newOpmlTitle {
            category.title = newOpmlTitle
            didChange = true
        }
        let newOpmlOwnerName = opml.ownerName ?? category.opmlOwnerName
        if category.opmlOwnerName != newOpmlOwnerName {
            category.opmlOwnerName = newOpmlOwnerName
            didChange = true
        }
        if let downloadURL {
            if category.opmlURL != downloadURL {
                category.opmlURL = downloadURL
                didChange = true
            }
        } else if category.isDeleted && category.opmlURL != nil {
            category.opmlURL = nil
            didChange = true
        }
        if let newBackgroundImageURL = newBackgroundImageURL, let newURL = URL(string: newBackgroundImageURL), category.backgroundImageUrl != newURL {
            category.backgroundImageUrl = newURL
            didChange = true
        }
        
        if category.isDeleted {
            category.isDeleted = false
            didChange = true
        }
        if opmlEntry.attributeBoolValue("isCommented") ?? false {
            if !category.isArchived {
                category.isArchived = true
                didChange = true
            }
        } else if category.isArchived {
            category.isArchived = false
            didChange = true
        }
        
        if didChange {
            try category.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
    }

    static func hasChanges(
        opml: OPML,
        opmlEntry: OPMLEntry,
        directory: FeedDirectory,
        categoryID: UUID?,
        parentDirectoryID: UUID?,
        ordinal: Int? = nil,
        downloadURL: URL?
    ) -> Bool {
        if opmlEntry.attributeUUIDValue("uuid") != directory.id {
            return true
        }
        if directory.categoryID != categoryID {
            return true
        }
        if directory.parentDirectoryID != parentDirectoryID {
            return true
        }
        if directory.ordinal != ordinal {
            return true
        }
        let newOpmlTitle = opmlEntry.title ?? opmlEntry.text
        if directory.title != newOpmlTitle {
            return true
        }
        let newMarkdownDescription = opmlEntry.attributeStringValue("markdownDescription") ?? directory.markdownDescription
        if directory.markdownDescription != newMarkdownDescription {
            return true
        }
        let newOpmlOwnerName = opml.ownerName ?? directory.opmlOwnerName
        if directory.opmlOwnerName != newOpmlOwnerName {
            return true
        }
        if directory.opmlURL != downloadURL {
            return true
        }
        let newIconURL = opmlEntry.attributeStringValue("iconUrl").flatMap(URL.init(string:))
        if let newIconURL, directory.iconUrl != newIconURL {
            return true
        }
        let newBackgroundImageURL = opmlEntry.attributeStringValue("backgroundImageUrl").flatMap(URL.init(string:))
        if let newBackgroundImageURL, directory.backgroundImageUrl != newBackgroundImageURL {
            return true
        }
        if directory.isDeleted {
            return true
        }
        if opmlEntry.attributeBoolValue("isCommented") ?? false {
            if !directory.isArchived {
                return true
            }
        } else if directory.isArchived {
            return true
        }
        return false
    }

    static func applyAttributes(
        opml: OPML,
        opmlEntry: OPMLEntry,
        directory: FeedDirectory,
        categoryID: UUID?,
        parentDirectoryID: UUID?,
        ordinal: Int? = nil,
        downloadURL: URL?
    ) throws {
        var didChange = false

        if directory.categoryID != categoryID {
            directory.categoryID = categoryID
            didChange = true
        }
        if directory.parentDirectoryID != parentDirectoryID {
            directory.parentDirectoryID = parentDirectoryID
            didChange = true
        }
        if directory.ordinal != ordinal {
            directory.ordinal = ordinal
            didChange = true
        }
        let newOpmlTitle = opmlEntry.title ?? opmlEntry.text
        if directory.title != newOpmlTitle {
            directory.title = newOpmlTitle
            didChange = true
        }
        let newMarkdownDescription = opmlEntry.attributeStringValue("markdownDescription") ?? directory.markdownDescription
        if directory.markdownDescription != newMarkdownDescription {
            directory.markdownDescription = newMarkdownDescription
            didChange = true
        }
        let newOpmlOwnerName = opml.ownerName ?? directory.opmlOwnerName
        if directory.opmlOwnerName != newOpmlOwnerName {
            directory.opmlOwnerName = newOpmlOwnerName
            didChange = true
        }
        if directory.opmlURL != downloadURL {
            directory.opmlURL = downloadURL
            didChange = true
        }
        if let newIconURL = opmlEntry.attributeStringValue("iconUrl").flatMap(URL.init(string:)), directory.iconUrl != newIconURL {
            directory.iconUrl = newIconURL
            didChange = true
        }
        if let newBackgroundImageURL = opmlEntry.attributeStringValue("backgroundImageUrl").flatMap(URL.init(string:)), directory.backgroundImageUrl != newBackgroundImageURL {
            directory.backgroundImageUrl = newBackgroundImageURL
            didChange = true
        }
        if directory.isDeleted {
            directory.isDeleted = false
            didChange = true
        }
        if opmlEntry.attributeBoolValue("isCommented") ?? false {
            if !directory.isArchived {
                directory.isArchived = true
                didChange = true
            }
        } else if directory.isArchived {
            directory.isArchived = false
            didChange = true
        }

        if didChange {
            try directory.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
    }
    
    static func hasChanges(opml: OPML, opmlEntry: OPMLEntry, feed: Feed, categoryID: UUID?, directoryID: UUID?, ordinal: Int? = nil) -> Bool {
        guard let feedURL = opmlEntry.feedURL else { return false }
        if feed.categoryID != categoryID {
            return true
        }
        if feed.directoryID != directoryID {
            return true
        }
        if feed.ordinal != ordinal {
            return true
        }
        let newOpmlTitle = opmlEntry.title ?? opmlEntry.text
        if feed.title != newOpmlTitle {
            return true
        }
        let newMarkdownDescription = opmlEntry.attributeStringValue("markdownDescription") ?? feed.markdownDescription
        if feed.markdownDescription != newMarkdownDescription {
            return true
        }
        if feed.rssUrl != feedURL {
            return true
        }
        var newIconURL: URL?
        if let iconURLRaw = opmlEntry.attributeStringValue("iconUrl") {
            newIconURL = URL(string: iconURLRaw)
        }
        if let newIconURL = newIconURL, feed.iconUrl != newIconURL {
            return true
        }
        let newIsReaderModeByDefault = opmlEntry.attributeBoolValue("isReaderModeByDefault") ?? true
        if feed.isReaderModeByDefault != newIsReaderModeByDefault {
            return true
        }
        let newRssContainsFullContent = opmlEntry.attributeBoolValue("rssContainsFullContent") ?? false
        if feed.rssContainsFullContent != newRssContainsFullContent {
            return true
        }
        let newInjectEntryImageIntoHeader = opmlEntry.attributeBoolValue("injectEntryImageIntoHeader") ?? false
        if feed.injectEntryImageIntoHeader != newInjectEntryImageIntoHeader {
            return true
        }
        let newDisplayPublicationDate = opmlEntry.attributeBoolValue("displayPublicationDate") ?? true
        if feed.displayPublicationDate != newDisplayPublicationDate {
            return true
        }
        if let newMeaningfulContentMinLength = opmlEntry.attributeStringValue("meaningfulContentMinLength"), let meaningfulContentMinLengthInt = Int(newMeaningfulContentMinLength), feed.meaningfulContentMinLength != meaningfulContentMinLengthInt {
            return true
        }
        let newExtractImageFromContent = opmlEntry.attributeBoolValue("extractImageFromContent") ?? true
        if feed.extractImageFromContent != newExtractImageFromContent {
            return true
        }
        let newEntryContentKind = ReaderContentKind(rawValue: opmlEntry.attributeStringValue("entryContentKind") ?? "") ?? .readerContent
        if feed.entryContentKind != newEntryContentKind {
            return true
        }
        if feed.isDeleted {
            return true
        }
        if opmlEntry.attributeBoolValue("isCommented") ?? false {
            if !feed.isArchived {
                return true
            }
        } else if feed.isArchived {
            return true
        }
        return false
    }
    
    static func applyAttributes(opml: OPML, opmlEntry: OPMLEntry, feed: Feed, categoryID: UUID?, directoryID: UUID?, ordinal: Int? = nil) throws {
        // Must be kept in sync with the respective hasChanges
        guard let feedURL = opmlEntry.feedURL else { return }
        
        var didChange = false
        
        var newIconURL: URL?
        if let iconURLRaw = opmlEntry.attributeStringValue("iconUrl") {
            newIconURL = URL(string: iconURLRaw)
        }
        
        if feed.categoryID != categoryID {
            feed.categoryID = categoryID
            didChange = true
        }
        if feed.directoryID != directoryID {
            feed.directoryID = directoryID
            didChange = true
        }
        if feed.ordinal != ordinal {
            feed.ordinal = ordinal
            didChange = true
        }
        let newOpmlTitle = opmlEntry.title ?? opmlEntry.text
        if feed.title != newOpmlTitle {
            feed.title = newOpmlTitle
            didChange = true
        }
        let newMarkdownDescription = opmlEntry.attributeStringValue("markdownDescription") ?? feed.markdownDescription
        if feed.markdownDescription != newMarkdownDescription {
            feed.markdownDescription = newMarkdownDescription
            didChange = true
        }
        if feed.rssUrl != feedURL {
            feed.rssUrl = feedURL
            feed.retireFetchMetadata()
            didChange = true
        }
        if let newIconURL = newIconURL, feed.iconUrl != newIconURL {
            feed.iconUrl = newIconURL
            didChange = true
        }
        let newIsReaderModeByDefault = opmlEntry.attributeBoolValue("isReaderModeByDefault") ?? true
        if feed.isReaderModeByDefault != newIsReaderModeByDefault {
            feed.isReaderModeByDefault = newIsReaderModeByDefault
            didChange = true
        }
        let newRssContainsFullContent = opmlEntry.attributeBoolValue("rssContainsFullContent") ?? false
        if feed.rssContainsFullContent != newRssContainsFullContent {
            feed.rssContainsFullContent = newRssContainsFullContent
            didChange = true
        }
        let newInjectEntryImageIntoHeader = opmlEntry.attributeBoolValue("injectEntryImageIntoHeader") ?? false
        if feed.injectEntryImageIntoHeader != newInjectEntryImageIntoHeader {
            feed.injectEntryImageIntoHeader = newInjectEntryImageIntoHeader
            didChange = true
        }
        let newDisplayPublicationDate = opmlEntry.attributeBoolValue("displayPublicationDate") ?? true
        if feed.displayPublicationDate != newDisplayPublicationDate {
            feed.displayPublicationDate = newDisplayPublicationDate
            didChange = true
        }
        if let newMeaningfulContentMinLength = opmlEntry.attributeStringValue("meaningfulContentMinLength"), let meaningfulContentMinLengthInt = Int(newMeaningfulContentMinLength), feed.meaningfulContentMinLength != meaningfulContentMinLengthInt {
            feed.meaningfulContentMinLength = meaningfulContentMinLengthInt
            didChange = true
        }
        let newExtractImageFromContent = opmlEntry.attributeBoolValue("extractImageFromContent") ?? true
        if feed.extractImageFromContent != newExtractImageFromContent {
            feed.extractImageFromContent = newExtractImageFromContent
            didChange = true
        }
        let newEntryContentKind = ReaderContentKind(rawValue: opmlEntry.attributeStringValue("entryContentKind") ?? "") ?? .readerContent
        if feed.entryContentKind != newEntryContentKind {
            feed.entryContentKind = newEntryContentKind
            didChange = true
        }
        
        if feed.isDeleted {
            feed.isDeleted = false
            didChange = true
        }
        
        if opmlEntry.attributeBoolValue("isCommented") ?? false {
            if !feed.isArchived {
                feed.isArchived = true
                didChange = true
            }
        } else if feed.isArchived {
            feed.isArchived = false
            didChange = true
        }
        
        if didChange {
            try feed.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
    }
    
    @RealmBackgroundActor
    public func exportUserOPML(
        realmConfiguration: Realm.Configuration = LibraryDataManager.realmConfiguration
    ) async throws -> OPML {
        let ownerName = await Self.currentUsername
        let configuration = try await LibraryConfiguration.getConsolidatedOrCreate(
            realmConfiguration: realmConfiguration
        )
        let userCategories = (configuration.getCategories() ?? []).filter { $0.opmlURL == nil }
        
        let scriptEntries = OPMLEntry(text: "User Scripts", attributes: [
            Attribute(name: "isUserScriptList", value: "true"),
        ], children: (configuration.getUserScripts() ?? []).filter({ $0.opmlURL == nil }).map({ script in
            return OPMLEntry(text: script.title, attributes: [
                Attribute(name: "uuid", value: script.id.uuidString),
                Attribute(name: "allowedDomains", value: (script.getAllowedDomains()?.compactMap { $0.domain.addingPercentEncoding(withAllowedCharacters: Self.allowedDomainAttributeCharacterSet) }  ?? []).joined(separator: ",")),
                Attribute(name: "script", value: script.script.addingPercentEncoding(withAllowedCharacters: Self.attributeCharacterSet) ?? script.script),
                Attribute(name: "injectAtStart", value: script.injectAtStart ? "true" : "false"),
                Attribute(name: "mainFrameOnly", value: script.mainFrameOnly ? "true" : "false"),
                Attribute(name: "sandboxed", value: script.sandboxed ? "true" : "false"),
                Attribute(name: "isArchived", value: script.isArchived ? "true" : "false"),
                Attribute(name: "previewURL", value: script.previewURL?.absoluteString ?? "about:blank"),
            ])
        }))
        
        func exportFeed(_ feed: Feed) -> OPMLEntry {
            var attributes = [
                Attribute(name: "uuid", value: feed.id.uuidString),
                Attribute(name: "type", value: "rss"),
                Attribute(name: "xmlUrl", value: feed.rssUrl.absoluteString),
                Attribute(name: "entryContentKind", value: feed.entryContentKind.rawValue),
                Attribute(name: "extractImageFromContent", value: feed.extractImageFromContent ? "true" : "false"),
                Attribute(name: "isReaderModeByDefault", value: feed.isReaderModeByDefault ? "true" : "false"),
                Attribute(name: "iconUrl", value: feed.iconUrl.absoluteString),
            ]
            if let markdownDescription = feed.markdownDescription, !markdownDescription.isEmpty {
                attributes.append(Attribute(name: "markdownDescription", value: markdownDescription))
            }
            attributes.append(Attribute(name: "rssContainsFullContent", value: feed.rssContainsFullContent ? "true" : "false"))
            attributes.append(Attribute(name: "injectEntryImageIntoHeader", value: feed.injectEntryImageIntoHeader ? "true" : "false"))
            attributes.append(Attribute(name: "displayPublicationDate", value: feed.displayPublicationDate ? "true" : "false"))
            attributes.append(Attribute(name: "meaningfulContentMinLength", value: String(feed.meaningfulContentMinLength)))
            return OPMLEntry(
                text: feed.title,
                title: feed.title,
                attributes: attributes
            )
        }
        func exportChildren(_ children: [FeedCollectionChild], ancestors: Set<UUID> = []) throws -> [OPMLEntry] {
            try children.compactMap { child in
                try Task.checkCancellation()
                switch child {
                case .feed(let feed):
                    guard !feed.isArchived else { return nil }
                    return exportFeed(feed)
                case .directory(let directory):
                    guard !directory.isArchived, !ancestors.contains(directory.id) else { return nil }
                    return OPMLEntry(
                        text: directory.title,
                        attributes: [Attribute(name: "uuid", value: directory.id.uuidString)],
                        children: try exportChildren(
                            directory.getCollectionChildren() ?? [],
                            ancestors: ancestors.union([directory.id])
                        )
                    )
                }
            }
        }

        let categoryEntries: [OPMLEntry] = try userCategories.map { category in
            try Task.checkCancellation()
            return OPMLEntry(
                text: category.title,
                attributes: [
                    Attribute(name: "uuid", value: category.id.uuidString),
                    Attribute(name: "backgroundImageUrl", value: category.backgroundImageUrl.absoluteString),
                    Attribute(name: "isFeedCategory", value: "true"),
                ],
                children: try exportChildren(category.getCollectionChildren() ?? [])
            )
        }

        let opml = OPML(
            dateModified: Date(),
            ownerName: ownerName?.isEmpty == false ? ownerName : nil,
            entries: [scriptEntries] + categoryEntries
        )
        return opml
    }
}
