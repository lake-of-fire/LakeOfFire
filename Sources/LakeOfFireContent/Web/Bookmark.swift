import Foundation
import LakeOfFireCore
import RealmSwift
import RealmSwiftGaps
import SwiftCloudDrive
import BigSyncKit

// Task-scoped completion observation for behavior tests of the real association
// entry point. No observer is installed in normal use.
enum BookmarkAssociationObservation {
    @TaskLocal static var completed: (@Sendable (Bool) -> Void)? = nil
}

public class Bookmark: Object, ReaderContentProtocol, PhysicalMediaCapableProtocol {
    @Persisted(primaryKey: true) public var compoundKey = ""
    
    @Persisted(indexed: true) public var url = URL(string: "about:blank")!
    @Persisted public var sourceDownloadURL: URL?
    @Persisted public var title = ""
    @Persisted public var isTitlePrefixOfContent = false
    @Persisted public var author = ""
    @Persisted public var imageUrl: URL?
    @Persisted public var sourceIconURL: URL?
    @Persisted public var publicationDate: Date?
    @Persisted public var readerContentKindRawValue = ReaderContentKind.readerContent.rawValue
    @Persisted public var feedEntryCollectionKey: String?
    @Persisted public var feedEntryCollectionScheme: String?
    @Persisted public var feedEntryCollectionTerm: String?
    @Persisted public var feedEntryCollectionTitle: String?
    @Persisted public var isFromClipboard = false
    @Persisted public var isPhysicalMedia = false

    // Caches
    /// Deprecated, use `content` via `html`.
    @Persisted public var htmlContent: String?
    @Persisted public var content: Data?
    @Persisted public var isReaderModeAvailable = false
    
    // Feed entry metadata.
    @Persisted public var rssURLs = RealmSwift.List<URL>()
    @Persisted public var rssTitles = RealmSwift.List<String>()
    @Persisted public var isRSSAvailable = false
    @Persisted public var voiceFrameUrl: URL?
    @Persisted public var voiceAudioURL: URL?
    @Persisted public var voiceAudioURLs = RealmSwift.List<URL>()
    @Persisted public var audioSubtitlesURL: URL?
    @Persisted public var audioSubtitlesRoleRawValue: String?
    @Persisted public var primaryMediaIdentity: String?
    @Persisted public var primaryMediaSourceURL: URL?
    @Persisted public var primaryMediaKindRawValue: String?
    @Persisted public var primaryMediaDuration: Double?
    @Persisted public var primaryMediaLastPlaybackTime: Double?
    @Persisted public var offlineMediaID: String?
    @Persisted public var redditTranslationsUrl: URL?
    @Persisted public var redditTranslationsTitle: String?
    @Persisted public var autoOpenMediaPlayer = false
    
    // Feed options.
    @Persisted public var isReaderModeByDefault = false
    @Persisted public var isReaderModeOfferHidden = false
    @Persisted public var rssContainsFullContent = false
    @Persisted public var meaningfulContentMinLength = 0
    @Persisted public var injectEntryImageIntoHeader = false
    @Persisted public var displayPublicationDate = true
    
    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var isDeleted = false
    
    public var displayAbsolutePublicationDate: Bool {
        return isPhysicalMedia
    }

    public var locationBarTitle: String? {
        let url = url
        if url.isSnippetURL {
            return ReaderContentLoader.resolvedSnippetLocationBarTitle(
                title: title,
                createdAt: createdAt,
                needsClipboardIndicator: needsClipboardIndicator,
                isTitlePrefixOfContent: isTitlePrefixOfContent
            )
        }
        if url.isEBookURL {
            return title
        }
        if url.isReaderFileURL {
            return url.lastPathComponent
        }
        if url.isReaderURLLoaderURL,
           let loadURLHost = ReaderContentLoader.getContentURL(fromLoaderURL: url)?.normalizedHost() {
            return loadURLHost
        }
        return defaultLocationBarTitle
    }

    public func imageURLToDisplay() -> URL? {
        return imageUrl
    }
    
