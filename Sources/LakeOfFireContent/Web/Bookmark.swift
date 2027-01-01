import Foundation
import CryptoKit
import CloudKit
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

/// The status cache must distinguish collisions without retaining entire
/// snippet bodies. Mutations compare the original UTF-8 bytes in the write.
public struct ReaderBookmarkIdentity: Hashable, Sendable {
    private let key: String
    private let address: String?
    private let bodyDigest: Data?

    public init(_ content: any ReaderContentProtocol) {
        address = Self.address(forKey: content.compoundKey, url: content.url)
        // Cache identity must agree across released and new physical rows.
        key = address == nil ? "html" : ReaderPersistentIdentity.url(content.url)
        bodyDigest = address == nil ? content.html.map { Data(SHA256.hash(data: Data($0.utf8))) } : nil
    }

    fileprivate static func address(forKey key: String, url: URL?) -> String? {
        guard let url else { return nil }
        if url.canUseHTMLForReaderContentKey, !ReaderPersistentIdentity.matchesURL(key, url) {
            return nil
        }
        return url.absoluteString
    }
}

enum ReaderContentIdentityError: LocalizedError, BigSyncInboundSemanticValidationFailure {
    case conflictingURL
    case malformedInboundIdentity

    var errorDescription: String? {
        switch self {
        case .conflictingURL:
            "This address shares a storage key with another item. The existing item was left unchanged."
        case .malformedInboundIdentity:
            "The synced item is missing a valid address or storage key."
        }
    }

    var bigSyncValidationCode: String {
        switch self {
        case .conflictingURL: "reader-content-url-collision"
        case .malformedInboundIdentity: "reader-content-malformed-identity"
        }
    }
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
    
    internal func mergeBookmarkMetadata(
        voiceFrameUrl: URL?,
        voiceAudioURLs: [URL],
        audioSubtitlesURL: URL?,
        audioSubtitlesRoleRawValue: String?,
        redditTranslationsUrl: URL?,
        redditTranslationsTitle: String?,
        autoOpenMediaPlayer: Bool,
        author: String,
        rssURLs: [URL],
        rssTitles: [String],
        isRSSAvailable: Bool,
        meaningfulContentMinLength: Int,
        injectEntryImageIntoHeader: Bool,
        displayPublicationDate: Bool
    ) {
        if let voiceFrameUrl {
            self.voiceFrameUrl = voiceFrameUrl
        }
        if !voiceAudioURLs.isEmpty {
            self.voiceAudioURL = voiceAudioURLs.first
            self.voiceAudioURLs.removeAll()
            self.voiceAudioURLs.append(objectsIn: voiceAudioURLs)
        }
        if let audioSubtitlesURL {
            self.audioSubtitlesURL = audioSubtitlesURL
            self.audioSubtitlesRoleRawValue = audioSubtitlesRoleRawValue ?? AudioSubtitlesRole.content.rawValue
        } else if let audioSubtitlesRoleRawValue {
            self.audioSubtitlesRoleRawValue = audioSubtitlesRoleRawValue
        }
        if let redditTranslationsUrl {
            self.redditTranslationsUrl = redditTranslationsUrl
        }
        if let redditTranslationsTitle {
            self.redditTranslationsTitle = redditTranslationsTitle
        }
        if autoOpenMediaPlayer {
            self.autoOpenMediaPlayer = true
        }
        if !author.isEmpty {
            self.author = author
        }
        if !rssURLs.isEmpty {
            self.rssURLs.removeAll()
            self.rssURLs.append(objectsIn: rssURLs)
            self.rssTitles.removeAll()
            self.rssTitles.append(objectsIn: rssTitles)
            self.isRSSAvailable = true
        } else if isRSSAvailable {
            self.isRSSAvailable = true
        }
        if meaningfulContentMinLength > 0 {
            self.meaningfulContentMinLength = meaningfulContentMinLength
        }
        self.injectEntryImageIntoHeader = injectEntryImageIntoHeader
        self.displayPublicationDate = displayPublicationDate
    }

