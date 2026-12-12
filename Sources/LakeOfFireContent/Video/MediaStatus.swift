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
            let status: MediaStatus
            let legacy = realm.object(ofType: MediaStatus.self,
                forPrimaryKey: ReaderPersistentIdentity.legacy(url.absoluteString))
            if let existing = realm.object(ofType: MediaStatus.self, forPrimaryKey: key)
                ?? legacy.flatMap({ $0.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) ? $0 : nil }) {
                guard existing.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) else {
                    throw ReaderContentIdentityError.conflictingURL
                }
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