    /// Used by subclasses of Bookmark
    @RealmBackgroundActor
    public func configureBookmark(_ bookmark: Bookmark) {
        let url = url
        let targetBookmarkID = bookmark.compoundKey
        let targetReference = bookmark.realm.map { _ in ThreadSafeReference(to: bookmark) }
        let realmConfiguration = bookmark.realm?.configuration ?? ReaderContentLoader.bookmarkRealmConfiguration
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        Task { @RealmBackgroundActor in
            var completedSuccessfully = false
            defer { BookmarkAssociationObservation.completed?(completedSuccessfully) }
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration, storageAdmission: admission)
            try await realm.asyncWritePreservingOwnership {
                try Task.checkCancellation()
                guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration) }) else {
                    throw RealmBackgroundActorError.realmFileChangedDuringOpen
                }
                guard let targetReference, let target = realm.resolve(targetReference),
                      !target.isDeleted else { return }
                let timestamp = Date()
                let deletedBookmarkIDs = Set(realm.objects(Bookmark.self).where { $0.isDeleted }.map { $0.compoundKey })
                for historyRecord in HistoryRecord.openedRecords(matching: url, in: realm)
                    .where({ $0.bookmarkID == nil || $0.bookmarkID.in(deletedBookmarkIDs) }) {
                    historyRecord.bookmarkID = targetBookmarkID
                    historyRecord.refreshChangeMetadata(explicitlyModified: true, at: timestamp)
                }
            }
            completedSuccessfully = true
        }
    }
}

extension Bookmark: SyncSkippablePropertiesModel {
    public func skipSyncingProperties() -> Set<String>? {
        var skipped = Set<String>()
        if url.isFileURL || url.isHTTP || url.isReaderFileURL {
            skipped.formUnion(["htmlContent", "content", "isReaderModeAvailable"])
        }
        if self is ContentFile {
            skipped.insert("fileMetadataRefreshedAt")
        }
        return skipped.isEmpty ? nil : skipped
    }
}

public extension Bookmark {
    @RealmBackgroundActor
    static func get(forURL url: URL) async throws -> Self? {
        let bookmarkRealm = try await RealmBackgroundActor.shared.cachedRealm(for: ReaderContentLoader.bookmarkRealmConfiguration)
        return get(forURL: url, realm: bookmarkRealm)
    }

    @RealmBackgroundActor
    static func get(forURL url: URL, realm: Realm) -> Self? {
        realm.objects(Self.self)
            .filter(NSPredicate(format: "isDeleted == false AND url == %@", url.absoluteString as CVarArg))
            .sorted(byKeyPath: "createdAt", ascending: false)
            .first
    }
    