    /// Used by subclasses of Bookmark
    @RealmBackgroundActor
    public func configureBookmark(_ bookmark: Bookmark) {
        if bookmark !== self && !bookmark.isSameObject(as: self) {
            bookmark.mergeBookmarkMetadata(
                voiceFrameUrl: voiceFrameUrl,
                voiceAudioURLs: resolvedVoiceAudioURLs,
                audioSubtitlesURL: audioSubtitlesURL,
                audioSubtitlesRoleRawValue: audioSubtitlesRoleRawValue,
                redditTranslationsUrl: redditTranslationsUrl,
                redditTranslationsTitle: redditTranslationsTitle,
                autoOpenMediaPlayer: autoOpenMediaPlayer,
                author: author,
                rssURLs: Array(rssURLs),
                rssTitles: Array(rssTitles),
                isRSSAvailable: isRSSAvailable,
                meaningfulContentMinLength: meaningfulContentMinLength,
                injectEntryImageIntoHeader: injectEntryImageIntoHeader,
                displayPublicationDate: displayPublicationDate
            )
        }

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
                    try historyRecord.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                }
            }
            completedSuccessfully = true
        }
    }
}

extension Bookmark: BigSyncInboundSemanticIdentityValidating {
    public static func validateInboundSemanticRecord(_ record: CKRecord) throws {
        _ = try inboundURL(record)
    }

    public static func validateInboundSemanticReplacement(_ record: CKRecord, existingObject: Object?) throws {
        let incoming = try inboundURL(record)
        guard let existingObject else { return }
        guard let existing = existingObject as? Bookmark,
              BigSyncRecordIdentity.recordName(for: existing) == record.recordID.recordName else {
            throw ReaderContentIdentityError.malformedInboundIdentity
        }
        let sameURL = existing.url.absoluteString.utf8.elementsEqual(incoming.absoluteString.utf8)
        if existing is ContentFile || existing is ContentPackageFile {
            guard sameURL else { throw ReaderContentIdentityError.conflictingURL }
            return
        }
        let key = existing.compoundKey
        let storedAddress = HistoryRecord.canonicalHistoryURL(for: existing.url)
        let incomingAddress = HistoryRecord.canonicalHistoryURL(for: incoming)
        let sameSnippet: Bool
        if let stored = storedAddress.snippetKey, let received = incomingAddress.snippetKey {
            sameSnippet = stored.utf8.elementsEqual(received.utf8)
        } else {
            sameSnippet = false
        }
        if sameURL || storedAddress.absoluteString.utf8.elementsEqual(incomingAddress.absoluteString.utf8)
            || sameSnippet {
            // A generated snippet URL can repeat the very same short body
            // hash as the primary key. Independent snippets can share both.
            // Editing a snippet in place normally changes its hash while
            // leaving the URL and primary key unchanged.
            if storedAddress.canUseHTMLForReaderContentKey, let storedHTML = existing.html,
               legacyReaderContentCompoundKey(url: nil, html: storedHTML) == key {
                if let body = try inboundHTML(record) {
                    if !storedHTML.utf8.elementsEqual(body.utf8),
                       legacyReaderContentCompoundKey(url: nil, html: body) == key {
                        throw ReaderContentIdentityError.conflictingURL
                    }
                } else if storedAddress.snippetKey == key || storedAddress.absoluteString == "about:blank" {
                    throw ReaderContentIdentityError.conflictingURL
                }
            }
            return
        }

        // Clipboard import can rebind a URL-keyed History row to the snippet
        // route for its persisted key. The shortened key alone cannot identify
        // which original route was rebound.
        let clipboardRebinding = existing is HistoryRecord
            && ReaderContentLoader.snippetURL(key: key).map { reboundURL in
                [(storedAddress, incomingAddress), (incomingAddress, storedAddress)].contains { original, rebound in
                    original.isSnippetURL && rebound.absoluteString.utf8.elementsEqual(reboundURL.absoluteString.utf8)
                        && ReaderPersistentIdentity.matchesURL(key, original)
                }
            } == true

        // HTML-keyed bookmarks can come from different snippets of the same
        // body. Require the full body to match when neither address proves
        // that relationship. The legacy key is only a shortened hash.
        let htmlRebinding = (storedAddress.snippetKey != nil || storedAddress.absoluteString == "about:blank")
            && (incomingAddress.snippetKey != nil || incomingAddress.absoluteString == "about:blank")
            && ReaderBookmarkIdentity.address(forKey: key, url: existing.url)
                == ReaderBookmarkIdentity.address(forKey: key, url: incoming)
        guard clipboardRebinding || htmlRebinding,
              let storedHTML = existing.html, !storedHTML.isEmpty,
              let incomingHTML = try inboundHTML(record),
              storedHTML.utf8.elementsEqual(incomingHTML.utf8) else {
            throw ReaderContentIdentityError.conflictingURL
        }
    }

