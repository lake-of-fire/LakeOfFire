import Foundation
@_exported import LakeOfFireShareSupport
import struct LakeKit.AccountSessionAccess
import struct LakeKit.AccountSessionSnapshot
import LakeOfFireCore
import RealmSwift
import SwiftUIWebView
import SwiftUtilities
import RealmSwiftGaps
import BigSyncKit

public let clipboardIndicatorPrefixPattern = #"^(?:📎\s*)+"#

public extension String {
    func removingClipboardIndicatorPrefix() -> String {
        replacingOccurrences(of: clipboardIndicatorPrefixPattern, with: "", options: [.regularExpression])
    }

    func removingClipboardIndicatorIfNeeded(_ shouldRemove: Bool) -> String {
        guard shouldRemove else { return self }
        return removingClipboardIndicatorPrefix()
    }
}

@globalActor
public actor ReaderContentReadingProgressLoader {
    public static var shared = ReaderContentReadingProgressLoader()
    
    public init() { }
    
    /// Float is progress, Bool is whether article is "finished".
    public static var readingProgressLoader: ((URL) async throws -> (Float, Bool)?)?
    public static var readingProgressMetadataLoader: ((URL) async throws -> ReaderContentProgressMetadata?)?
    public static var ebookInitialRestoreLoader: ((URL) async throws -> ReaderContentEbookInitialRestore?)?
}

public struct ReaderContentEbookInitialRestore: Sendable {
    public let cfi: String
    public let fractionalCompletion: Float?

    public init(cfi: String, fractionalCompletion: Float?) {
        self.cfi = cfi
        self.fractionalCompletion = fractionalCompletion
    }
}

public struct ReaderContentProgressMetadata: Sendable {
    public let totalWordCount: Int?
    public let remainingTime: TimeInterval?

    public init(totalWordCount: Int?, remainingTime: TimeInterval?) {
        self.totalWordCount = totalWordCount
        self.remainingTime = remainingTime
    }
}

public enum ReaderContentKind: String, CaseIterable, Sendable {
    case readerContent
    case contentListing
}

public enum AudioSubtitlesRole: String, CaseIterable, Sendable {
    case content
    case media
}

public enum ReaderPrimaryMediaKind: String, Sendable, Codable {
    case audio
    case video
}

private enum ReaderContentFormatters {
    static let snippetChromeDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M/d/yy"
        return formatter
    }()
}

public extension Date {
    var readerSnippetChromeDateString: String {
        ReaderContentFormatters.snippetChromeDate.string(from: self)
    }
}

public protocol ReaderContentProtocol: RealmSwift.Object, ObjectKeyIdentifiable, Equatable, ThreadConfined, ChangeMetadataRecordable {
    var realm: Realm? { get }
    
    var compoundKey: String { get set }
    var keyPrefix: String? { get }
    
    var url: URL { get set }
    var title: String { get set }
    var isTitlePrefixOfContent: Bool { get set }
    var author: String { get set }
    var imageUrl: URL? { get set }
    var sourceIconURL: URL? { get set }
    // Use the persisted legacy field on Bookmark and its subclasses. Without
    // a requirement, generic HTML access always calls the nil default below.
    var htmlContent: String? { get set }
    var content: Data? { get set }
    var publicationDate: Date? { get set }
    var readerContentKindRawValue: String { get set }
    var feedEntryCollectionKey: String? { get set }
    var feedEntryCollectionScheme: String? { get set }
    var feedEntryCollectionTerm: String? { get set }
    var feedEntryCollectionTitle: String? { get set }
    var isFromClipboard: Bool { get set }
    var isPhysicalMedia: Bool { get set }
    
    var isReaderModeOfferHidden: Bool { get set }

    // Caches.
    var isReaderModeAvailable: Bool { get set }
    
    // TODO: Don't populate these if they already exist in My Library... or cull
    var rssURLs: List<URL> { get }
    var rssTitles: List<String> { get }
    var isRSSAvailable: Bool { get set }
    
    // Feed entry metadata.
    var voiceFrameUrl: URL? { get set }
    var voiceAudioURL: URL? { get set }
    var voiceAudioURLs: RealmSwift.List<URL> { get set }
    var audioSubtitlesURL: URL? { get set }
    var audioSubtitlesRoleRawValue: String? { get set }
    var primaryMediaIdentity: String? { get set }
    var primaryMediaSourceURL: URL? { get set }
    var primaryMediaKindRawValue: String? { get set }
    var primaryMediaDuration: Double? { get set }
    var primaryMediaLastPlaybackTime: Double? { get set }
    var offlineMediaID: String? { get set }
    var redditTranslationsUrl: URL? { get set }
    var redditTranslationsTitle: String? { get set }
    var autoOpenMediaPlayer: Bool { get set }
    
    // Feed options.
    /// Whether the content be viewed directly instead of loading the URL.
    var isReaderModeByDefault: Bool { get set }
    // TODO: rename rssContainsFullContent to be more general.
    /// Whether `content` contains the full content (not just for RSS).
    var rssContainsFullContent: Bool { get set }
    var meaningfulContentMinLength: Int { get set }
    var injectEntryImageIntoHeader: Bool { get set }
    var displayPublicationDate: Bool { get set }
    
    var createdAt: Date { get }
    var modifiedAt: Date { get set }
    var isDeleted: Bool { get set }
    
    var displayAbsolutePublicationDate: Bool { get }
    var locationBarTitle: String? { get }
    
    func imageURLToDisplay() async throws -> URL?
    @RealmBackgroundActor
    func configureBookmark(_ bookmark: Bookmark)
}

public extension ReaderContentProtocol {
    var readerContentKind: ReaderContentKind {
        get { ReaderContentKind(rawValue: readerContentKindRawValue) ?? .readerContent }
        set { readerContentKindRawValue = newValue.rawValue }
    }

    var isContentListing: Bool {
        readerContentKind == .contentListing
    }