    @RealmBackgroundActor
    static func add(
        url: URL? = nil,
        title: String = "",
        imageUrl: URL? = nil,
        sourceIconURL: URL? = nil,
        html: String? = nil,
        content: Data? = nil,
        publicationDate: Date? = nil,
        readerContentKind: ReaderContentKind = .readerContent,
        feedEntryCollectionKey: String? = nil,
        feedEntryCollectionScheme: String? = nil,
        feedEntryCollectionTerm: String? = nil,
        feedEntryCollectionTitle: String? = nil,
        isFromClipboard: Bool,
        isTitlePrefixOfContent: Bool = false,
        rssContainsFullContent: Bool,
        isReaderModeByDefault: Bool,
        isReaderModeAvailable: Bool,
        isReaderModeOfferHidden: Bool,
        autoOpenMediaPlayer: Bool = false,
        realmConfiguration: Realm.Configuration
    ) async throws -> Bookmark {
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration, storageAdmission: admission)
        return try await realm.asyncWritePreservingOwnership {
            try Task.checkCancellation()
            guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration) }) else {
                throw RealmBackgroundActorError.realmFileChangedDuringOpen
            }
            return add(
                url: url,
                title: title,
                imageUrl: imageUrl,
                sourceIconURL: sourceIconURL,
                html: html,
                content: content,
                publicationDate: publicationDate,
                readerContentKind: readerContentKind,
                feedEntryCollectionKey: feedEntryCollectionKey,
                feedEntryCollectionScheme: feedEntryCollectionScheme,
                feedEntryCollectionTerm: feedEntryCollectionTerm,
                feedEntryCollectionTitle: feedEntryCollectionTitle,
                isFromClipboard: isFromClipboard,
                isTitlePrefixOfContent: isTitlePrefixOfContent,
                rssContainsFullContent: rssContainsFullContent,
                isReaderModeByDefault: isReaderModeByDefault,
                isReaderModeAvailable: isReaderModeAvailable,
                isReaderModeOfferHidden: isReaderModeOfferHidden,
                autoOpenMediaPlayer: autoOpenMediaPlayer,
                realm: realm
            )
        }
    }

    /// Reuses the add/resurrection mutation inside an already-owned transaction.
    @RealmBackgroundActor
    internal static func add(
        url: URL? = nil,
        title: String = "",
        imageUrl: URL? = nil,
        sourceIconURL: URL? = nil,
        html: String? = nil,
        content: Data? = nil,
        publicationDate: Date? = nil,
        readerContentKind: ReaderContentKind = .readerContent,
        feedEntryCollectionKey: String? = nil,
        feedEntryCollectionScheme: String? = nil,
        feedEntryCollectionTerm: String? = nil,
        feedEntryCollectionTitle: String? = nil,
        isFromClipboard: Bool,
        isTitlePrefixOfContent: Bool = false,
        rssContainsFullContent: Bool,
        isReaderModeByDefault: Bool,
        isReaderModeAvailable: Bool,
        isReaderModeOfferHidden: Bool,
        autoOpenMediaPlayer: Bool = false,
        realm: Realm,
        configure: (Bookmark) -> Void = { _ in }
    ) -> Bookmark {
        precondition(realm.isInWriteTransaction)
        let pk = Bookmark.makePrimaryKey(url: url, html: html)
        if let bookmark = realm.object(ofType: Bookmark.self, forPrimaryKey: pk) {
            bookmark.title = title
            bookmark.imageUrl = imageUrl
            bookmark.sourceIconURL = sourceIconURL
            if let html = html {
                bookmark.html = html
            } else if let content = content {
                bookmark.content = content
            }
            bookmark.publicationDate = publicationDate
            bookmark.readerContentKind = readerContentKind
            bookmark.feedEntryCollectionKey = feedEntryCollectionKey
            bookmark.feedEntryCollectionScheme = feedEntryCollectionScheme
            bookmark.feedEntryCollectionTerm = feedEntryCollectionTerm
            bookmark.feedEntryCollectionTitle = feedEntryCollectionTitle
            bookmark.isFromClipboard = isFromClipboard
            bookmark.isTitlePrefixOfContent = isTitlePrefixOfContent
            bookmark.isReaderModeByDefault = isReaderModeByDefault
            bookmark.isReaderModeAvailable = isReaderModeAvailable
            bookmark.rssContainsFullContent = rssContainsFullContent
            bookmark.isReaderModeOfferHidden = isReaderModeOfferHidden
            bookmark.autoOpenMediaPlayer = autoOpenMediaPlayer
            bookmark.isDeleted = false
            configure(bookmark)
            bookmark.refreshChangeMetadata(explicitlyModified: true)
            return bookmark
        } else {
            let bookmark = Bookmark()
            if let html = html {
                bookmark.html = html
            } else if let content = content {
                bookmark.content = content
            }
            if let url = url {
                bookmark.url = url
                bookmark.updateCompoundKey()
            } else {
                bookmark.updateCompoundKey()
                bookmark.url = ReaderContentLoader.snippetURL(key: bookmark.compoundKey) ?? bookmark.url
            }
            bookmark.title = title
            bookmark.imageUrl = imageUrl
            bookmark.sourceIconURL = sourceIconURL
            bookmark.publicationDate = publicationDate
            bookmark.readerContentKind = readerContentKind
            bookmark.feedEntryCollectionKey = feedEntryCollectionKey
            bookmark.feedEntryCollectionScheme = feedEntryCollectionScheme
            bookmark.feedEntryCollectionTerm = feedEntryCollectionTerm
            bookmark.feedEntryCollectionTitle = feedEntryCollectionTitle
            bookmark.isFromClipboard = isFromClipboard
            bookmark.isTitlePrefixOfContent = isTitlePrefixOfContent
            bookmark.isReaderModeByDefault = isReaderModeByDefault
            bookmark.rssContainsFullContent = rssContainsFullContent
            bookmark.isReaderModeAvailable = isReaderModeAvailable
            bookmark.isReaderModeOfferHidden = isReaderModeOfferHidden
            bookmark.autoOpenMediaPlayer = autoOpenMediaPlayer
            realm.add(bookmark, update: .modified)
            configure(bookmark)
            bookmark.refreshChangeMetadata(explicitlyModified: true)
            return bookmark
        }
    }
    
//    func fetchRecords() -> [HistoryRecord] {
//        var limitedRecords: [HistoryRecord] = []
//        let records = realm.objects(HistoryRecord.self).filter("isDeleted == false").sorted(byKeyPath: "lastVisitedAt", ascending: false)
//        for idx in 0..<100 {
//            limitedRecords.append(records[idx])
//        }
//        return limitedRecords
//    }
    
    @RealmBackgroundActor
    static func removeAll(
        realmConfiguration: Realm.Configuration,
        at date: Date = Date()
    ) async throws {
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration)
        try await realm.asyncWritePreservingOwnership {
            let activeRecords = Array(
                realm.objects(self).filter("isDeleted == false")
            )
            for record in activeRecords {
                record.isDeleted = true
                record.refreshChangeMetadata(
                    explicitlyModified: true,
                    at: date
                )
            }
        }
    }
}