    private static func inboundURL(_ record: CKRecord) throws -> URL {
        let prefix = className() + "."
        let name = record.recordID.recordName
        // The primary key travels in the record name. Its historical value
        // may come from a URL, HTML, or an assigned snippet identifier.
        guard record.recordType == className(), name.hasPrefix(prefix), name.count > prefix.count,
              let address = record["url"] as? String, !address.isEmpty,
              let url = URL(string: address), url.readerContentURL != nil,
              url.absoluteString.utf8.elementsEqual(address.utf8) else {
            throw ReaderContentIdentityError.malformedInboundIdentity
        }
        return url
    }

    private static func inboundHTML(_ record: CKRecord) throws -> String? {
        if let legacyHTML = record["htmlContent"] as? String { return legacyHTML }
        if let data = record["content"] as? Data { return contentToHTML(content: data) }
        guard let asset = record["content"] as? CKAsset, let fileURL = asset.fileURL else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw BigSyncSemanticAdmissionUnavailable(entityType: record.recordType)
        }
        return contentToHTML(content: data)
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
    internal static func existingContent(forKey key: String?, url: URL?, html: String? = nil, in realm: Realm) throws -> Self? {
        let primary = try primaryContent(forKey: key, url: url, html: html, in: realm)
        if let primary, Self.self != Bookmark.self || !primary.isDeleted { return primary }

        let legacy = try legacyContent(forKey: key, url: url, html: html, in: realm, hasValidatedPrimary: primary != nil)
        if let legacy, !legacy.isDeleted { return legacy }
        return primary ?? legacy
    }

    internal static func removeMatchingContent(url: URL, html: String?, in realm: Realm) throws -> Bookmark? {
        precondition(realm.isInWriteTransaction)
        let key = makePrimaryKey(url: url, html: html)
        let primary = try primaryContent(forKey: key, url: url, html: html, in: realm)
        let legacy = try legacyContent(forKey: key, url: url, html: html, in: realm, hasValidatedPrimary: primary != nil)
        let live = [primary, legacy].compactMap { $0 }.filter { !$0.isDeleted }
        guard let preferred = live.first else { return nil }

        let timestamp = Date()
        for bookmark in live {
            bookmark.isDeleted = true
            try bookmark.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
        }
        return preferred
    }

    private static func primaryContent(forKey key: String?, url: URL?, html: String?, in realm: Realm) throws -> Self? {
        guard let key, let row = realm.object(ofType: Self.self, forPrimaryKey: key) else { return nil }
        try validateIdentity(row, key: key, url: url, html: html)
        return row
    }