    var tracksReadingProgress: Bool {
        !isContentListing
    }

    var primaryMediaKind: ReaderPrimaryMediaKind? {
        get {
            primaryMediaKindRawValue.flatMap { ReaderPrimaryMediaKind(rawValue: $0) }
        }
        set {
            primaryMediaKindRawValue = newValue?.rawValue
        }
    }

    var defaultSnippetChromeTitle: String {
        "Snippet — \(createdAt.readerSnippetChromeDateString)"
    }

    var resolvedVoiceAudioURLs: [URL] {
        var urls = Array(voiceAudioURLs)
        if let voiceAudioURL, !urls.contains(voiceAudioURL) {
            urls.insert(voiceAudioURL, at: 0)
        }
        return urls
    }

    var audioSubtitlesRole: AudioSubtitlesRole? {
        get { audioSubtitlesRoleRawValue.flatMap(AudioSubtitlesRole.init(rawValue:)) }
        set { audioSubtitlesRoleRawValue = newValue?.rawValue }
    }

    /// An unsupported recording still belongs to this article. It must not
    /// fall back to a previous article's playable URLs in the header.
    var hasAuthoredVoiceAudio: Bool {
        voiceAudioURL != nil || !voiceAudioURLs.isEmpty
    }

    var hasContentAudio: Bool {
        hasAuthoredVoiceAudio || (audioSubtitlesURL != nil && audioSubtitlesRole != .media)
    }

    /// Headphone badges describe recordings the player can try. Keep subtitle
    /// and unsupported recording metadata available through hasContentAudio.
    var hasAudio: Bool {
        if let voiceAudioURL, ReaderRecordedAudioFormat.isPlaybackCandidate(voiceAudioURL) {
            return true
        }
        return voiceAudioURLs.contains(where: ReaderRecordedAudioFormat.isPlaybackCandidate)
    }

    var hasPrimaryMedia: Bool {
        isPhysicalMedia
            || primaryMediaIdentity != nil
            || primaryMediaSourceURL != nil
            || primaryMediaKindRawValue != nil
            || primaryMediaDuration != nil
            || primaryMediaLastPlaybackTime != nil
            || offlineMediaID != nil
    }

    var contentSubtitleURL: URL? {
        audioSubtitlesRole == .media ? nil : audioSubtitlesURL
    }

    var mediaSubtitleURL: URL? {
        audioSubtitlesRole == .media ? audioSubtitlesURL : nil
    }

    @discardableResult
    func copyReaderMediaState<T: ReaderContentProtocol>(
        to destination: T,
        preservingExistingVoiceAudioURL: Bool = true,
        defaultAudioSubtitlesRole: AudioSubtitlesRole? = nil
    ) -> T {
        destination.voiceFrameUrl = voiceFrameUrl
        let resolvedVoiceAudioURLs = resolvedVoiceAudioURLs
        let resolvedVoiceAudioURL = resolvedVoiceAudioURLs.first
        if preservingExistingVoiceAudioURL {
            destination.voiceAudioURL = resolvedVoiceAudioURL ?? destination.voiceAudioURL
        } else {
            destination.voiceAudioURL = resolvedVoiceAudioURL
        }
        destination.voiceAudioURLs.removeAll()
        destination.voiceAudioURLs.append(objectsIn: resolvedVoiceAudioURLs)
        destination.audioSubtitlesURL = audioSubtitlesURL
        destination.audioSubtitlesRoleRawValue = audioSubtitlesRoleRawValue ?? defaultAudioSubtitlesRole?.rawValue
        destination.redditTranslationsUrl = redditTranslationsUrl
        destination.redditTranslationsTitle = redditTranslationsTitle
        destination.autoOpenMediaPlayer = autoOpenMediaPlayer
        return destination
    }

    var keyPrefix: String? {
        return nil
    }

    var defaultLocationBarTitle: String? {
        let url = url
        if url.absoluteString == "about:blank" {
            return nil
        }
        if url.isReaderFileURL {
            return url.lastPathComponent
        }
        if let googleQuery = url.googleSearchQuery {
            return googleQuery
        }
        if let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            return url.normalizedHost() ?? url.absoluteString
        }
        return url.normalizedHost() ?? url.absoluteString
    }

    var locationBarTitle: String? {
        defaultLocationBarTitle
    }
    
    @MainActor
    func asyncWrite(
        account: (access: AccountSessionAccess, snapshot: AccountSessionSnapshot)? = nil,
        admittingMutation: @escaping @Sendable () -> Bool = { true },
        _ block: @escaping @RealmBackgroundActor (Realm, any ReaderContentProtocol) throws -> Void
    ) async throws {
        try Task.checkCancellation()
        guard admittingMutation() else { throw CancellationError() }
        if let account {
            guard account.snapshot.identity != .transitioning,
                  account.access.snapshot == account.snapshot else { throw CancellationError() }
        }
        guard !isInvalidated, !isDeleted, let owningRealm = realm else { return }
        let config = owningRealm.configuration
        // Preserve the physical row, including when nominated by a frozen
        // snapshot. A primary-key lookup could select a recreated successor.
        let reference = ThreadSafeReference(to: self)
        let sourceURL = url
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: config)
        try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: config, storageAdmission: admission)
            try await realm.asyncWritePreservingOwnership {
                try Task.checkCancellation()
                guard admittingMutation() else { throw CancellationError() }
                guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: config) }) else {
                    throw RealmBackgroundActorError.realmFileChangedDuringOpen
                }
                guard let content = realm.resolve(reference),
                      !content.isInvalidated, !content.isDeleted,
                      content.url == sourceURL else { return }
                try block(realm, content)
                func validateStorageAndRow() throws {
                    try Task.checkCancellation()
                    guard !content.isInvalidated, !content.isDeleted,
                          content.url == sourceURL else { throw CancellationError() }
                    guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: config) }) else {
                        throw RealmBackgroundActorError.realmFileChangedDuringOpen
                    }
                }
                // Permission callbacks may consult Session themselves; finish
                // them before entering its nonrecursive publication lock.
                guard admittingMutation() else { throw CancellationError() }
                try validateStorageAndRow()
                if let account {
                    var didCommit = false
                    do {
                        _ = try account.access.publish(ifCurrent: account.snapshot) {
                            guard !didCommit else { return }
                            try validateStorageAndRow()
                            try realm.commitWrite()
                            didCommit = true
                        }
                    } catch {
                        if !didCommit { throw error }
                    }
                    guard didCommit else { throw CancellationError() }
                }
            }
        }()
        if !owningRealm.isFrozen {
            await owningRealm.asyncRefresh()
        }
    }
}

