import CloudKit
import Foundation
import LakeOfFireCore
import RealmSwift
import RealmSwiftGaps
import BigSyncKit

public class MediaStatus: Object, UnownedSyncableObject, ChangeMetadataRecordable {
    @Persisted(primaryKey: true) public var compoundKey = ""
    @Persisted public var url = URL(string: "about:blank")!
    @Persisted public var providerMediaID: String?

    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var isDeleted = false
    
//    @Persisted(originProperty: "mediaStatus") public var feeds: LinkingObjects<MediaTranscript>
    
    public var needsSyncToAppServer: Bool {
        return false
    }
   
    private enum CodingKeys: String, CodingKey {
        case compoundKey
        case url
        case providerMediaID
        case modifiedAt
        case isDeleted
    }
    
    public static func makeCompoundKey(url: URL) -> String {
        ReaderPersistentIdentity.url(url)
    }
    
    func updateCompoundKey() {
        compoundKey = Self.makeCompoundKey(url: url)
    }
    
    @RealmBackgroundActor
    public static func getOrCreate(url: URL) async throws -> MediaStatus {
        let configuration = LibraryDataManager.realmConfiguration
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: configuration)
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: configuration, storageAdmission: admission)
        let key = makeCompoundKey(url: url)
        let legacyKey = ReaderPersistentIdentity.legacy(url.absoluteString)

        func existingStatus() throws -> MediaStatus? {
            try Task.checkCancellation()
            guard admission.matchesCurrentStorageIdentity({
                RealmBackgroundActor.shared.realmCacheKey(for: LibraryDataManager.realmConfiguration)
            }) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
            let primary = realm.object(ofType: MediaStatus.self, forPrimaryKey: key)
            if let primary {
                guard primary.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else {
                    throw ReaderContentIdentityError.conflictingURL
                }
                if !primary.isDeleted { return primary }
            }
            guard let legacy = realm.object(ofType: MediaStatus.self, forPrimaryKey: legacyKey),
                  legacy.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else { return primary }
            return legacy.isDeleted ? (primary ?? legacy) : legacy
        }

        if let existing = try existingStatus(), !existing.isDeleted { return existing }
        return try await realm.asyncWritePreservingOwnership {
            let status: MediaStatus
            if let existing = try existingStatus() {
                guard existing.isDeleted else { return existing }
                status = existing
                status.isDeleted = false
            } else {
                status = MediaStatus()
                status.url = url
                status.compoundKey = key
                realm.add(status)
            }
            try status.refreshChangeMetadataThrowing(explicitlyModified: true)
            return status
        }
    }
}

extension MediaStatus: BigSyncInboundSemanticIdentityValidating {
    private static func inboundURL(_ record: CKRecord) throws -> URL {
        let prefix = className() + "."
        let name = record.recordID.recordName
        guard record.recordType == className(), name.hasPrefix(prefix),
              let raw = record["url"] as? String, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              !["http", "https"].contains(scheme) || url.host?.isEmpty == false,
              url.absoluteString.utf8.elementsEqual(raw.utf8),
              ReaderPersistentIdentity.matchesURL(String(name.dropFirst(prefix.count)), url) else {
            throw ReaderContentIdentityError.malformedInboundIdentity
        }
        return url
    }

    public static func validateInboundSemanticRecord(_ record: CKRecord) throws {
        _ = try inboundURL(record)
    }

    public static func validateInboundSemanticReplacement(_ record: CKRecord, existingObject: Object?) throws {
        let incoming = try inboundURL(record)
        guard let existingObject else { return }
        guard let status = existingObject as? MediaStatus,
              BigSyncRecordIdentity.recordName(for: status) == record.recordID.recordName,
              status.url.absoluteString.utf8.elementsEqual(incoming.absoluteString.utf8) else {
            throw ReaderContentIdentityError.conflictingURL
        }
    }
}