    private static func legacyContent(
        forKey key: String?, url: URL?, html: String?, in realm: Realm, hasValidatedPrimary: Bool
    ) throws -> Self? {
        guard let key, key.hasPrefix("v2"), key == makeReaderContentCompoundKey(url: url, html: html),
              let old = legacyReaderContentCompoundKey(url: url, html: html),
              let row = realm.object(ofType: Self.self, forPrimaryKey: old) else { return nil }
        do {
            try validateIdentity(row, key: old, url: url, html: html)
            return row
        } catch ReaderContentIdentityError.conflictingURL {
            // A verified primary can be used independently of an unrelated
            // legacy row. Otherwise, refuse to create at an ambiguous route.
            if !hasValidatedPrimary, let url, row.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) {
                throw ReaderContentIdentityError.conflictingURL
            }
            return nil
        }
    }

    private static func validateIdentity(_ existing: Bookmark, key: String, url: URL?, html: String?) throws {
        let address = ReaderBookmarkIdentity.address(forKey: key, url: url)
        let stored = ReaderBookmarkIdentity.address(forKey: key, url: existing.url)
        guard stored.map({ Data($0.utf8) }) == address.map({ Data($0.utf8) }) else {
            throw ReaderContentIdentityError.conflictingURL
        }
        if address == nil, Self.self == Bookmark.self || (Self.self == HistoryRecord.self && html != nil) {
            // Internal snippet URLs can be aliases, or even identical for two
            // different bodies sharing a legacy short key.
            guard let html, let storedHTML = existing.html,
                  storedHTML.utf8.elementsEqual(html.utf8) else {
                throw ReaderContentIdentityError.conflictingURL
            }
        }
    }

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
            return try add(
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

    /// Save the limited metadata carried by an external web link.
    @RealmBackgroundActor
    static func saveWebLink(
        url: URL,
        title: String?,
        realmConfiguration: Realm.Configuration
    ) async throws {
        guard url.isHTTP, let host = url.host, !host.isEmpty else {
            throw URLError(.unsupportedURL)
        }
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration, storageAdmission: admission)
        let key = Bookmark.makePrimaryKey(url: url)
        let suppliedTitle = title.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }

        func validateAdmission() throws {
            try Task.checkCancellation()
            guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration) }) else {
                throw RealmBackgroundActorError.realmFileChangedDuringOpen
            }
        }
        try await realm.asyncWritePreservingOwnership {
            try validateAdmission()
            if let bookmark = try Bookmark.existingContent(forKey: key, url: url, in: realm) {
                let canFillTitle = bookmark.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || bookmark.title == bookmark.url.absoluteString
                let updatedTitle = canFillTitle ? suppliedTitle : nil
                let titleChanged = updatedTitle.map { $0 != bookmark.title } ?? false
                guard bookmark.isDeleted || titleChanged else { return }
                if let updatedTitle, titleChanged {
                    bookmark.title = updatedTitle
                }
                bookmark.isDeleted = false
                try bookmark.refreshChangeMetadataThrowing(explicitlyModified: true)
                try validateAdmission()
                return
            }

            _ = try Bookmark.add(
                url: url,
                title: suppliedTitle ?? url.absoluteString,
                isFromClipboard: false,
                rssContainsFullContent: false,
                isReaderModeByDefault: false,
                isReaderModeAvailable: false,
                isReaderModeOfferHidden: false,
                realm: realm
            )
            try validateAdmission()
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
    ) throws -> Bookmark {
        precondition(realm.isInWriteTransaction)
        let identityHTML = html ?? ((url?.canUseHTMLForReaderContentKey ?? true) ? contentToHTML(content: content) : nil)
        let pk = Bookmark.makePrimaryKey(url: url, html: identityHTML)
        if let bookmark = try Bookmark.existingContent(forKey: pk, url: url, html: identityHTML, in: realm) {
            bookmark.title = title
            bookmark.imageUrl = imageUrl
            bookmark.sourceIconURL = sourceIconURL
            if let html = html {
                bookmark.html = html
            } else if let content = content {
                bookmark.htmlContent = nil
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
            if bookmark.isDeleted {
                bookmark.autoOpenMediaPlayer = autoOpenMediaPlayer
            } else if autoOpenMediaPlayer {
                bookmark.autoOpenMediaPlayer = true
            }
            bookmark.isDeleted = false
            configure(bookmark)
            try bookmark.refreshChangeMetadataThrowing(explicitlyModified: true)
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
            if bookmark.compoundKey != pk {
                _ = try Bookmark.existingContent(forKey: bookmark.compoundKey, url: bookmark.url, html: bookmark.html, in: realm)
            }
            realm.add(bookmark, update: .modified)
            configure(bookmark)
            try bookmark.refreshChangeMetadataThrowing(explicitlyModified: true)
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
                try record.refreshChangeMetadataThrowing(
                    explicitlyModified: true,
                    at: date
                )
            }
        }
    }
}