public protocol DeletableReaderContent: ReaderContentProtocol {
    var isDeleted: Bool { get set }
    var deleteActionTitle: String { get }
    var deletionConfirmationTitle: String { get }
    var deletionConfirmationMessage: String { get }
    var deletionConfirmationActionTitle: String { get }
    func delete() async throws
}

public extension DeletableReaderContent {
    var deletionConfirmationTitle: String {
        "Are you sure?"
    }

    var deletionConfirmationMessage: String {
        "Do you really want to delete \(title.truncate(20))? Deletion cannot be undone."
    }

    var deletionConfirmationActionTitle: String {
        "Delete"
    }
}

public extension URL {
    func matchesReaderURL(_ url: URL?) -> Bool {
        guard let url = url else { return false }
        if let lhsKey = snippetKey, let rhsKey = url.snippetKey, lhsKey == rhsKey {
            return true
        }
        let lhsContentURL = ReaderContentLoader.getContentURL(fromLoaderURL: self) ?? self
        let rhsContentURL = ReaderContentLoader.getContentURL(fromLoaderURL: url) ?? url
        if lhsContentURL == rhsContentURL {
            return true
        }
        // A fragment-only WebKit navigation changes the document location,
        // not the Reader content selection. Keep the existing selection and
        // render owner for web articles and reader-file documents. Other
        // schemes (for example ebook chapter routes) retain exact matching.
        guard let lhsScheme = lhsContentURL.scheme?.lowercased(),
              lhsScheme == rhsContentURL.scheme?.lowercased() else {
            return false
        }
        switch lhsScheme {
        case "http", "https", "reader-file":
            break
        default:
            return false
        }
        return urlsMatchWithoutHash(lhsContentURL, rhsContentURL)
    }
}

public extension WebViewState {
    func matches(content: any ReaderContentProtocol) -> Bool {
        return content.url.matchesReaderURL(pageURL)
    }
}

public extension String {
    var readerContentData: Data? {
        guard let newData = data(using: .utf8) else {
            return nil
        }
        return try? (newData as NSData).compressed(using: .lzfse) as Data
    }
}

extension String {
    // From: https://stackoverflow.com/a/50798549/89373
    public func removingHTMLTags() -> String? {
        if !contains("<") {
            return self
        }
        return replacingOccurrences(of: "<[^>]+>", with: "", options: String.CompareOptions.regularExpression, range: nil)
    }
}

fileprivate let longDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .none
    return formatter
}()

public extension ReaderContentProtocol {
    var humanReadablePublicationDate: String? {
        guard let publicationDate else { return nil}
        
        let oneMonthAgo = Calendar.current.date(byAdding: .month, value: -1, to: Date())
        if displayAbsolutePublicationDate || oneMonthAgo.map({ publicationDate < $0 }) == true {
            return longDateFormatter.string(from: publicationDate)
        } else {
            return ReaderDateFormatter.relativeString(from: publicationDate)
        }
    }
    
    static func contentToHTML(legacyHTMLContent: String? = nil, content: Data?) -> String? {
        if let legacyHtml = legacyHTMLContent {
            return legacyHtml
        }
        guard let content else { return nil }
        let nsContent: NSData = content as NSData
        guard let data = try? nsContent.decompressed(using: .lzfse) as Data? else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }
    
    @MainActor
    public func htmlToDisplay(readerFileManager: ReaderFileManager) async throws -> String? {
        // Select metadata storage once; a suspended read must not follow a new
        // account's process-global configuration.
        let configuration = ReaderContentLoader.historyRealmConfiguration
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: configuration)
        let result = try await htmlToDisplay(
            readFile: { try await readerFileManager.read(fileURL: $0) },
            resolveMIMEType: { fileURL in
                try await RealmBackgroundActor.shared.prepareStorage(
                    for: configuration, storageAdmission: admission
                )
                let realm = try await RealmWriteExecutionProtection.open(configuration: configuration)
                guard admission.matchesCurrentStorageIdentity({
                    RealmBackgroundActor.shared.realmCacheKey(for: configuration)
                }) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
                return realm.objects(ContentFile.self)
                    .filter(NSPredicate(format: "isDeleted == %@ AND url == %@",
                        NSNumber(booleanLiteral: false), fileURL.absoluteString))
                    .first?.mimeType
            }
        )
        guard admission.matchesCurrentStorageIdentity({
            RealmBackgroundActor.shared.realmCacheKey(for: configuration)
        }) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
        return result
    }

    /// Dependencies return detached values; managed fields stay on MainActor.
    @MainActor
    internal func htmlToDisplay(
        readFile: @MainActor (URL) async throws -> Data?,
        resolveMIMEType: @MainActor (URL) async throws -> String?
    ) async throws -> String? {
        guard !isInvalidated else { return nil }
        if rssContainsFullContent || isFromClipboard {
            try Task.checkCancellation()
            return html
        }
        let contentURL = url
        let contentKey = compoundKey
        let reference = ReaderContentLoader.ContentReference(content: self)
        guard contentURL.isReaderFileURL else { return nil }
        guard let data = try? await readFile(contentURL) else {
            try Task.checkCancellation()
            return nil
        }
        try Task.checkCancellation()
        try reference?.validateStorage()
        guard !isInvalidated, compoundKey == contentKey, url == contentURL else { return nil }
        let mimeType = try? await resolveMIMEType(contentURL)
        try Task.checkCancellation()
        try reference?.validateStorage()
        guard !isInvalidated, compoundKey == contentKey, url == contentURL else { return nil }
        return ReaderContentLoader.normalizeIngestedText(
            String(decoding: data, as: UTF8.self),
            mimeType: mimeType,
            pathExtension: contentURL.pathExtension,
            source: .file
        ).html
    }

    /// Deprecated, use `content` or `html`.
    var htmlContent: String? {
        get {
            return nil
        }
        set { }
    }
    
    public var html: String? {
        get {
            Self.contentToHTML(legacyHTMLContent: htmlContent, content: content)
        }
        set {
            htmlContent = nil
            content = newValue?.readerContentData
        }
    }
    
    var hasHTML: Bool {
        if rssContainsFullContent || isFromClipboard || url.isSnippetURL {
            if htmlContent != nil {
                return true
            }
            return content != nil
        } else if url.isReaderFileURL {
            return true // Expects file to exist
        }
        return false
    }

    var needsClipboardIndicator: Bool {
        isFromClipboard || url.isSnippetURL
    }
    
    var titleForDisplay: String {
        get {
            ReaderContentLoader.resolvedDisplayTitle(
                title,
                needsClipboardIndicator: needsClipboardIndicator,
                addClipboardIndicator: needsClipboardIndicator
            )
        }
    }
    
    static func makePrimaryKey(url: URL? = nil, html: String? = nil) -> String? {
        return makeReaderContentCompoundKey(url: url, html: html)
    }
    
    func updateCompoundKey() {
        compoundKey = makeReaderContentCompoundKey(url: url, html: html) ?? compoundKey
    }
}

