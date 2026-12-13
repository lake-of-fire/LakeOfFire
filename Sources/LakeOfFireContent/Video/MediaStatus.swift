import CloudKit
import Foundation
import LakeOfFireContent
import LakeOfFireCore
import RealmSwift
import RealmSwiftGaps
import BigSyncKit
import SwiftUtilities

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
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: LibraryDataManager.realmConfiguration)
        let key = makeCompoundKey(url: url)
        return try await realm.asyncWritePreservingOwnership {
            let primary = realm.object(ofType: MediaStatus.self, forPrimaryKey: key)
            if let primary, !primary.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) {
                throw ReaderContentIdentityError.conflictingURL
            }
            if let primary, !primary.isDeleted {
                return primary
            }
            let legacy = realm.object(
                ofType: MediaStatus.self,
                forPrimaryKey: ReaderPersistentIdentity.legacy(url.absoluteString)
            ).flatMap { $0.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) ? $0 : nil }
            if let legacy, !legacy.isDeleted {
                return legacy
            }
            let status: MediaStatus
            if let existing = primary ?? legacy {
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