public extension ReaderContentProtocol {
//    var rawEntryThumbnailContentMode: Int = UIView.ContentMode.scaleAspectFill.rawValue
    /*var entryThumbnailContentMode: UIView.ContentMode {
        get {
            return UIView.ContentMode(rawValue: rawEntryThumbnailContentMode)!
        }
        set {
            rawEntryThumbnailContentMode = newValue.rawValue
        }
    }*/
    
//    var isReaderModeByDefault: Bool {
//        if isFromClipboard {
//            return true
//        }
////        guard let bareHostURL = URL(string: "\(url.scheme ?? "https")://\(url.host ?? "")") else { return false }
////        let exists = realm.objects(FeedEntry.self).contains { $0.url.absoluteString.starts(with: bareHostURL.absoluteString) && $0.isReaderModeByDefault } // not strict enough?
//        guard let configuration = realm?.configuration else { return false }
//        let exists = try! !Realm(configuration: configuration).objects(FeedEntry.self).filter(NSPredicate(format: "url == %@", url.absoluteString)).where { $0.isReaderModeByDefault }.isEmpty
//        return exists
//    }
}

/// The exact committed change, independent of any slower history update.
/// Only the removed revision may be restored, preserving saved metadata.
public struct ReaderBookmarkMutation: Sendable {
    public let saved: Bool
    fileprivate let key: String
    fileprivate let modifiedAt: Date
    fileprivate let generation: UInt64
    fileprivate let admission: RealmStorageAdmission
    fileprivate let url: URL
    fileprivate let html: String?

    @RealmBackgroundActor
    private func matchingBookmark(in realm: Realm) throws -> Bookmark? {
        guard generation == ReaderContentLoader.bookmarkRealmConfigurationGeneration,
              admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realm.configuration) }),
              let bookmark = realm.object(ofType: Bookmark.self, forPrimaryKey: key),
              bookmark.modifiedAt == modifiedAt, bookmark.isDeleted == !saved,
              let current = try Bookmark.existingContent(
                forKey: Bookmark.makePrimaryKey(url: url, html: html), url: url, html: html, in: realm
              ), current.isDeleted == !saved else { return nil }
        return bookmark
    }

    @RealmBackgroundActor
    public func isCurrent() async throws -> Bool {
        guard generation == ReaderContentLoader.bookmarkRealmConfigurationGeneration else { return false }
        let realm = try await RealmBackgroundActor.shared.cachedRealm(
            for: ReaderContentLoader.bookmarkRealmConfiguration, storageAdmission: admission
        )
        await realm.asyncRefresh()
        return try matchingBookmark(in: realm) != nil
    }

    @RealmBackgroundActor
    public func undoRemoval() async throws {
        guard !saved, generation == ReaderContentLoader.bookmarkRealmConfigurationGeneration else { return }
        let realm = try await RealmBackgroundActor.shared.cachedRealm(
            for: ReaderContentLoader.bookmarkRealmConfiguration, storageAdmission: admission
        )
        try await realm.asyncWritePreservingOwnership {
            try Task.checkCancellation()
            guard let bookmark = try matchingBookmark(in: realm) else { return }
            bookmark.isDeleted = false
            try bookmark.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
    }
}

public extension ReaderContentProtocol {
    /// Returns whether the result is having a bookmark or not.
    @MainActor
    func toggleBookmark(realmConfiguration: Realm.Configuration) async throws -> Bool {
        guard !isInvalidated else { throw CancellationError() }
        return try await writeBookmark(realmConfiguration: realmConfiguration, toggling: true).saved
    }

    @MainActor
    func toggleReaderBookmark() async throws -> ReaderBookmarkMutation {
        try await writeBookmark(realmConfiguration: ReaderContentLoader.bookmarkRealmConfiguration, toggling: true)
    }

    @MainActor
    func addBookmark(realmConfiguration: Realm.Configuration) async throws {
        guard !isInvalidated else { throw CancellationError() }
        _ = try await writeBookmark(realmConfiguration: realmConfiguration, toggling: false)
    }

    @MainActor
    private func writeBookmark(realmConfiguration: Realm.Configuration, toggling: Bool) async throws -> ReaderBookmarkMutation {
        let generation = ReaderContentLoader.bookmarkRealmConfigurationGeneration
        guard !isInvalidated else { throw CancellationError() }
        try Task.checkCancellation()
        let historyRealmConfiguration = ReaderContentLoader.historyRealmConfiguration
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        let historyAdmission = RealmBackgroundActor.shared.realmCacheKey(for: historyRealmConfiguration) == RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration)
            ? admission : RealmBackgroundActor.shared.captureStorageAdmission(for: historyRealmConfiguration)
        let sourceReference = ReaderContentLoader.ContentReference(content: self)
        let sourceObjectReference = self.realm.map { _ in ThreadSafeReference(to: self) }
        let url = url
        let title = title
        let html = html
        let content = content
        let publicationDate = publicationDate
        let readerContentKind = readerContentKind
        let feedEntryCollectionKey = feedEntryCollectionKey
        let feedEntryCollectionScheme = feedEntryCollectionScheme
        let feedEntryCollectionTerm = feedEntryCollectionTerm
        let feedEntryCollectionTitle = feedEntryCollectionTitle
        let imageURL: URL?
        if let feed = self as? FeedEntry {
            imageURL = feed.storedImageURLToDisplay
        } else {
            imageURL = imageUrl
        }
        let sourceIconURL = sourceIconURL
        let isFromClipboard = isFromClipboard
        let isTitlePrefixOfContent = isTitlePrefixOfContent
        let isReaderModeByDefault = isReaderModeByDefault
        let rssContainsFullContent = rssContainsFullContent
        let isReaderModeAvailable = isReaderModeAvailable
        let isReaderModeOfferHidden = isReaderModeOfferHidden
        let voiceFrameURL = voiceFrameUrl
        let resolvedVoiceAudioURLList = resolvedVoiceAudioURLs
        let resolvedAudioSubtitlesURL = audioSubtitlesURL
        let resolvedAudioSubtitlesRoleRawValue = audioSubtitlesRoleRawValue
        let resolvedRedditTranslationsURL = redditTranslationsUrl
        let resolvedRedditTranslationsTitle = redditTranslationsTitle
        let autoOpenMediaPlayer = autoOpenMediaPlayer
        let author = author
        let sourceRSSURLs = Array(rssURLs)
        let sourceRSSTitles = Array(rssTitles)
        let isRSSAvailable = isRSSAvailable
        let meaningfulContentMinLength = meaningfulContentMinLength
        let injectEntryImageIntoHeader = injectEntryImageIntoHeader
        let displayPublicationDate = displayPublicationDate
        return try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration, storageAdmission: admission)
            let sourceRealm: Realm?
            if let sourceReference {
                sourceRealm = try await RealmBackgroundActor.shared.cachedRealm(for: sourceReference.realmConfiguration, storageAdmission: sourceReference.storageAdmission)
            } else {
                sourceRealm = nil
            }
            let mutation = try await realm.asyncWritePreservingOwnership { () throws -> ReaderBookmarkMutation in
                func receipt(_ bookmark: Bookmark) -> ReaderBookmarkMutation {
                    ReaderBookmarkMutation(saved: !bookmark.isDeleted, key: bookmark.compoundKey,
                        modifiedAt: bookmark.modifiedAt, generation: generation, admission: admission,
                        url: url, html: html)
                }
                try Task.checkCancellation()
                guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration) }) else {
                    throw RealmBackgroundActorError.realmFileChangedDuringOpen
                }
                let sourceContent: Self?
                if let sourceReference, let sourceRealm, let sourceObjectReference {
                    if sourceRealm != realm { sourceRealm.refresh() }
                    try sourceReference.validateStorage()
                    guard let original = sourceRealm.resolve(sourceObjectReference),
                          !original.isInvalidated, original.url == url else {
                        throw CancellationError()
                    }
                    sourceContent = original
                } else { sourceContent = nil }
                guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration) }) else {
                    throw RealmBackgroundActorError.realmFileChangedDuringOpen
                }
                if toggling, let removed = try Bookmark.removeMatchingContent(url: url, html: html, in: realm) {
                    return receipt(removed)
                }
                let bookmarkImageURL: URL?
                if let sourceContent, let feed = sourceContent as? FeedEntry {
                    bookmarkImageURL = feed.importImageURLWithoutCaching()
                } else {
                    bookmarkImageURL = imageURL
                }
                let added = try Bookmark.add(
                    url: url,
                    title: title,
                    imageUrl: bookmarkImageURL,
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
                    realm: realm,
                    configure: { managedBookmark in
                        if let sourceContent {
                            sourceContent.configureBookmark(managedBookmark)
                        } else {
                            managedBookmark.mergeBookmarkMetadata(
                                voiceFrameUrl: voiceFrameURL,
                                voiceAudioURLs: resolvedVoiceAudioURLList,
                                audioSubtitlesURL: resolvedAudioSubtitlesURL,
                                audioSubtitlesRoleRawValue: resolvedAudioSubtitlesRoleRawValue,
                                redditTranslationsUrl: resolvedRedditTranslationsURL,
                                redditTranslationsTitle: resolvedRedditTranslationsTitle,
                                autoOpenMediaPlayer: autoOpenMediaPlayer,
                                author: author,
                                rssURLs: sourceRSSURLs,
                                rssTitles: sourceRSSTitles,
                                isRSSAvailable: isRSSAvailable,
                                meaningfulContentMinLength: meaningfulContentMinLength,
                                injectEntryImageIntoHeader: injectEntryImageIntoHeader,
                                displayPublicationDate: displayPublicationDate
                            )
                        }
                    }
                )
                return receipt(added)
            }
            guard mutation.saved else { return mutation }

            let historyRealm = try await RealmBackgroundActor.shared.cachedRealm(for: historyRealmConfiguration, storageAdmission: historyAdmission)
            if let historyRecord = HistoryRecord.openedRecords(matching: url, in: historyRealm)
                .sorted(by: [
                    SortDescriptor(keyPath: "lastVisitedAt", ascending: false),
                    SortDescriptor(keyPath: "compoundKey", ascending: true),
                ])
                .first {
                let historyReference = ThreadSafeReference(to: historyRecord)
                try await historyRealm.asyncWritePreservingOwnership {
                    try Task.checkCancellation()
                    guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration) }),
                          historyAdmission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: historyRealmConfiguration) }) else {
                        throw RealmBackgroundActorError.realmFileChangedDuringOpen
                    }
                    if realm != historyRealm { realm.refresh() }
                    guard let bookmark = try Bookmark.existingContent(
                        forKey: Bookmark.makePrimaryKey(url: url, html: html), url: url, html: html, in: realm
                    ), !bookmark.isDeleted else { return }
                    guard let current = historyRealm.resolve(historyReference),
                          !current.isDeleted, current.isDemoted != false else { return }
                    current.isDemoted = false
                    try current.refreshChangeMetadataThrowing(explicitlyModified: true)
                }
            }
            return mutation
        }()
    }
    
    /// Returns whether a matching bookmark was found and deleted.
    @MainActor
    func removeBookmark(realmConfiguration: Realm.Configuration) async throws -> Bool {
        guard !isInvalidated else { throw CancellationError() }
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        let sourceReference = ReaderContentLoader.ContentReference(content: self)
        let sourceObjectReference = self.realm.map { _ in ThreadSafeReference(to: self) }
        let url = url
        let html = html
        return try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration, storageAdmission: admission)
            let sourceRealm: Realm?
            if let sourceReference {
                sourceRealm = try await RealmBackgroundActor.shared.cachedRealm(for: sourceReference.realmConfiguration, storageAdmission: sourceReference.storageAdmission)
            } else {
                sourceRealm = nil
            }
            return try await realm.asyncWritePreservingOwnership {
                try Task.checkCancellation()
                if let sourceReference, let sourceRealm, let sourceObjectReference {
                    if sourceRealm != realm { sourceRealm.refresh() }
                    try sourceReference.validateStorage()
                    guard let original = sourceRealm.resolve(sourceObjectReference),
                          !original.isInvalidated, original.url == url else {
                        throw CancellationError()
                    }
                }
                guard admission.matchesCurrentStorageIdentity({ RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration) }) else {
                    throw RealmBackgroundActorError.realmFileChangedDuringOpen
                }
                return try Bookmark.removeMatchingContent(url: url, html: html, in: realm) != nil
            }
        }()
    }
    
    func bookmarkExists(realmConfiguration: Realm.Configuration) -> Bool {
        let html = html
        guard let realm = try? RealmWriteExecutionProtection.openRealm(configuration: realmConfiguration),
              let bookmark = try? Bookmark.existingContent(
                forKey: Bookmark.makePrimaryKey(url: url, html: html), url: url, html: html, in: realm
              ) else { return false }
        return !bookmark.isDeleted
    }
    
    func fetchBookmarks(realmConfiguration: Realm.Configuration) -> [Bookmark] {
        guard let realm = try? RealmWriteExecutionProtection.openRealm(configuration: realmConfiguration) else { return [] }
        return Array(realm.objects(Bookmark.self).where({ $0.isDeleted == false }).sorted(by: \.createdAt)).reversed()
    }
    
    @RealmBackgroundActor
    func addHistoryRecord(
        realmConfiguration: Realm.Configuration,
        pageURL: URL,
        bookmarkRealmConfiguration: Realm.Configuration? = nil,
        historyStorageAdmission: RealmStorageAdmission? = nil,
        bookmarkStorageAdmission: RealmStorageAdmission? = nil,
        sourceStorageAdmission: RealmStorageAdmission? = nil,
        admission: ReaderContentLoadAdmission? = nil
    ) async throws -> HistoryRecord {
        try admission?.checkActive()
        guard !isInvalidated, !isDeleted else { throw CancellationError() }
        let bookmarkRealmConfiguration = bookmarkRealmConfiguration ?? ReaderContentLoader.bookmarkRealmConfiguration
        let sourceReference = ReaderContentLoader.ContentReference(
            content: self, storageAdmission: sourceStorageAdmission
        )
        let snapshot = ReaderHistorySourceSnapshot(source: self)
        let historyURL = HistoryRecord.canonicalHistoryURL(for: pageURL)
        let historyAdmission = historyStorageAdmission ?? RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        let bookmarkAdmission = bookmarkStorageAdmission ?? (RealmBackgroundActor.shared.realmCacheKey(for: bookmarkRealmConfiguration) == RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration)
            ? historyAdmission : RealmBackgroundActor.shared.captureStorageAdmission(for: bookmarkRealmConfiguration))
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: realmConfiguration, storageAdmission: historyAdmission)
        let sourceRealm: Realm?
        if let sourceReference {
            sourceRealm = try await RealmBackgroundActor.shared.cachedRealm(for: sourceReference.realmConfiguration, storageAdmission: sourceReference.storageAdmission)
        } else {
            sourceRealm = nil
        }
        let bookmarkRealm = try await RealmBackgroundActor.shared.cachedRealm(for: bookmarkRealmConfiguration, storageAdmission: bookmarkAdmission)
        func validateStorage() throws {
            let actor = RealmBackgroundActor.shared
            guard historyAdmission.matchesCurrentStorageIdentity({ actor.realmCacheKey(for: realmConfiguration) }),
                  bookmarkAdmission.matchesCurrentStorageIdentity({ actor.realmCacheKey(for: bookmarkRealmConfiguration) }) else {
                throw RealmBackgroundActorError.realmFileChangedDuringOpen
            }
            try sourceReference?.validateStorage()
        }
#if DEBUG
        await ReaderContentLoader.contentWriteGateForTesting?(.historyCreation)
#endif
        let recordKey = try await realm.asyncWritePreservingOwnership { () throws -> String in
            try Task.checkCancellation()
            try admission?.checkActive()
            try validateStorage()
            // A visit may revive its history row, but deleting the discovered
            // source while admission suspends cancels this copy operation.
            if let sourceReference, let sourceRealm {
                if sourceRealm != realm { sourceRealm.refresh() }
                guard let source = sourceRealm.object(ofType: sourceReference.contentType,
                    forPrimaryKey: sourceReference.contentKey) as? any ReaderContentProtocol,
                    !source.isDeleted else { throw CancellationError() }
            }
            if bookmarkRealm != realm && bookmarkRealm != sourceRealm { bookmarkRealm.refresh() }
            try admission?.checkActive()
            let timestamp = Date()
            let matchingRecords = HistoryRecord.records(matching: historyURL, in: realm)
            let canonical = try HistoryRecord.existingContent(
                forKey: HistoryRecord.makePrimaryKey(url: historyURL, html: snapshot.html),
                url: historyURL, html: snapshot.html, in: realm)
            let sort = [SortDescriptor(keyPath: "lastVisitedAt", ascending: false),
                        SortDescriptor(keyPath: "compoundKey", ascending: true)]
            let record = matchingRecords.where({ !$0.isDeleted }).sorted(by: sort).first
                ?? canonical ?? matchingRecords.where({ $0.isDeleted }).sorted(by: sort).first
                ?? HistoryRecord()
            let isNew = record.realm == nil
            if isNew { record.url = historyURL }
            snapshot.apply(to: record, isNew: isNew)
            record.lastVisitedAt = timestamp
            // addHistoryRecord is an explicit visit, so an existing tombstone
            // with this content identity can intentionally become live again.
            record.isDeleted = false
            if isNew {
                record.updateCompoundKey()
                guard realm.object(ofType: HistoryRecord.self, forPrimaryKey: record.compoundKey) == nil else {
                    throw ReaderContentIdentityError.conflictingURL
                }
                realm.add(record)
            }
            if let bookmarkID = snapshot.bookmarkID,
               let targetBookmark = bookmarkRealm.object(ofType: Bookmark.self, forPrimaryKey: bookmarkID),
               !targetBookmark.isDeleted {
                let deletedIDs = Set(bookmarkRealm.objects(Bookmark.self).where { $0.isDeleted }.map(\.compoundKey))
                for linked in HistoryRecord.openedRecords(matching: snapshot.url, in: realm)
                    .where({ $0.bookmarkID == nil || $0.bookmarkID.in(deletedIDs) }) {
                    linked.bookmarkID = bookmarkID
                    if linked !== record { try linked.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp) }
                }
            }
            if isNew {
                let bookmarked = bookmarkRealm.objects(Bookmark.self)
                    .filter(NSPredicate(format: "isDeleted == false AND url == %@", record.url.absoluteString)).first != nil
                record.isDemoted = !(record.isReaderModeByDefault || record.isReaderModeAvailable
                    || record.rssContainsFullContent || record.isFromClipboard || record.isPhysicalMedia || bookmarked)
            }
            try record.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            let recordKey = record.compoundKey
            try admission?.commit(in: realm, validateStorage: validateStorage)
            return recordKey
        }
        guard let record = realm.object(ofType: HistoryRecord.self, forPrimaryKey: recordKey), !record.isDeleted else {
            throw CancellationError()
        }
        return record
    }
}

/// Detached values captured before a visit waits for its destination writer.
/// Source identity is validated again there; no managed source survives an await.
@RealmBackgroundActor
private struct ReaderHistorySourceSnapshot {
    let url: URL
    let html: String?
    let title: String
    let isTitlePrefixOfContent: Bool
    let imageUrl: URL?
    let sourceIconURL: URL?
    let isFromClipboard: Bool
    let rssContainsFullContent: Bool
    let content: Data?
    let voiceFrameUrl: URL?
    let audioSubtitlesURL: URL?
    let audioSubtitlesRoleRawValue: String?
    let autoOpenMediaPlayer: Bool
    let injectEntryImageIntoHeader: Bool
    let publicationDate: Date?
    let readerContentKind: ReaderContentKind
    let feedEntryCollectionKey: String?
    let feedEntryCollectionScheme: String?
    let feedEntryCollectionTerm: String?
    let feedEntryCollectionTitle: String?
    let isReaderModeByDefault: Bool
    let isReaderModeAvailable: Bool
    let isReaderModeOfferHidden: Bool
    let displayPublicationDate: Bool
    let audioURLs: [URL]
    let bookmarkID: String?
    let rssURLs: [URL]
    let rssTitles: [String]
    let meaningfulContentMinLength: Int?
    let feedContainsFullContent: Bool
    let feedInjectEntryImageIntoHeader: Bool?
    let feedDisplayPublicationDate: Bool?
    let isFeedEntry: Bool
    let redditTranslationsUrl: URL?
    let redditTranslationsTitle: String?

    init(source: any ReaderContentProtocol) {
        url = source.url
        html = source.html
        title = source.title
        isTitlePrefixOfContent = source.isTitlePrefixOfContent
        if let feed = source as? FeedEntry {
            imageUrl = feed.importImageURLWithoutCaching()
        } else {
            imageUrl = source.imageUrl
        }
        sourceIconURL = source.sourceIconURL
        isFromClipboard = source.isFromClipboard
        rssContainsFullContent = source.rssContainsFullContent
        content = source.htmlContent?.readerContentData ?? source.content
        voiceFrameUrl = source.voiceFrameUrl
        audioSubtitlesURL = source.audioSubtitlesURL
        audioSubtitlesRoleRawValue = source.audioSubtitlesRoleRawValue ?? (source.audioSubtitlesURL != nil ? AudioSubtitlesRole.content.rawValue : nil)
        autoOpenMediaPlayer = source.autoOpenMediaPlayer
        injectEntryImageIntoHeader = source.injectEntryImageIntoHeader
        publicationDate = source.publicationDate
        readerContentKind = source.readerContentKind
        feedEntryCollectionKey = source.feedEntryCollectionKey
        feedEntryCollectionScheme = source.feedEntryCollectionScheme
        feedEntryCollectionTerm = source.feedEntryCollectionTerm
        feedEntryCollectionTitle = source.feedEntryCollectionTitle
        isReaderModeByDefault = source.isReaderModeByDefault
        isReaderModeAvailable = source.isReaderModeAvailable
        isReaderModeOfferHidden = source.isReaderModeOfferHidden
        displayPublicationDate = source.displayPublicationDate
        audioURLs = source.resolvedVoiceAudioURLs
        isFeedEntry = source is FeedEntry
        redditTranslationsUrl = source.redditTranslationsUrl
        redditTranslationsTitle = source.redditTranslationsTitle
        bookmarkID = source.objectSchema.objectClass == Bookmark.self ? source.compoundKey : nil
        if let feed = (source as? FeedEntry)?.getFeed() {
            rssURLs = [feed.rssUrl]
            rssTitles = [feed.title]
            meaningfulContentMinLength = feed.meaningfulContentMinLength
            feedContainsFullContent = feed.rssContainsFullContent
            feedInjectEntryImageIntoHeader = feed.injectEntryImageIntoHeader
            feedDisplayPublicationDate = feed.displayPublicationDate
        } else {
            rssURLs = []
            rssTitles = []
            meaningfulContentMinLength = nil
            feedContainsFullContent = false
            feedInjectEntryImageIntoHeader = nil
            feedDisplayPublicationDate = nil
        }
    }

    func apply(to record: HistoryRecord, isNew: Bool) {
        record.title = title
        record.isTitlePrefixOfContent = isTitlePrefixOfContent
        record.imageUrl = imageUrl
        record.sourceIconURL = sourceIconURL
        record.isFromClipboard = isFromClipboard
        record.rssContainsFullContent = rssContainsFullContent
        record.voiceFrameUrl = voiceFrameUrl
        record.audioSubtitlesURL = audioSubtitlesURL
        record.audioSubtitlesRoleRawValue = audioSubtitlesRoleRawValue
        record.autoOpenMediaPlayer = autoOpenMediaPlayer
        record.injectEntryImageIntoHeader = injectEntryImageIntoHeader
        record.publicationDate = publicationDate
        record.readerContentKind = readerContentKind
        record.feedEntryCollectionKey = feedEntryCollectionKey
        record.feedEntryCollectionScheme = feedEntryCollectionScheme
        record.feedEntryCollectionTerm = feedEntryCollectionTerm
        record.feedEntryCollectionTitle = feedEntryCollectionTitle
        record.isReaderModeByDefault = isReaderModeByDefault
        record.isReaderModeAvailable = isReaderModeAvailable
        record.isReaderModeOfferHidden = isReaderModeOfferHidden
        record.displayPublicationDate = displayPublicationDate
        if rssContainsFullContent, let content {
            record.htmlContent = nil
            record.content = content
        }
        record.voiceAudioURL = audioURLs.first
        record.voiceAudioURLs.removeAll()
        record.voiceAudioURLs.append(objectsIn: audioURLs)
        if isNew && isFeedEntry {
            applyFeedBody(content, containsFullContent: feedContainsFullContent, to: record)
            if let meaningfulContentMinLength { record.meaningfulContentMinLength = meaningfulContentMinLength }
            if let feedInjectEntryImageIntoHeader { record.injectEntryImageIntoHeader = feedInjectEntryImageIntoHeader }
            if let feedDisplayPublicationDate { record.displayPublicationDate = feedDisplayPublicationDate }
            record.redditTranslationsUrl = redditTranslationsUrl
            record.redditTranslationsTitle = redditTranslationsTitle
            // Feed configureBookmark used the content subtitle role even when
            // no subtitle URL existed; preserve that import default.
            record.audioSubtitlesRoleRawValue = audioSubtitlesRoleRawValue ?? AudioSubtitlesRole.content.rawValue
            record.rssURLs.removeAll()
            record.rssURLs.append(objectsIn: rssURLs)
            record.rssTitles.removeAll()
            record.rssTitles.append(objectsIn: rssTitles)
            record.isRSSAvailable = !rssURLs.isEmpty
        }
    }
}

public func makeReaderContentCompoundKey(url: URL?, html: String?) -> String? {
    ReaderShareUtilities.makeCompoundKey(url: url, html: html)
}

/// For historical migrations and exact-evidence compatibility lookups only.
public func legacyReaderContentCompoundKey(url: URL?, html: String?) -> String? {
    if let url, !url.canUseHTMLForReaderContentKey || html == nil {
        return ReaderPersistentIdentity.legacy(url.absoluteString)
    }
    return html.map(ReaderPersistentIdentity.legacy)
}

/// Settle the admitted mutation while its captured Session boundary is held.
/// Permission callbacks and Session reads must finish before entering this helper.
enum ReaderContentAccountCommit {
    @RealmBackgroundActor
    static func commit(
        in realm: Realm,
        account: (access: AccountSessionAccess, snapshot: AccountSessionSnapshot),
        validateCommit: () throws -> Void = {}
    ) throws {
        guard account.snapshot.identity != .transitioning else { throw CancellationError() }
        var didCommit = false
        do {
            _ = try account.access.publish(ifCurrent: account.snapshot) {
                guard !didCommit else { return }
                try Task.checkCancellation()
                // Internal row/storage checks only; arbitrary admission stays outside this lock.
                try validateCommit()
                try realm.commitWrite()
                didCommit = true
            }
        } catch {
            if !didCommit { throw error }
        }
        guard didCommit else { throw CancellationError() }
    }
}
