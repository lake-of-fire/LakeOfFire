import CryptoKit
import Foundation
import LakeOfFireCore
import RealmSwift
import SwiftSoup
import BigSyncKit
import FeedKit
import RealmSwiftGaps

public class FeedCategory: Object, UnownedSyncableObject, ObjectKeyIdentifiable, Codable, ChangeMetadataRecordable {
    public var needsSyncToAppServer: Bool {
        return false
    }
    
    @Persisted(primaryKey: true) public var id = UUID()
    
    @Persisted public var opmlOwnerName: String?
    @Persisted public var opmlURL: URL?
    
    @Persisted public var title: String
    @Persisted public var backgroundImageUrl: URL
    @Persisted public var isArchived = false
    
    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var isDeleted = false
    //    @Persisted(originProperty: "category") public var feeds: LinkingObjects<Feed>
    
    public enum CodingKeys: String, CodingKey, CaseIterable {
        case id
        case title
        case backgroundImageUrl
        case createdAt
        case modifiedAt
        case isDeleted
    }
    
    public var isUserEditable: Bool {
        return opmlURL == nil
    }
    
    public func getFeeds() -> [Feed]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        return realm.objects(Feed.self).where { $0.categoryID == id && $0.directoryID == nil && !$0.isDeleted }
            .map { $0 }
            .sorted(by: feedCollectionChildSort)
    }

    public func getCollectionChildren() -> [FeedCollectionChild]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        let directories = Array(realm.objects(FeedDirectory.self).where { $0.categoryID == id && $0.parentDirectoryID == nil && !$0.isDeleted })
            .map(FeedCollectionChild.directory)
        let feeds = Array(realm.objects(Feed.self).where { $0.categoryID == id && $0.directoryID == nil && !$0.isDeleted })
            .map(FeedCollectionChild.feed)
        return (directories + feeds).sorted(by: feedCollectionChildSort)
    }

    public func getDirectories() -> [FeedDirectory]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        return realm.objects(FeedDirectory.self).where { $0.categoryID == id && $0.parentDirectoryID == nil && !$0.isDeleted }
            .map { $0 }
            .sorted(by: feedCollectionChildSort)
    }
    
    public func isEmpty() -> Bool {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return true
        }
        return realm.objects(Feed.self).where { $0.categoryID == id && !$0.isDeleted }.first == nil
            && realm.objects(FeedDirectory.self).where { $0.categoryID == id && !$0.isDeleted }.first == nil
    }
}

public enum FeedCollectionChild {
    case directory(FeedDirectory)
    case feed(Feed)

    public var id: UUID {
        switch self {
        case .directory(let directory):
            return directory.id
        case .feed(let feed):
            return feed.id
        }
    }

    public var ordinal: Int? {
        switch self {
        case .directory(let directory):
            return directory.ordinal
        case .feed(let feed):
            return feed.ordinal
        }
    }

    public var title: String {
        switch self {
        case .directory(let directory):
            return directory.title
        case .feed(let feed):
            return feed.title
        }
    }

    fileprivate var typeSortRank: Int {
        switch self {
        case .directory:
            return 0
        case .feed:
            return 1
        }
    }
}

private protocol FeedCollectionSortable {
    var id: UUID { get }
    var ordinal: Int? { get }
    var title: String { get }
    var typeSortRank: Int { get }
}

extension FeedDirectory: FeedCollectionSortable {
    fileprivate var typeSortRank: Int { 0 }
}

extension Feed: FeedCollectionSortable {
    fileprivate var typeSortRank: Int { 1 }
}

extension FeedCollectionChild: FeedCollectionSortable {}

private func feedCollectionChildSort<LHS: FeedCollectionSortable, RHS: FeedCollectionSortable>(_ lhs: LHS, _ rhs: RHS) -> Bool {
    let titleComparison = lhs.title.localizedStandardCompare(rhs.title)
    if titleComparison != .orderedSame {
        return titleComparison == .orderedAscending
    }
    if lhs.typeSortRank != rhs.typeSortRank {
        return lhs.typeSortRank < rhs.typeSortRank
    }
    return lhs.id.uuidString < rhs.id.uuidString
}

public class FeedDirectory: Object, UnownedSyncableObject, ObjectKeyIdentifiable, ChangeMetadataRecordable {
    public var needsSyncToAppServer: Bool {
        return false
    }

    @Persisted(primaryKey: true) public var id = UUID()

    @Persisted public var opmlOwnerName: String?
    @Persisted public var opmlURL: URL?

    @Persisted(indexed: true) public var categoryID: UUID?
    @Persisted(indexed: true) public var parentDirectoryID: UUID?
    @Persisted public var title = ""
    @Persisted public var markdownDescription: String?
    @Persisted public var iconUrl: URL?
    @Persisted public var backgroundImageUrl: URL?
    @Persisted public var ordinal: Int?
    @Persisted public var isArchived = false

    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var isDeleted = false

    public var isUserEditable: Bool {
        guard let realm else {
            return false
        }
        guard let categoryID,
              let category = realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID),
              !category.isDeleted else { return false }
        return category.opmlURL == nil
    }

    public func getFeeds() -> [Feed]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        return realm.objects(Feed.self).where { $0.directoryID == id && !$0.isDeleted }
            .map { $0 }
            .sorted(by: feedCollectionChildSort)
    }

    public func getDirectories() -> [FeedDirectory]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        return realm.objects(FeedDirectory.self).where { $0.parentDirectoryID == id && !$0.isDeleted }
            .map { $0 }
            .sorted(by: feedCollectionChildSort)
    }

    public func getCollectionChildren() -> [FeedCollectionChild]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        let directories = Array(realm.objects(FeedDirectory.self).where { $0.parentDirectoryID == id && !$0.isDeleted })
            .map(FeedCollectionChild.directory)
        let feeds = Array(realm.objects(Feed.self).where { $0.directoryID == id && !$0.isDeleted })
            .map(FeedCollectionChild.feed)
        return (directories + feeds).sorted(by: feedCollectionChildSort)
    }
}

public class FeedEntryCollection: Object, ObjectKeyIdentifiable, ChangeMetadataRecordable {
    @Persisted(primaryKey: true) public var compoundKey = ""
    @Persisted(indexed: true) public var feedID: UUID?
    @Persisted public var scheme = ""
    @Persisted public var term = ""
    @Persisted public var title = ""
    @Persisted public var summary: String?
    @Persisted public var imageUrl: URL?
    @Persisted public var url: URL?
    @Persisted public var publicationDate: Date?
    @Persisted public var order: Int?

    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var isDeleted = false

    public static func makePrimaryKey(feedID: UUID, scheme: String, term: String) -> String {
        [feedID.uuidString, scheme, term].joined(separator: "|")
    }

    public func updateCompoundKey() {
        guard let feedID else { return }
        compoundKey = Self.makePrimaryKey(feedID: feedID, scheme: scheme, term: term)
    }
}

public class Feed: Object, UnownedSyncableObject, ObjectKeyIdentifiable, Codable, ChangeMetadataRecordable {
    public var needsSyncToAppServer: Bool {
        return false
    }
    
    @Persisted(primaryKey: true) public var id = UUID()
    @Persisted public var title: String
    @Persisted public var categoryID: UUID?
    @Persisted public var directoryID: UUID?
    @Persisted public var ordinal: Int?
    @Persisted public var markdownDescription: String?
    @Persisted public var rssUrl: URL
    @Persisted public var iconUrl: URL
    
    @Persisted public var isReaderModeByDefault = true
    @Persisted public var rssContainsFullContent = false
    @Persisted public var injectEntryImageIntoHeader = false
    @Persisted public var displayPublicationDate = true
    @Persisted public var meaningfulContentMinLength = 0
    @Persisted public var extractImageFromContent = true
    @Persisted public var deleteOrphans = false
    @Persisted public var entryContentKindRawValue = ReaderContentKind.readerContent.rawValue
    
    //    @Persisted(originProperty: "feed") public var entries: LinkingObjects<FeedEntry>
    @Persisted public var isArchived = false
    
    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var lastViewedAt: Date?
    @Persisted public var lastSeenFeedEntriesAt: Date?
    @Persisted public var lastRefreshedEntriesAt: Date?
    /// URL of this device's settled refresh; legacy metadata has no provenance.
    @Persisted public var lastFetchedRSSURL: URL?
    @Persisted public var lastFetchedETag: String?
    @Persisted public var lastFetchedModifiedAt: Date?
    @Persisted public var showsUnseenBadge = true
    @Persisted public var isFollowed = false
    @Persisted public var followingOrdinal: Int?
    @Persisted public var isDeleted = false
    
    public enum CodingKeys: String, CodingKey, CaseIterable {
        case id
        case title
        case directoryID
        case ordinal
        case markdownDescription
        case rssUrl
        case iconUrl
        case isReaderModeByDefault
        case rssContainsFullContent
        case injectEntryImageIntoHeader
        case displayPublicationDate
        case meaningfulContentMinLength
        case extractImageFromContent
        case deleteOrphans
        case entryContentKindRawValue
        case isFollowed
        case followingOrdinal
        case modifiedAt
        case isArchived
    }
    
    public func isUserEditable() -> Bool {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return false
        }
        guard let categoryID,
              let category = realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID),
              !category.isDeleted else { return false }
        return category.opmlURL == nil
    }
    
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(directoryID, forKey: .directoryID)
        try container.encode(ordinal, forKey: .ordinal)
        try container.encode(markdownDescription, forKey: .markdownDescription)
        try container.encode(rssUrl, forKey: .rssUrl)
        try container.encode(iconUrl, forKey: .iconUrl)
        try container.encode(rssContainsFullContent, forKey: .rssContainsFullContent)
        try container.encode(extractImageFromContent, forKey: .extractImageFromContent)
        try container.encode(isReaderModeByDefault, forKey: .isReaderModeByDefault)
        try container.encode(injectEntryImageIntoHeader, forKey: .injectEntryImageIntoHeader)
        try container.encode(displayPublicationDate, forKey: .displayPublicationDate)
        try container.encode(meaningfulContentMinLength, forKey: .meaningfulContentMinLength)
        try container.encode(deleteOrphans, forKey: .deleteOrphans)
        try container.encode(entryContentKindRawValue, forKey: .entryContentKindRawValue)
        try container.encode(isFollowed, forKey: .isFollowed)
        try container.encode(followingOrdinal, forKey: .followingOrdinal)
        try container.encode(modifiedAt, forKey: .modifiedAt)
    }
    
    public override init() {
        super.init()
    }
    
    required public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.title = try container.decode(String.self, forKey: .title)
        self.directoryID = try container.decodeIfPresent(UUID.self, forKey: .directoryID)
        self.ordinal = try container.decodeIfPresent(Int.self, forKey: .ordinal)
        self.markdownDescription = try container.decodeIfPresent(String.self, forKey: .markdownDescription)
        self.rssUrl = try container.decode(URL.self, forKey: .rssUrl)
        if let iconURL = try container.decodeIfPresent(URL.self, forKey: .iconUrl) {
            self.iconUrl = iconURL
        }
        self.rssContainsFullContent = try container.decodeIfPresent(Bool.self, forKey: .rssContainsFullContent) ?? false
        self.extractImageFromContent = try container.decodeIfPresent(Bool.self, forKey: .extractImageFromContent) ?? true
        self.isReaderModeByDefault = try container.decode(Bool.self, forKey: .isReaderModeByDefault)
        self.injectEntryImageIntoHeader = try container.decode(Bool.self, forKey: .injectEntryImageIntoHeader)
        self.displayPublicationDate = try container.decode(Bool.self, forKey: .displayPublicationDate)
        self.meaningfulContentMinLength = try container.decode(Int.self, forKey: .meaningfulContentMinLength)
        self.deleteOrphans = try container.decode(Bool.self, forKey: .deleteOrphans)
        self.entryContentKindRawValue = try container.decodeIfPresent(String.self, forKey: .entryContentKindRawValue) ?? ReaderContentKind.readerContent.rawValue
        self.isFollowed = try container.decodeIfPresent(Bool.self, forKey: .isFollowed) ?? false
        self.followingOrdinal = try container.decodeIfPresent(Int.self, forKey: .followingOrdinal)
    }
    
    public func getCategory() -> FeedCategory? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        guard let categoryID else { return nil }
        return realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID)
    }
    
    public func getEntries() -> [FeedEntry]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        return realm.objects(FeedEntry.self).where { $0.feedID == id && !$0.isDeleted }
            .sorted(by: \.publicationDate)
            .map { $0 }
    }

    public func getCollections() -> [FeedEntryCollection]? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        return realm.objects(FeedEntryCollection.self)
            .where { $0.feedID == id && !$0.isDeleted }
            .sorted { lhs, rhs in
                switch (lhs.order, rhs.order) {
                case let (l?, r?) where l != r:
                    return l > r
                case (nil, _?):
                    return false
                case (_?, nil):
                    return true
                default:
                    if lhs.publicationDate != rhs.publicationDate {
                        return (lhs.publicationDate ?? .distantPast) > (rhs.publicationDate ?? .distantPast)
                    }
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
            }
    }
}

extension Feed: SyncSkippablePropertiesModel {
    public func skipSyncingProperties() -> Set<String>? {
        [
            "lastViewedAt",
            "lastSeenFeedEntriesAt",
            "lastRefreshedEntriesAt",
            "lastFetchedRSSURL",
            "lastFetchedETag",
            "lastFetchedModifiedAt",
        ]
    }
}

public extension Feed {
    var entryContentKind: ReaderContentKind {
        get { ReaderContentKind(rawValue: entryContentKindRawValue) ?? .readerContent }
        set { entryContentKindRawValue = newValue.rawValue }
    }

    // Older catalogs and persisted onboarding selections use the original URLs.
    // Only alias these exact subscriptions, leaving custom feeds untouched.
    fileprivate static func currentFeedAddress(_ address: String) -> String {
        switch address {
        case "http://feeds.cnn.co.jp/rss/cnn/cnn.rdf": return "https://feeds.cnn.co.jp/rss/cnn/cnn.rdf"
        case "http://nippon.com/ja/feed/": return "https://www.nippon.com/list/feed/rss_ja"
        case "http://feeds.rocketnews24.com/rocketnews24": return "https://rocketnews24.com/feed/"
        case "https://casabrutus.com/feed/": return "https://casabrutus.com/feed"
        case "http://feeds.gizmodo.jp/rss/gizmodo/index.xml": return "https://www.gizmodo.jp/feed/index.xml"
        default: return address
        }
    }

    public static func canonicalFollowingFeedURLKey(for url: URL) -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }

        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        components.fragment = nil
        if components.port == 80, components.scheme == "http" {
            components.port = nil
        } else if components.port == 443, components.scheme == "https" {
            components.port = nil
        }

        return currentFeedAddress(components.url?.absoluteString ?? url.absoluteString)
    }

    public var canonicalFollowingFeedURLKey: String {
        Self.canonicalFollowingFeedURLKey(for: rssUrl)
    }

    public static func activeFeedGroupIDs(
        canonicalFeedURLKey: String,
        in realm: Realm,
        fallback feedID: UUID? = nil
    ) -> [UUID] {
        let feedIDs = realm.objects(Feed.self)
            .where { !$0.isDeleted && !$0.isArchived }
            .filter { $0.canonicalFollowingFeedURLKey == canonicalFeedURLKey }
            .map(\.id)
        if feedIDs.isEmpty, let feedID {
            return [feedID]
        }
        return Array(feedIDs)
    }

    public func activeFeedGroupIDs(in realm: Realm) -> [UUID] {
        Self.activeFeedGroupIDs(
            canonicalFeedURLKey: canonicalFollowingFeedURLKey,
            in: realm,
            fallback: id
        )
    }

    public static func uniqueFollowingFeedRepresentatives(from feeds: [Feed]) -> [Feed] {
        var representativesByURL = [String: Feed]()
        representativesByURL.reserveCapacity(feeds.count)

        for feed in feeds where !feed.isDeleted && !feed.isArchived {
            let key = feed.canonicalFollowingFeedURLKey
            guard let current = representativesByURL[key] else {
                representativesByURL[key] = feed
                continue
            }

            if shouldPreferFollowingFeedRepresentative(feed, over: current) {
                representativesByURL[key] = feed
            }
        }

        return representativesByURL.values
            .map { feed in
                FollowingFeedRepresentativeSortValue(
                    feed: feed,
                    followingOrdinal: feed.followingOrdinal,
                    title: feed.title
                )
            }
            .sorted { lhs, rhs in
                switch (lhs.followingOrdinal, rhs.followingOrdinal) {
                case let (left?, right?) where left != right:
                    return left < right
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                default:
                    return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
                }
            }
            .map(\.feed)
    }

    private struct FollowingFeedRepresentativeSortValue {
        var feed: Feed
        var followingOrdinal: Int?
        var title: String
    }

    public static func isFollowingFeedGroup(containing feed: Feed, in feeds: [Feed]) -> Bool {
        let key = feed.canonicalFollowingFeedURLKey
        return feeds.contains {
            !$0.isDeleted &&
            !$0.isArchived &&
            $0.canonicalFollowingFeedURLKey == key &&
            $0.isFollowed
        }
    }

    public static func setFollowingStatusForFeedGroup(
        containing feed: Feed,
        isFollowed: Bool,
        in realm: Realm,
        now: Date = Date()
    ) throws {
        try setFollowingStatusForFeedGroup(
            canonicalFeedURLKey: feed.canonicalFollowingFeedURLKey,
            isFollowed: isFollowed,
            in: realm,
            now: now
        )
    }

    /// Returns true only when the group transitions from unfollowed to followed.
    @discardableResult
    public static func setFollowingStatusForFeedGroup(
        canonicalFeedURLKey: String,
        isFollowed: Bool,
        in realm: Realm,
        now: Date = Date()
    ) throws -> Bool {
        let feeds = Array(realm.objects(Feed.self)
            .where { !$0.isDeleted }
        )
        let plan = FeedFollowingStatusUpdatePlanBuilder.makePlan(
            allFeeds: feeds.map { feed in
                FeedFollowingStatusFeedSnapshot(
                    id: feed.id,
                    canonicalFeedURLKey: feed.canonicalFollowingFeedURLKey,
                    followingOrdinal: feed.followingOrdinal
                )
            },
            canonicalFeedURLKey: canonicalFeedURLKey,
            isFollowed: isFollowed
        )
        let feedIDs = Set(plan.feedIDs)
        var hasActiveFeed = false
        var wasFollowing = false

        for feed in feeds where feedIDs.contains(feed.id) {
            if !feed.isArchived {
                hasActiveFeed = true
                wasFollowing = wasFollowing || feed.isFollowed
            }
            let followingOrdinal =
                plan.followingOrdinal ?? feed.followingOrdinal
            guard feed.isFollowed != plan.isFollowed
                    || feed.followingOrdinal != followingOrdinal else {
                continue
            }
            feed.isFollowed = plan.isFollowed
            if let ordinal = plan.followingOrdinal {
                feed.followingOrdinal = ordinal
            }
            try feed.refreshChangeMetadataThrowing(
                explicitlyModified: true,
                at: now
            )
        }
        return plan.isFollowed && hasActiveFeed && !wasFollowing
    }

    public static func setShowsUnseenBadge(
        _ showsUnseenBadge: Bool,
        forCategoryID categoryID: UUID,
        in realm: Realm,
        now: Date = Date()
    ) throws {
        let visibleFeeds = realm.objects(Feed.self)
            .where {
                $0.categoryID == categoryID
                    && !$0.isDeleted
                    && !$0.isArchived
                    && $0.showsUnseenBadge != showsUnseenBadge
            }
        for feed in visibleFeeds {
            feed.showsUnseenBadge = showsUnseenBadge
            try feed.refreshChangeMetadataThrowing(
                explicitlyModified: true,
                at: now
            )
        }
    }

    public static func setShowsUnseenBadge(
        _ showsUnseenBadge: Bool,
        forCanonicalFeedURLKey canonicalFeedURLKey: String,
        fallbackFeedID: UUID? = nil,
        in realm: Realm,
        now: Date = Date()
    ) throws {
        let matchingFeeds = realm.objects(Feed.self)
            .where { !$0.isDeleted }
            .filter {
                $0.canonicalFollowingFeedURLKey == canonicalFeedURLKey
                    || (fallbackFeedID != nil && $0.id == fallbackFeedID)
            }
        for feed in matchingFeeds where feed.showsUnseenBadge != showsUnseenBadge {
            feed.showsUnseenBadge = showsUnseenBadge
            try feed.refreshChangeMetadataThrowing(
                explicitlyModified: true,
                at: now
            )
        }
    }

    public func effectiveSeenDate(for entry: FeedEntry, latestHistoryLastVisitedAt: Date?) -> Date? {
        let baseline = [lastViewedAt, lastSeenFeedEntriesAt].compactMap { $0 }.max()
        guard let baseline else { return latestHistoryLastVisitedAt }
        guard let latestHistoryLastVisitedAt else { return baseline }
        return max(baseline, latestHistoryLastVisitedAt)
    }

    public func isEntryUnseen(_ entry: FeedEntry, latestHistoryLastVisitedAt: Date?) -> Bool {
        guard showsUnseenBadge else { return false }
        if let effectiveSeenDate = effectiveSeenDate(for: entry, latestHistoryLastVisitedAt: latestHistoryLastVisitedAt) {
            return entry.createdAt > effectiveSeenDate
        }
        return latestHistoryLastVisitedAt == nil
    }

    public static func followingEntries(
        from feeds: [Feed],
        historyRealm: Realm? = nil,
        limit: Int? = nil
    ) -> [FeedEntry] {
        let groupedFeeds = Dictionary(grouping: feeds.filter { !$0.isDeleted && !$0.isArchived && $0.entryContentKind != .contentListing }) {
            $0.canonicalFollowingFeedURLKey
        }

        let orderedFeedGroups = groupedFeeds.values.sorted { lhs, rhs in
            let left = representativeOrdinal(in: Array(lhs))
            let right = representativeOrdinal(in: Array(rhs))
            switch (left, right) {
            case let (left?, right?) where left != right:
                return left < right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                let leftTitle = lhs.map(\.title).min { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending } ?? ""
                let rightTitle = rhs.map(\.title).min { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending } ?? ""
                return leftTitle.localizedCaseInsensitiveCompare(rightTitle) == .orderedAscending
            }
        }

        let entriesByFeed = orderedFeedGroups.compactMap { feedGroup -> [FeedEntry]? in
            guard feedGroup.contains(where: \.isFollowed) else { return nil }
            let entries = followingEntries(in: Array(feedGroup), historyRealm: historyRealm, limit: limit)
            return entries.isEmpty ? nil : entries
        }

        var result: [FeedEntry] = []
        var roundIndex = 0
        while true {
            let round = entriesByFeed.compactMap { entries in
                entries.indices.contains(roundIndex) ? entries[roundIndex] : nil
            }
            guard !round.isEmpty else { break }
            for entry in round.sorted(by: { followingEntryRecencySort(lhs: $0, rhs: $1) }) {
                result.append(entry)
                if let limit, result.count >= limit {
                    return result
                }
            }
            roundIndex += 1
        }
        return result
    }

    public static func followingEntryRecencySort(lhs: FeedEntry, rhs: FeedEntry) -> Bool {
        switch (lhs.publicationDate, rhs.publicationDate) {
        case let (left?, right?):
            if left != right { return left > right }
            return lhs.createdAt > rhs.createdAt
        case (nil, nil):
            return lhs.createdAt > rhs.createdAt
        case (nil, _?):
            return false
        case (_?, nil):
            return true
        }
    }

    private static func representativeOrdinal(in feedGroup: [Feed]) -> Int? {
        feedGroup.compactMap(\.followingOrdinal).min()
    }

    private static func shouldPreferFollowingFeedRepresentative(_ candidate: Feed, over current: Feed) -> Bool {
        switch (candidate.followingOrdinal, current.followingOrdinal) {
        case let (left?, right?) where left != right:
            return left < right
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        default:
            break
        }

        if candidate.isFollowed != current.isFollowed {
            return candidate.isFollowed
        }

        let titleComparison = candidate.title.localizedCaseInsensitiveCompare(current.title)
        if titleComparison != .orderedSame {
            return titleComparison == .orderedAscending
        }

        return candidate.modifiedAt > current.modifiedAt
    }

    /// Merge equivalent feed caches using the same article identity as Following.
    /// Choose the newest representative, with a stable identity for equal dates.
    public static func deduplicatedEntries(_ entries: [FeedEntry]) -> [FeedEntry] {
        var seen = Set<String>()
        return entries.sorted { lhs, rhs in
            if followingEntryRecencySort(lhs: lhs, rhs: rhs) { return true }
            if followingEntryRecencySort(lhs: rhs, rhs: lhs) { return false }
            return lhs.compoundKey < rhs.compoundKey
        }.filter { seen.insert(canonicalFollowingEntryURLKey(for: $0.url)).inserted }
    }

    public static func canonicalFollowingEntryURLKey(for url: URL) -> String {
        canonicalFollowingFeedURLKey(for: url)
    }

    public static func openedFollowingEntryURLKeys(for candidateEntryURLs: [URL], in historyRealm: Realm?) -> Set<String> {
        guard let historyRealm else { return [] }

        var candidateURLStrings = Set<String>()
        candidateURLStrings.reserveCapacity(candidateEntryURLs.count * 3)
        for url in candidateEntryURLs {
            candidateURLStrings.formUnion(
                HistoryRecord.historyIdentityURLStrings(for: url)
            )
            candidateURLStrings.insert(canonicalFollowingEntryURLKey(for: url))
        }
        guard !candidateURLStrings.isEmpty else { return [] }

        return Set(
            historyRealm.objects(HistoryRecord.self)
                .where { !$0.isDeleted }
                .filter(NSPredicate(format: "url IN %@", Array(candidateURLStrings)))
                .map {
                    canonicalFollowingEntryURLKey(
                        for: HistoryRecord.canonicalHistoryURL(for: $0.url)
                    )
                }
        )
    }

    private static func followingEntries(in feedGroup: [Feed], historyRealm: Realm?, limit: Int?) -> [FeedEntry] {
        var entries: [FeedEntry] = []
        var seenEntryKeys = Set<String>()
        entries.reserveCapacity(limit ?? 0)

        if let realm = feedGroup.first?.realm {
            let feedIDs = feedGroup.map(\.id)
            let baseEntries = realm.objects(FeedEntry.self)
                .where { !$0.isDeleted && $0.feedID.in(feedIDs) }

            let datedEntries = baseEntries
                .filter("publicationDate != nil")
                .sorted(by: [
                    SortDescriptor(keyPath: "publicationDate", ascending: false),
                    SortDescriptor(keyPath: "createdAt", ascending: false)
                ])
            if appendFollowingEntries(
                datedEntries,
                historyRealm: historyRealm,
                seenEntryKeys: &seenEntryKeys,
                entries: &entries,
                limit: limit
            ) {
                return entries
            }

            let undatedEntries = baseEntries
                .filter("publicationDate == nil")
                .sorted(by: [SortDescriptor(keyPath: "createdAt", ascending: false)])
            if appendFollowingEntries(
                undatedEntries,
                historyRealm: historyRealm,
                seenEntryKeys: &seenEntryKeys,
                entries: &entries,
                limit: limit
            ) {
                return entries
            }

            return entries
        }

        let sortedEntries = feedGroup.flatMap { $0.getEntries() ?? [] }
            .sorted(by: { followingEntryRecencySort(lhs: $0, rhs: $1) })
        if appendFollowingEntries(
            sortedEntries,
            historyRealm: historyRealm,
            seenEntryKeys: &seenEntryKeys,
            entries: &entries,
            limit: limit
        ) {
            return entries
        }
        return entries
    }

    private static func appendFollowingEntries<Candidates: Sequence>(
        _ candidates: Candidates,
        historyRealm: Realm?,
        seenEntryKeys: inout Set<String>,
        entries: inout [FeedEntry],
        limit: Int?
    ) -> Bool where Candidates.Element == FeedEntry {
        let batchSize = 128
        var batch: [FeedEntry] = []
        batch.reserveCapacity(batchSize)

        func appendBatch() -> Bool {
            let openedEntryURLKeys = openedFollowingEntryURLKeys(
                for: batch.map(\.url),
                in: historyRealm
            )
            for entry in batch {
                if appendFollowingEntry(
                    entry,
                    openedEntryURLKeys: openedEntryURLKeys,
                    seenEntryKeys: &seenEntryKeys,
                    entries: &entries,
                    limit: limit
                ) {
                    return true
                }
            }
            batch.removeAll(keepingCapacity: true)
            return false
        }

        for entry in candidates {
            batch.append(entry)
            if batch.count >= batchSize, appendBatch() {
                return true
            }
        }

        return !batch.isEmpty && appendBatch()
    }

    private static func appendFollowingEntry(
        _ entry: FeedEntry,
        openedEntryURLKeys: Set<String>,
        seenEntryKeys: inout Set<String>,
        entries: inout [FeedEntry],
        limit: Int?
    ) -> Bool {
        let entryKey = canonicalFollowingEntryURLKey(for: entry.url)
        guard seenEntryKeys.insert(entryKey).inserted else { return false }
        if openedEntryURLKeys.contains(entryKey) {
            return false
        }
        entries.append(entry)
        return limit.map { entries.count >= $0 } ?? false
    }

    private static func isEntryUnseen(latestHistoryLastVisitedAt: Date?) -> Bool {
        return latestHistoryLastVisitedAt == nil
    }
}

@globalActor
fileprivate actor FeedEntryActor {
    static let shared = FeedEntryActor()
}

public class FeedEntry: Object, ObjectKeyIdentifiable, ReaderContentProtocol, ChangeMetadataRecordable {
    @Persisted(primaryKey: true) public var compoundKey = ""
    /// Keep the legacy stored column without changing the current presentation API.
    @Persisted public var retainedLegacyReaderModeOfferHidden = false

    public override class func propertiesMapping() -> [String: String] {
        ["retainedLegacyReaderModeOfferHidden": "isReaderModeOfferHidden"]
    }

    public var keyPrefix: String? {
        return feedID?.uuidString
    }
    
    @Persisted(indexed: true) public var feedID: UUID?
    
    @Persisted(indexed: true) public var url: URL
    @Persisted public var title = ""
    @Persisted public var isTitlePrefixOfContent = false
    @Persisted public var author = ""
    @Persisted public var imageUrl: URL?
    @Persisted public var sourceIconURL: URL?
    @Persisted(indexed: true) public var publicationDate: Date?
    @Persisted public var readerContentKindRawValue = ReaderContentKind.readerContent.rawValue
    @Persisted public var feedEntryCollectionKey: String?
    @Persisted public var feedEntryCollectionScheme: String?
    @Persisted public var feedEntryCollectionTerm: String?
    @Persisted public var feedEntryCollectionTitle: String?
    @Persisted public var isPhysicalMedia = false
    
    //    @Persisted public var isFromClipboard = false
    @Persisted public var content: Data?
    //    @Persisted public var readerModeAvailabilityOverride: Bool? = nil
    
    public var isFromClipboard = false
    
    public var isReaderModeAvailable: Bool {
        get { return isReaderModeByDefault }
        set { }
    }
    public var isReaderModeOfferHidden: Bool {
        get { false }
        set { }
    }
    
    // Feed entry metadata.
    public var rssURLs: List<URL> {
        get {
            let list = RealmSwift.List<URL>()
            if let url = getFeed()?.rssUrl {
                list.append(url)
            }
            return list
        }
    }
    public var rssTitles: List<String> {
        get {
            let list = RealmSwift.List<String>()
            if let title = getFeed()?.title {
                list.append(title)
            }
            return list
        }
    }
    public var isRSSAvailable: Bool {
        get { !rssURLs.isEmpty }
        set { }
    }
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
    public var isReaderModeByDefault: Bool {
        //        get { readerModeAvailabilityOverride ?? feed?.isReaderModeByDefault ?? true }
        get { getFeed()?.isReaderModeByDefault ?? true }
        set { }
    }
    public var rssContainsFullContent: Bool {
        get { getFeed()?.rssContainsFullContent ?? false }
        set { getFeed()?.rssContainsFullContent = newValue }
    }
    public var meaningfulContentMinLength: Int {
        get { getFeed()?.meaningfulContentMinLength ?? 0 }
        set { getFeed()?.meaningfulContentMinLength = newValue }
    }
    public var injectEntryImageIntoHeader: Bool {
        get { getFeed()?.injectEntryImageIntoHeader ?? false }
        set { getFeed()?.injectEntryImageIntoHeader = newValue }
    }
    public var displayPublicationDate: Bool {
        get { getFeed()?.displayPublicationDate ?? true }
        set { getFeed()?.displayPublicationDate = newValue }
    }
    public var extractImageFromContent: Bool {
        get { getFeed()?.extractImageFromContent ?? false }
        set { getFeed()?.extractImageFromContent = newValue }
    }
    
#warning("TODO: Use createdAt to trim FeedEntry items after N days, N entries etc. or low disk notif")
    @Persisted public var explicitlyModifiedAt: Date?
    @Persisted public var createdAt = Date()
    @Persisted public var modifiedAt = Date()
    @Persisted public var isDeleted = false
    
    public var locationBarTitle: String? {
        url.normalizedHost() ?? url.absoluteString
    }

    public var displayAbsolutePublicationDate: Bool {
        return false
    }
    
    public func getFeed() -> Feed? {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return nil
        }
        guard let feedID else { return nil }
        return realm.object(ofType: Feed.self, forPrimaryKey: feedID)
    }

    /// Stored relative values do not retain the base they were authored against.
    public var storedImageURLToDisplay: URL? {
        Self.usableImageURL(imageUrl)
    }
    
    /// Copy the display image without starting a separate feed-cache write.
    @RealmBackgroundActor
    func importImageURLWithoutCaching() -> URL? {
        if let image = storedImageURLToDisplay { return image }
        guard extractImageFromContent, let html else { return nil }
        return Self.imageURLExtractedFromContent(htmlContent: html, articleURL: url)
    }

    @MainActor
    public func imageURLToDisplay() async throws -> URL? {
        try Task.checkCancellation()
        guard !isInvalidated, !isDeleted else { throw CancellationError() }
        if let image = storedImageURLToDisplay { return image }
        guard let reference = ReaderContentLoader.ContentReference(content: self) else { return nil }
        let configuration = reference.realmConfiguration
        let storage = reference.storageAdmission
        let key = reference.contentKey
        let rowID = feedRefreshRowKey(self)
        let sourceURL = url
        let validateStorage: @Sendable () throws -> Void = {
            guard storage.matchesCurrentStorageIdentity({
                RealmBackgroundActor.shared.realmCacheKey(for: configuration)
            }) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
        }
        let requireRow: @Sendable (Realm) throws -> FeedEntry = { realm in
            guard let entry = realm.object(ofType: FeedEntry.self, forPrimaryKey: key),
                  !entry.isInvalidated, !entry.isDeleted, feedRefreshRowKey(entry) == rowID,
                  entry.url.absoluteString.utf8.elementsEqual(sourceURL.absoluteString.utf8) else {
                throw CancellationError()
            }
            return entry
        }
        let result = try await { @FeedEntryActor () -> URL? in
            try await RealmBackgroundActor.shared.prepareStorage(
                for: configuration, storageAdmission: storage
            )
            try Task.checkCancellation()
            try validateStorage()
            let realm = try await RealmWriteExecutionProtection.open(configuration: configuration)
            await realm.asyncRefresh()
            try Task.checkCancellation()
            try validateStorage()
            let entry = try requireRow(realm)
            if let image = entry.storedImageURLToDisplay { return image }
            let previousImage = entry.imageUrl.map { Data($0.absoluteString.utf8) }
            let sourceFeedID = entry.feedID
            let sourceContent = entry.content
            guard entry.extractImageFromContent,
                  let html = Self.contentToHTML(content: sourceContent),
                  let image = Self.imageURLExtractedFromContent(htmlContent: html, articleURL: sourceURL) else { return nil }

            return try await { @RealmBackgroundActor in
                let realm = try await RealmBackgroundActor.shared.cachedRealm(
                    for: configuration, storageAdmission: storage
                )
                return try await realm.asyncWritePreservingOwnership {
                    try Task.checkCancellation()
                    try validateStorage()
                    let entry = try requireRow(realm)
                    // Another writer's usable artwork takes precedence.
                    if let image = entry.storedImageURLToDisplay { return image }
                    guard entry.imageUrl.map({ Data($0.absoluteString.utf8) }) == previousImage,
                          entry.feedID == sourceFeedID, entry.extractImageFromContent,
                          entry.content == sourceContent else {
                        throw CancellationError()
                    }
                    entry.imageUrl = image
                    try entry.refreshChangeMetadataThrowing(explicitlyModified: true)
                    return image
                }
            }()
        }()
        try Task.checkCancellation()
        try validateStorage()
        return result
    }
    
    @RealmBackgroundActor
    public func configureBookmark(_ bookmark: Bookmark) {
        let feed = getFeed()
        
        // Feed options.
        applyFeedBody(content, containsFullContent: feed?.rssContainsFullContent ?? false, to: bookmark)
        bookmark.meaningfulContentMinLength = feed?.meaningfulContentMinLength ?? bookmark.meaningfulContentMinLength
        bookmark.injectEntryImageIntoHeader = feed?.injectEntryImageIntoHeader ?? bookmark.injectEntryImageIntoHeader
        //        bookmark.rawEntryThumbnailContentMode = feed?.contentmode
        bookmark.displayPublicationDate = feed?.displayPublicationDate ?? bookmark.displayPublicationDate
        
        // Feed metadata.
        bookmark.rssURLs.removeAll()
        bookmark.rssTitles.removeAll()
        if let feed = feed {
            bookmark.rssURLs.append(feed.rssUrl)
            bookmark.rssTitles.append(feed.title)
        }
        bookmark.isRSSAvailable = !bookmark.rssURLs.isEmpty
        copyReaderMediaState(
            to: bookmark,
            preservingExistingVoiceAudioURL: false,
            defaultAudioSubtitlesRole: .content
        )
        bookmark.readerContentKind = readerContentKind
        bookmark.feedEntryCollectionKey = feedEntryCollectionKey
        bookmark.feedEntryCollectionScheme = feedEntryCollectionScheme
        bookmark.feedEntryCollectionTerm = feedEntryCollectionTerm
        bookmark.feedEntryCollectionTitle = feedEntryCollectionTitle
        
        bookmark.isReaderModeByDefault = isReaderModeByDefault
    }
}

fileprivate extension FeedEntry {
    static func usableImageURL(_ url: URL?) -> URL? {
        guard let absoluteURL = url?.absoluteURL, let scheme = absoluteURL.scheme?.lowercased() else { return nil }
        if scheme == "http" || scheme == "https" {
            guard absoluteURL.host?.isEmpty == false else { return nil }
        }
        return absoluteURL
    }

    static func imageURLExtractedFromContent(htmlContent: String, articleURL: URL) -> URL? {
        guard let doc = try? SwiftSoup.parse(htmlContent) else { return nil }
        let articleBase = usableImageURL(articleURL)
        do {
            let threshold: Float = 0.3
            var fallback: URL?
            for imageTag in try doc.getElementsByTag("img") {
                let src = try imageTag.attr("src").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !src.isEmpty, !src.contains("doubleclick.net"),
                      let reference = URL(string: src) else { continue }
                let image = reference.scheme == nil
                    ? articleBase.flatMap { URL(string: src, relativeTo: $0) }
                    : reference
                guard let imageURL = usableImageURL(image) else { continue }

                let height = try Float(imageTag.attr("height"))
                let width = try Float(imageTag.attr("width"))
                if (height ?? 1) / (width ?? 1) > threshold { return imageURL }
                if fallback == nil && (height != nil || width != nil) { fallback = imageURL }
            }
            if let fallback { return fallback }

            // Match YouTube links for thumbnails.
            let youtubeThumbnail = try doc.getElementsByTag("iframe").compactMap { iframeTag -> String? in
                if let src = try? iframeTag.attr("src"),
                   src.hasPrefix("https://www.youtube.com"),
                   let components = URLComponents(string: src),
                   let youtubeId = components.percentEncodedPath.split(separator: "/").last {
                    return "https://img.youtube.com/vi/\(youtubeId)/0.jpg"
                }
                return nil
            }.first
            return youtubeThumbnail.flatMap { URL(string: $0) }
        } catch {
            debugPrint("Error extracting image URL from content", error)
        }
        return nil
    }
}

public enum FeedError: Error {
    case downloadFailed
    case parserFailed
    case jsonFeedsUnsupported
}

private func logNiponica(_ message: String) {
#if DEBUG
    ()
#endif
}

private func isNiponicaFeedURL(_ url: URL) -> Bool {
    url.absoluteString.localizedCaseInsensitiveContains("niponica")
}

fileprivate struct FeedFetchMetadata {
    let etag: String?
    let lastModifiedAt: Date?
}

fileprivate enum FeedFetchResult {
    case notModified(metadata: FeedFetchMetadata)
    case fetched(Data, documentURL: URL, metadata: FeedFetchMetadata)
}


fileprivate struct ParsedAtomLink {
    let href: String?
    let resolvedHref: String?
}

/// FeedKit 9 retains href attributes but discards xml:base. Keep resolution in
/// the document's XML scope, before any link relation is consumed by persistence.
fileprivate final class AtomLinkBaseParser: NSObject, XMLParserDelegate {
    private struct Element {
        let name: String
        let baseURL: URL?
    }

    private let documentURL: URL
    private var elements: [Element] = []
    private(set) var entryLinks: [[ParsedAtomLink]] = []
    private(set) var completedFeed = false

    init(documentURL: URL) {
        self.documentURL = documentURL
    }

    private func matchesFeedKit(_ element: Element, named name: String) -> Bool {
        // FeedKit 9 maps raw /feed/entry/link paths with namespace processing off.
        // Match that association exactly, including namespace-less legacy feeds.
        element.name == name
    }

    private static func resolve(_ reference: String, relativeTo baseURL: URL?) -> URL? {
        // An empty reference inherits the base path and query and supplies no fragment.
        if reference.isEmpty {
            guard let baseURL else { return nil }
            guard baseURL.fragment != nil else { return baseURL.absoluteURL }
            var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true)
            components?.fragment = nil
            return components?.url
        }
        let url = URL(string: reference, relativeTo: baseURL)
            ?? reference.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
                .flatMap { URL(string: $0, relativeTo: baseURL) }
        guard let url, url.scheme != nil else { return nil }
        return url.absoluteURL
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributes: [String: String] = [:]
    ) {
        let inheritedBase = elements.isEmpty ? documentURL : elements.last?.baseURL
        let baseURL: URL?
        if let reference = attributes["xml:base"] {
            baseURL = Self.resolve(reference, relativeTo: inheritedBase)
        } else {
            baseURL = inheritedBase
        }
        let element = Element(name: elementName, baseURL: baseURL)
        elements.append(element)
        guard let root = elements.first, matchesFeedKit(root, named: "feed") else { return }

        if elements.count == 2, matchesFeedKit(element, named: "entry") {
            entryLinks.append([])
        } else if elements.count == 3,
                  matchesFeedKit(elements[1], named: "entry"),
                  matchesFeedKit(element, named: "link"),
                  !entryLinks.isEmpty {
            let href = attributes["href"]
            entryLinks[entryLinks.count - 1].append(
                ParsedAtomLink(
                    href: href,
                    resolvedHref: href.flatMap { Self.resolve($0, relativeTo: baseURL)?.absoluteString }
                )
            )
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        if elements.count == 1, let root = elements.first, matchesFeedKit(root, named: "feed") {
            completedFeed = true
            // Match FeedKit's supported trailing-junk behavior after a complete feed.
            parser.abortParsing()
        }
        elements.removeLast()
    }
}

fileprivate func resolveAtomEntryLinks(
    _ entries: [AtomFeedEntry], from data: Data, documentURL: URL
) throws {
    let delegate = AtomLinkBaseParser(documentURL: documentURL)
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = false
    // External entity resolution remains disabled (XMLParser's default).
    parser.delegate = delegate
    _ = parser.parse()
    guard delegate.completedFeed, delegate.entryLinks.count == entries.count else {
        throw FeedError.parserFailed
    }
    // Validate the entire association before changing any FeedKit model. A parser
    // disagreement must never attach one entry's base to a different entry/link.
    for (entry, links) in zip(entries, delegate.entryLinks) {
        let parsedLinks = entry.links ?? []
        guard parsedLinks.count == links.count,
              zip(parsedLinks, links).allSatisfy({ $0.0.attributes?.href == $0.1.href }) else {
            throw FeedError.parserFailed
        }
    }
    for (entry, links) in zip(entries, delegate.entryLinks) {
        for (link, resolved) in zip(entry.links ?? [], links) {
            link.attributes?.href = resolved.resolvedHref
        }
    }
}

struct ParsedFeedEntryCollection {
    let scheme: String
    let term: String
    let title: String
    let summary: String?
    let imageUrl: URL?
    let url: URL?
    let publicationDate: Date?
    let order: Int?

    func compoundKey(feedID: UUID) -> String {
        FeedEntryCollection.makePrimaryKey(feedID: feedID, scheme: scheme, term: term)
    }
}

fileprivate final class ManabiAtomCollectionParser: NSObject, XMLParserDelegate {
    private(set) var collections: [ParsedFeedEntryCollection] = []

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        if let namespaceURI, !namespaceURI.isEmpty {
            let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
            guard localName == "collection", namespaceURI == "https://manabi.io/feed" else {
                return
            }
        } else {
            guard (qName ?? elementName) == "manabi:collection" else {
                return
            }
        }
        guard
            let scheme = attributeDict["scheme"]?.trimmingCharacters(in: .whitespacesAndNewlines),
            !scheme.isEmpty,
            let term = (attributeDict["id"] ?? attributeDict["term"])?.trimmingCharacters(in: .whitespacesAndNewlines),
            !term.isEmpty
        else { return }

        let title = attributeDict["title"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = attributeDict["summary"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let imageUrl = (attributeDict["cover"] ?? attributeDict["image"])
            .flatMap { URL(string: $0) }
        let url = (attributeDict["href"] ?? attributeDict["url"])
            .flatMap { URL(string: $0) }
        let publicationDate = (attributeDict["published"] ?? attributeDict["updated"] ?? attributeDict["date"])
            .flatMap(Self.parseDate)
        let resolvedTitle = title?.isEmpty == false ? title! : term

        collections.append(
            ParsedFeedEntryCollection(
                scheme: scheme,
                term: term,
                title: resolvedTitle,
                summary: summary?.isEmpty == false ? summary : nil,
                imageUrl: imageUrl,
                url: url,
                publicationDate: publicationDate,
                order: attributeDict["order"].flatMap(Int.init)
            )
        )
    }

    private static func parseDate(_ rawValue: String) -> Date? {
        dateTimeWithFractionalSeconds.date(from: rawValue)
            ?? dateTime.date(from: rawValue)
            ?? dateOnly.date(from: rawValue)
    }

    private static let dateTimeWithFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let dateTime: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static let dateOnly: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        return formatter
    }()
}

func parseManabiAtomCollections(from data: Data) -> [ParsedFeedEntryCollection] {
    let parserDelegate = ManabiAtomCollectionParser()
    let parser = XMLParser(data: data)
    parser.shouldProcessNamespaces = true
    parser.delegate = parserDelegate
    let didParse = parser.parse()
    if !didParse && parserDelegate.collections.isEmpty {
        let fallbackDelegate = ManabiAtomCollectionParser()
        let fallbackParser = XMLParser(data: data)
        fallbackParser.shouldProcessNamespaces = false
        fallbackParser.delegate = fallbackDelegate
        _ = fallbackParser.parse()
        return fallbackDelegate.collections
    }
    return parserDelegate.collections
}

fileprivate let feedHTTPDateFormatterLock = NSLock()
fileprivate let feedHTTPDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    return formatter
}()

fileprivate func formatFeedHTTPDate(_ date: Date) -> String {
    feedHTTPDateFormatterLock.lock()
    defer { feedHTTPDateFormatterLock.unlock() }
    return feedHTTPDateFormatter.string(from: date)
}

fileprivate func parseFeedHTTPDate(_ string: String) -> Date? {
    feedHTTPDateFormatterLock.lock()
    defer { feedHTTPDateFormatterLock.unlock() }
    return feedHTTPDateFormatter.date(from: string)
}

fileprivate let sharedFeedURLSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    return URLSession(configuration: configuration)
}()

#if DEBUG
var makeFeedSessionOverrideForTesting: (() -> URLSession)?
#endif

fileprivate func makeFeedSession() -> URLSession {
#if DEBUG
    if let makeFeedSessionOverrideForTesting {
        return makeFeedSessionOverrideForTesting()
    }
#endif
    return sharedFeedURLSession
}

fileprivate func makeFeedRequest(
    url: URL,
    method: String,
    lastFetchedETag: String?,
    lastFetchedModifiedAt: Date?
) -> URLRequest {
    var request = URLRequest(
        url: url,
        cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
        timeoutInterval: 30
    )
    request.httpMethod = method
    if let lastFetchedETag, !lastFetchedETag.isEmpty {
        request.setValue(lastFetchedETag, forHTTPHeaderField: "If-None-Match")
    }
    if let lastFetchedModifiedAt {
        request.setValue(
            formatFeedHTTPDate(lastFetchedModifiedAt),
            forHTTPHeaderField: "If-Modified-Since"
        )
    }
    return request
}

fileprivate func feedFetchMetadata(from response: URLResponse) -> FeedFetchMetadata {
    guard let httpResponse = response as? HTTPURLResponse else {
        return FeedFetchMetadata(etag: nil, lastModifiedAt: nil)
    }
    let etag = httpResponse.value(forHTTPHeaderField: "Etag")
        ?? httpResponse.value(forHTTPHeaderField: "ETag")
    let lastModifiedAt = httpResponse.value(forHTTPHeaderField: "Last-Modified")
        .flatMap { parseFeedHTTPDate($0) }
    return FeedFetchMetadata(etag: etag, lastModifiedAt: lastModifiedAt)
}

fileprivate func isFeedUnchanged(
    remoteMetadata: FeedFetchMetadata,
    lastFetchedETag: String?,
    lastFetchedModifiedAt: Date?
) -> Bool {
    if let remoteETag = remoteMetadata.etag,
       let lastFetchedETag {
        return remoteETag == lastFetchedETag
    }

    if let remoteLastModifiedAt = remoteMetadata.lastModifiedAt,
       let lastFetchedModifiedAt,
       remoteLastModifiedAt <= lastFetchedModifiedAt {
        return true
    }

    return false
}

fileprivate func isSuccessfulFeedRefreshStatus(_ statusCode: Int) -> Bool {
    // An unsolicited partial response cannot validate the cached feed.
    statusCode == 304 || ((200..<300).contains(statusCode) && statusCode != 206)
}

fileprivate func getRssData(
    rssUrl: URL,
    lastFetchedETag: String?,
    lastFetchedModifiedAt: Date?,
    allowNotModified: Bool = true
) async throws -> FeedFetchResult {
    let rssUrl = URL(string: Feed.currentFeedAddress(rssUrl.absoluteString)) ?? rssUrl
    let shouldLogNiponica = isNiponicaFeedURL(rssUrl)
    if shouldLogNiponica {
        logNiponica(
            "stage=feedFetch.http.begin rssURL=\(rssUrl.absoluteString) lastFetchedETag=\(lastFetchedETag ?? "nil") lastFetchedModifiedAt=\(lastFetchedModifiedAt?.description ?? "nil")"
        )
    }
    let session = makeFeedSession()
    let headRequest = makeFeedRequest(
        url: rssUrl,
        method: "HEAD",
        lastFetchedETag: lastFetchedETag,
        lastFetchedModifiedAt: lastFetchedModifiedAt
    )
    let (_, headResponse) = try await session.data(for: headRequest)
    guard let headHTTPResponse = headResponse as? HTTPURLResponse else {
        if shouldLogNiponica {
            logNiponica("stage=feedFetch.http.error rssURL=\(rssUrl.absoluteString) phase=head reason=nonHTTPResponse response=\(String(describing: headResponse))")
        }
        throw FeedError.downloadFailed
    }

    // A range validator does not describe the whole feed even if the
    // server accidentally reports 200 or 304. Fall back to a full GET.
    let isPartialHead = headHTTPResponse.statusCode == 206
        || headHTTPResponse.value(forHTTPHeaderField: "Content-Range") != nil
    // An unsupported or partial HEAD describes an error or partial
    // representation, not the whole feed.
    let headMetadata = (!isPartialHead && isSuccessfulFeedRefreshStatus(headHTTPResponse.statusCode))
        ? feedFetchMetadata(from: headHTTPResponse)
        : FeedFetchMetadata(etag: nil, lastModifiedAt: nil)
    if shouldLogNiponica {
        logNiponica(
            "stage=feedFetch.http.head rssURL=\(rssUrl.absoluteString) status=\(headHTTPResponse.statusCode) contentType=\(headHTTPResponse.value(forHTTPHeaderField: "Content-Type") ?? "nil") contentLength=\(headHTTPResponse.value(forHTTPHeaderField: "Content-Length") ?? "nil") etag=\(headMetadata.etag ?? "nil") lastModifiedAt=\(headMetadata.lastModifiedAt?.description ?? "nil")"
        )
    }
    switch isPartialHead ? 206 : headHTTPResponse.statusCode {
    case 405, 501, 206:
        // Some feed endpoints implement GET but not HEAD, or answer HEAD
        // with a partial response that cannot validate a complete body.
        break
    case 304:
        if allowNotModified {
            if shouldLogNiponica {
                logNiponica("stage=feedFetch.http.notModified rssURL=\(rssUrl.absoluteString) phase=head status=304")
            }
            return .notModified(metadata: headMetadata)
        }
    case let statusCode where isSuccessfulFeedRefreshStatus(statusCode):
        if allowNotModified, isFeedUnchanged(
            remoteMetadata: headMetadata,
            lastFetchedETag: lastFetchedETag,
            lastFetchedModifiedAt: lastFetchedModifiedAt
        ) {
            if shouldLogNiponica {
                logNiponica(
                    "stage=feedFetch.http.notModified rssURL=\(rssUrl.absoluteString) phase=head status=\(statusCode) reason=metadataUnchanged"
                )
            }
            return .notModified(metadata: headMetadata)
        }
    default:
        if shouldLogNiponica {
            logNiponica("stage=feedFetch.http.error rssURL=\(rssUrl.absoluteString) phase=head status=\(headHTTPResponse.statusCode) reason=badStatus")
        }
        throw FeedError.downloadFailed
    }

    let getRequest = makeFeedRequest(
        url: rssUrl,
        method: "GET",
        lastFetchedETag: lastFetchedETag,
        lastFetchedModifiedAt: lastFetchedModifiedAt
    )
    let (data, getResponse) = try await session.data(for: getRequest)
    guard let getHTTPResponse = getResponse as? HTTPURLResponse else {
        if shouldLogNiponica {
            logNiponica("stage=feedFetch.http.error rssURL=\(rssUrl.absoluteString) phase=get reason=nonHTTPResponse response=\(String(describing: getResponse))")
        }
        throw FeedError.downloadFailed
    }

    guard getHTTPResponse.value(forHTTPHeaderField: "Content-Range") == nil else {
        throw FeedError.downloadFailed
    }
    let getMetadata = feedFetchMetadata(from: getHTTPResponse)
    if shouldLogNiponica {
        logNiponica(
            "stage=feedFetch.http.get rssURL=\(rssUrl.absoluteString) status=\(getHTTPResponse.statusCode) bytes=\(data.count) contentType=\(getHTTPResponse.value(forHTTPHeaderField: "Content-Type") ?? "nil") contentLength=\(getHTTPResponse.value(forHTTPHeaderField: "Content-Length") ?? "nil") etag=\(getMetadata.etag ?? "nil") lastModifiedAt=\(getMetadata.lastModifiedAt?.description ?? "nil")"
        )
    }
    switch getHTTPResponse.statusCode {
    case 304:
        if allowNotModified {
            if shouldLogNiponica {
                logNiponica("stage=feedFetch.http.notModified rssURL=\(rssUrl.absoluteString) phase=get status=304")
            }
            return .notModified(metadata: getMetadata)
        }
        throw FeedError.downloadFailed
    case 200..<300 where getHTTPResponse.statusCode != 206:
        // Refresh requires a complete feed, even if a partial body parses.
        return .fetched(data, documentURL: getHTTPResponse.url ?? rssUrl, metadata: getMetadata)
    case 300..<400:
        if shouldLogNiponica {
            logNiponica("stage=feedFetch.http.error rssURL=\(rssUrl.absoluteString) phase=get status=\(getHTTPResponse.statusCode) reason=unhandledRedirect")
        }
        throw FeedError.downloadFailed
    default:
        if shouldLogNiponica {
            logNiponica("stage=feedFetch.http.error rssURL=\(rssUrl.absoluteString) phase=get status=\(getHTTPResponse.statusCode) reason=badStatus")
        }
        throw FeedError.downloadFailed
    }
}

fileprivate func resolveRSSItemURL(
    _ reference: String?, documentURL: URL, allowLegacyEscaping: Bool = false
) -> URL? {
    guard let reference = reference?.trimmingCharacters(in: .whitespacesAndNewlines), !reference.isEmpty else { return nil }
    // Resolve the original reference first so signed queries, existing escapes
    // and fragments survive. The channel's website is not the feed document base.
    if let url = URL(string: reference, relativeTo: documentURL) { return url.absoluteURL }
    guard allowLegacyEscaping,
          let escaped = reference.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) else { return nil }
    return URL(string: escaped, relativeTo: documentURL)?.absoluteURL
}

fileprivate func collapseRubyTags(doc: SwiftSoup.Document, restrictToReaderContentElement: Bool = true) throws {
    let pageElement = try doc.getElementById("reader-content")?.getElementsByClass("page").first()
    guard !restrictToReaderContentElement || pageElement != nil else { return }
    
    for rubyTag in try (pageElement ?? doc).getElementsByTag(UTF8Arrays.ruby) {
        for tagName in [UTF8Arrays.rp, UTF8Arrays.rt, UTF8Arrays.rtc] {
            try rubyTag.getElementsByTag(tagName).remove()
        }
        
        let surface = try rubyTag.text(trimAndNormaliseWhitespace: false)
        try rubyTag.before(surface)
        try rubyTag.remove()
    }
}

// Tokyo Sports publishes a teaser at the tracking URL. Its public
// “続きを読む” link replaces that query with the first article page.
func rssReadingURL(_ url: URL) -> URL {
    guard url.host?.lowercased() == "www.tokyo-sports.co.jp",
          url.path.range(of: #"^/articles/-/[0-9]+$"#, options: .regularExpression) != nil,
          var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let query = parts.queryItems, !query.isEmpty,
          query.allSatisfy({ $0.name.hasPrefix("utm_") }) else { return url }
    parts.query = "page=1"
    return parts.url ?? url
}

private func isUsableFeedArticleURL(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    if scheme == "http" || scheme == "https" { return url.host?.isEmpty == false }
    return true
}

fileprivate let entryImageExtensions = ["jpg", "jpeg", "png", "webp", "gif"]

private func rssImageURL(for item: RSSFeedItem, documentURL: URL) -> URL? {
    func webURL(_ reference: String?) -> URL? {
        guard let url = resolveRSSItemURL(reference, documentURL: documentURL),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false else { return nil }
        return url
    }

    var legacyEnclosure: URL?
    if let enclosure = item.enclosure?.attributes, enclosure.type?.lowercased().hasPrefix("image/") == true {
        if let url = webURL(enclosure.url) { return url }
        if let url = resolveRSSItemURL(enclosure.url, documentURL: documentURL),
           url.scheme?.lowercased() == "ftp", url.host?.isEmpty == false {
            legacyEnclosure = url
        }
    }
    let contents = item.media?.mediaContents ?? []
    for content in contents {
        guard let attributes = content.attributes, let url = webURL(attributes.url) else { continue }
        if attributes.type?.lowercased().hasPrefix("image/") == true
            || attributes.medium?.lowercased() == "image"
            || entryImageExtensions.contains(url.pathExtension.lowercased()) {
            return url
        }
    }
    for thumbnail in item.media?.mediaThumbnails ?? [] {
        if let url = webURL(thumbnail.attributes?.url) { return url }
    }
    for content in contents {
        for thumbnail in content.mediaThumbnails ?? [] {
            if let url = webURL(thumbnail.attributes?.url) { return url }
        }
    }
    return legacyEnclosure
}

/// Fences asynchronous feed refreshes against an A -> B -> A URL edit. URL
/// equality alone cannot distinguish the first A request from the later one.
struct FeedRefreshLease: Sendable, Equatable {
    let feedID: UUID
    let generation: UUID
}

// Feed's stored UUID shadows ObjectKeyIdentifiable.id on the concrete type.
// The protocol witness supplies Realm's physical row key for managed and
// frozen objects, so a same-UUID delete/recreate cannot adopt an old fetch.
fileprivate func feedRefreshRowKey<T: ObjectKeyIdentifiable>(_ object: T) -> UInt64 { object.id }

fileprivate struct FeedFetchOwner: Sendable {
    let configuration: Realm.Configuration
    let storageAdmission: RealmStorageAdmission
    let feedID: UUID
    let feedRowKey: UInt64
    let discoveryStorage: ReaderContentLoader.DiscoveryStorage
    let expectedRSSURL: URL
    let refreshLease: FeedRefreshLease

    func validateStorage() throws {
        try discoveryStorage.validate()
        guard storageAdmission.matchesCurrentStorageIdentity({
            RealmBackgroundActor.shared.realmCacheKey(for: configuration)
        }) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
    }
}

final class FeedRefreshRegistry: @unchecked Sendable {
    static let shared = FeedRefreshRegistry()

    private let lock = NSLock()
    private var currentGenerationByFeedID = [UUID: UUID]()

    func begin(feedID: UUID) -> FeedRefreshLease {
        let lease = FeedRefreshLease(feedID: feedID, generation: UUID())
        lock.lock()
        currentGenerationByFeedID[feedID] = lease.generation
        lock.unlock()
        return lease
    }

    func isCurrent(_ lease: FeedRefreshLease) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return currentGenerationByFeedID[lease.feedID] == lease.generation
    }

    func end(_ lease: FeedRefreshLease) {
        lock.lock()
        if currentGenerationByFeedID[lease.feedID] == lease.generation {
            currentGenerationByFeedID.removeValue(forKey: lease.feedID)
        }
        lock.unlock()
    }
}

public extension Feed {
    /// Call in the transaction that changes the URL or partially commits feed content.
    func retireFetchMetadata() {
        lastFetchedRSSURL = nil
        lastFetchedETag = nil
        lastFetchedModifiedAt = nil
        lastRefreshedEntriesAt = nil
    }

    @MainActor
    @discardableResult
    private func persistFetchMetadata(
        _ metadata: FeedFetchMetadata,
        replacesValidators: Bool = false,
        expectedValidators: FeedFetchMetadata? = nil,
        owner: FeedFetchOwner
    ) async throws -> Bool {
        let feedID = owner.feedID
        return try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                for: owner.configuration, storageAdmission: owner.storageAdmission
            )
            await realm.asyncRefresh()
            return try await realm.asyncWritePreservingOwnership {
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                guard let feed = realm.object(ofType: Feed.self, forPrimaryKey: feedID) else {
                    throw CancellationError()
                }
                if let expectedValidators {
                    guard feed.lastFetchedRSSURL == owner.expectedRSSURL,
                          expectedValidators.etag?.isEmpty == false || expectedValidators.lastModifiedAt != nil,
                          feed.lastFetchedETag == expectedValidators.etag,
                          feed.lastFetchedModifiedAt == expectedValidators.lastModifiedAt,
                          !realm.objects(FeedEntry.self).where({ $0.feedID == feedID && !$0.isDeleted }).isEmpty else {
                        return false
                    }
                }
                feed.lastFetchedRSSURL = owner.expectedRSSURL
                feed.lastRefreshedEntriesAt = Date()
                feed.lastFetchedETag = replacesValidators ? metadata.etag : metadata.etag ?? feed.lastFetchedETag
                feed.lastFetchedModifiedAt = replacesValidators ? metadata.lastModifiedAt : metadata.lastModifiedAt ?? feed.lastFetchedModifiedAt
                return true
            }
        }()
    }

    @MainActor
    private func persist(
        rssItems: [RSSFeedItem],
        documentURL: URL,
        owner: FeedFetchOwner,
        deleteOrphans: Bool
    ) async throws -> Bool {
        let feedID = owner.feedID
        let iconUrl = iconUrl
        let entryContentKind = entryContentKind
        let containsFullContent = rssContainsFullContent
        return try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                for: owner.configuration, storageAdmission: owner.storageAdmission
            )
            await realm.asyncRefresh()
            try checkFeedRefreshIsCurrent(in: realm, owner: owner)
            let feedEntries: [FeedEntry] = rssItems.reversed().compactMap { item -> FeedEntry? in
                guard let resolvedURL = resolveRSSItemURL(item.link, documentURL: documentURL, allowLegacyEscaping: true),
                      isUsableFeedArticleURL(resolvedURL) else { return nil }
                let url = rssReadingURL(resolvedURL)
                let imageUrl = rssImageURL(for: item, documentURL: documentURL)
                let content = item.content?.contentEncoded ?? item.description
                let audioSubtitlesURL = resolveRSSItemURL(
                    item.media?.mediaSubTitle?.attributes?.href, documentURL: documentURL, allowLegacyEscaping: true
                )

                var title = item.title
                do {
                    if let feedItemTitle = item.title?.unescapeHTML(), feedItemTitle.contains("<") {
                        if let doc = try? SwiftSoup.parse(feedItemTitle) {
                            doc.outputSettings().prettyPrint(pretty: false)
                            try collapseRubyTags(doc: doc, restrictToReaderContentElement: false)
                            title = try doc.text()
                        }
                    }
                } catch { }
                title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
                let feedEntry = FeedEntry()
                feedEntry.feedID = feedID
                feedEntry.html = content
                feedEntry.url = url
                feedEntry.title = title ?? ""
                feedEntry.author = item.author ?? ""
                feedEntry.imageUrl = imageUrl
                feedEntry.sourceIconURL = iconUrl
                feedEntry.publicationDate = item.pubDate ?? item.dublinCore?.dcDate
                feedEntry.readerContentKind = entryContentKind
                feedEntry.audioSubtitlesURL = audioSubtitlesURL
                feedEntry.audioSubtitlesRoleRawValue = audioSubtitlesURL != nil ? AudioSubtitlesRole.content.rawValue : nil
                return feedEntry
            }
            guard rssItems.isEmpty || !feedEntries.isEmpty else { throw FeedError.parserFailed }
            let isComplete = feedEntries.count == rssItems.count
            let batch = FeedEntryRefreshBatch(entries: feedEntries, feedID: feedID,
                                              deleteOrphans: deleteOrphans && isComplete, in: realm,
                                              deferMirrorMetadata: true)
            await realm.asyncRefresh()
            let payloads = try await batch.persistRSS(
                in: realm, owner: owner, containsFullContent: containsFullContent
            )
            for payload in payloads {
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                try await syncRelatedReaderContent(with: payload, sourceRealm: realm, owner: owner)
                await realm.asyncRefresh()
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
            }
            return isComplete
        }()
    }
    
    @MainActor
    private func persist(
        atomItems: [AtomFeedEntry],
        collections: [ParsedFeedEntryCollection],
        owner: FeedFetchOwner,
        deleteOrphans: Bool
    ) async throws -> Bool {
        let feedID = owner.feedID
        let sourceIconURL = iconUrl
        let entryContentKind = entryContentKind
        let containsFullContent = rssContainsFullContent
        return try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                for: owner.configuration, storageAdmission: owner.storageAdmission
            )
            await realm.asyncRefresh()
            try checkFeedRefreshIsCurrent(in: realm, owner: owner)
            let collectionObjects = collections.map { parsedCollection -> FeedEntryCollection in
                let collection = FeedEntryCollection()
                collection.feedID = feedID
                collection.scheme = parsedCollection.scheme
                collection.term = parsedCollection.term
                collection.title = parsedCollection.title
                collection.summary = parsedCollection.summary
                collection.imageUrl = parsedCollection.imageUrl
                collection.url = parsedCollection.url
                collection.publicationDate = parsedCollection.publicationDate
                collection.order = parsedCollection.order
                collection.updateCompoundKey()
                return collection
            }
            var collectionsBySchemeAndTerm = [String: FeedEntryCollection]()
            for collection in collectionObjects {
                collectionsBySchemeAndTerm["\(collection.scheme)\n\(collection.term)"] = collection
            }
            let collectionBatch = FeedCollectionRefreshBatch(feedID: feedID, in: realm)
            let feedEntries: [FeedEntry] = atomItems.reversed().compactMap { (item) -> FeedEntry? in
                var url: URL?
                var htmlURL: URL?
                var imageUrl: URL?
                item.links?.forEach { (link: AtomFeedEntryLink) in
                    guard let linkHref = link.attributes?.href,
                          let linkURL = URL(string: linkHref)
                            ?? linkHref.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
                    else { return }
                    
                    if (link.attributes?.rel ?? "alternate") == "alternate" {
                        guard isUsableFeedArticleURL(linkURL) else { return }
                        url = linkURL
                        let mediaType = link.attributes?.type?
                            .split(separator: ";", maxSplits: 1).first?
                            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if htmlURL == nil, mediaType == "text/html" || mediaType == "application/xhtml+xml" {
                            htmlURL = linkURL
                        }
                    } else if let rel = link.attributes?.rel, let type = link.attributes?.type, rel == "enclosure" && type.hasPrefix("image/") {
                        imageUrl = linkURL
                    }
                }
                // An entry may advertise PDF or feed representations after its
                // web article. Their order must not replace the readable identity.
                guard let url = htmlURL ?? url else { return nil }
                
                var voiceFrameUrl: URL? = nil
                if let rawVoiceFrameUrl = item.links?
                    .filter({ (link) -> Bool in
                        return (link.attributes?.rel ?? "") == "voice-frame"
                    })
                        .first?.attributes?.href
                {
                    voiceFrameUrl = URL(string: rawVoiceFrameUrl)
                }
                
                let voiceAudioURLs: [URL] = (item.links ?? [])
                    .filter { $0.attributes?.rel == "voice-audio" }
                    .compactMap { $0.attributes?.href }
                    .compactMap { URL(string: $0) }

                let rawAtomSubtitleHref = item.links?
                    .first { link in
                        guard link.attributes?.rel == "voice-audio-subtitles" else { return false }
                        let normalizedType = link.attributes?.type?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased()
                        guard let normalizedType, !normalizedType.isEmpty else { return true }
                        return normalizedType.contains("vtt")
                    }?
                    .attributes?.href?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let audioSubtitlesURL: URL? = rawAtomSubtitleHref
                    .flatMap { rawValue in
                        guard !rawValue.isEmpty else { return nil }
                        return URL(string: rawValue)
                            ?? rawValue.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed).flatMap(URL.init(string:))
                    }
                
                // TODO: Refactor into community commentary links
                var redditTranslationsUrl: URL? = nil, redditTranslationsTitle: String? = nil
                if let redditTranslationsAttrs = item.links?
                    .filter({ (link) -> Bool in
                        return (link.attributes?.rel ?? "") == "reddit-translations"
                    })
                        .first?.attributes,
                   let rawRedditTranslationsUrl = redditTranslationsAttrs.href
                {
                    redditTranslationsUrl = URL(string: rawRedditTranslationsUrl)
                        ?? rawRedditTranslationsUrl.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed).flatMap(URL.init(string:))
                    redditTranslationsTitle = redditTranslationsAttrs.title
                }
                
                var title = item.title
                do {
                    if let feedItemTitle = item.title?.unescapeHTML(), feedItemTitle.contains("<") {
                        if let doc = try? SwiftSoup.parse(feedItemTitle) {
                            doc.outputSettings().prettyPrint(pretty: false)
                            try collapseRubyTags(doc: doc, restrictToReaderContentElement: false)
                            title = try doc.text()
                        }
                    }
                } catch { }
                title = title?.trimmingCharacters(in: .whitespacesAndNewlines)

                let collection = item.categories?
                    .lazy
                    .compactMap { category -> FeedEntryCollection? in
                        guard
                            let scheme = category.attributes?.scheme,
                            let term = category.attributes?.term
                        else { return nil }
                        return collectionsBySchemeAndTerm["\(scheme)\n\(term)"]
                    }
                    .first
                
                let feedEntry = FeedEntry()
                feedEntry.feedID = feedID
                feedEntry.url = url
                feedEntry.title = title ?? ""
                feedEntry.author = item.authors?.compactMap { $0.name }
                    .joined(separator: ", ") ?? ""
                feedEntry.imageUrl = imageUrl
                feedEntry.sourceIconURL = sourceIconURL
                feedEntry.publicationDate = item.published ?? item.updated
                feedEntry.readerContentKind = entryContentKind
                feedEntry.feedEntryCollectionKey = collection?.compoundKey
                feedEntry.feedEntryCollectionScheme = collection?.scheme
                feedEntry.feedEntryCollectionTerm = collection?.term
                feedEntry.feedEntryCollectionTitle = collection?.title
                feedEntry.html = item.content?.value
                feedEntry.voiceFrameUrl = voiceFrameUrl
                feedEntry.voiceAudioURL = voiceAudioURLs.first
                feedEntry.voiceAudioURLs.append(objectsIn: voiceAudioURLs)
                feedEntry.audioSubtitlesURL = audioSubtitlesURL
                feedEntry.audioSubtitlesRoleRawValue = audioSubtitlesURL != nil ? AudioSubtitlesRole.content.rawValue : nil
                feedEntry.redditTranslationsUrl = redditTranslationsUrl
                feedEntry.redditTranslationsTitle = redditTranslationsTitle
                feedEntry.updateCompoundKey()
                return feedEntry
            }
            guard atomItems.isEmpty || !feedEntries.isEmpty else { throw FeedError.parserFailed }
            let isComplete = feedEntries.count == atomItems.count
            let batch = FeedEntryRefreshBatch(entries: feedEntries, feedID: feedID,
                                              deleteOrphans: deleteOrphans && isComplete, in: realm,
                                              deferMirrorMetadata: true)
            await realm.asyncRefresh()
            let payloads = try await realm.asyncWritePreservingOwnership {
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                let allowsPruning = try retireFeedFetchValidators(in: realm, feedID: feedID)
                try collectionBatch.persist(
                    collectionObjects, deleteOrphans: deleteOrphans && isComplete && allowsPruning, in: realm
                )
                let payloads = try batch.persist(
                    in: realm, containsFullContent: containsFullContent, allowsPruning: allowsPruning
                )
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                return payloads
            }
            for payload in payloads {
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                try await syncRelatedReaderContent(with: payload, sourceRealm: realm, owner: owner)
                await realm.asyncRefresh()
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
            }
            return isComplete
        }()
    }
    
    @MainActor
    func fetch(
        realmConfiguration: Realm.Configuration,
        storageAdmission: RealmStorageAdmission? = nil
    ) async throws {
        // A refresh must originate from a physical Realm row. The default
        // capture serves ordinary callers; an editor can transfer the earlier
        // admission it captured before its own debounce and child task.
        guard !isInvalidated, let sourceRealm = realm else { throw CancellationError() }
        let admittedStorage = storageAdmission
            ?? RealmBackgroundActor.shared.captureStorageAdmission(for: realmConfiguration)
        // Realm.configuration materializes an explicit objectTypes array even
        // when the caller opened automatic discovery with nil. Restore that
        // one requested representation for comparing the source Realm; keep
        // every other schema, mode, encryption and storage key field strict.
        var sourceConfiguration = sourceRealm.configuration
        if realmConfiguration.objectTypes == nil { sourceConfiguration.objectTypes = nil }
        guard admittedStorage.matchesCurrentStorageIdentity({
            RealmBackgroundActor.shared.realmCacheKey(for: realmConfiguration)
        }), admittedStorage.matchesCurrentStorageIdentity({
            RealmBackgroundActor.shared.realmCacheKey(for: sourceConfiguration)
        }) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
        let requestedRSSURL = rssUrl
        let diagnosticFeedID = id
        let diagnosticTitle = title
        let refreshLease = FeedRefreshRegistry.shared.begin(feedID: id)
        defer { FeedRefreshRegistry.shared.end(refreshLease) }
        let owner = FeedFetchOwner(
            configuration: realmConfiguration, storageAdmission: admittedStorage,
            feedID: diagnosticFeedID, feedRowKey: feedRefreshRowKey(self),
            discoveryStorage: ReaderContentLoader.DiscoveryStorage(feedConfiguration: realmConfiguration),
            expectedRSSURL: requestedRSSURL, refreshLease: refreshLease
        )
        func checkRequestIsCurrent() throws {
            try Task.checkCancellation()
            try owner.validateStorage()
            guard !isInvalidated,
                  rssUrl == requestedRSSURL,
                  feedRefreshRowKey(self) == owner.feedRowKey,
                  FeedRefreshRegistry.shared.isCurrent(refreshLease) else {
                throw CancellationError()
            }
        }
        // A retry can receive a *different* response. Finish the last
        // admitted comparison before a new body can replace its source row.
        try await resumeFeedMirrorIfNeeded(owner: owner)
        try checkRequestIsCurrent()
        let shouldLogNiponica = title.localizedCaseInsensitiveContains("niponica")
            || isNiponicaFeedURL(requestedRSSURL)
        if shouldLogNiponica {
            logNiponica(
                "stage=feed.fetch.begin feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) lastViewedAt=\(lastViewedAt?.description ?? "nil") lastRefreshedEntriesAt=\(lastRefreshedEntriesAt?.description ?? "nil") lastFetchedModifiedAt=\(lastFetchedModifiedAt?.description ?? "nil") lastFetchedETag=\(lastFetchedETag ?? "nil")"
            )
        }
        let hasMatchingFetchURL = lastFetchedRSSURL == requestedRSSURL
        let requestedValidators = FeedFetchMetadata(
            etag: hasMatchingFetchURL ? lastFetchedETag : nil,
            lastModifiedAt: hasMatchingFetchURL ? lastFetchedModifiedAt : nil
        )
        var fetchResult: FeedFetchResult
        do {
            fetchResult = try await getRssData(
                rssUrl: requestedRSSURL,
                lastFetchedETag: requestedValidators.etag,
                lastFetchedModifiedAt: requestedValidators.lastModifiedAt,
                allowNotModified: hasMatchingFetchURL
            )
        } catch {
            if shouldLogNiponica {
                logNiponica(
                    "stage=feed.fetch.error feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) phase=http error=\(String(describing: error)) localized=\(error.localizedDescription)"
                )
            }
            throw error
        }
        try checkRequestIsCurrent()
        if case .notModified(let metadata) = fetchResult {
            let accepted = try await persistFetchMetadata(
                metadata, expectedValidators: requestedValidators,
                owner: owner
            )
            if accepted {
                if shouldLogNiponica {
                    logNiponica("stage=feed.fetch.notModified feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) etag=\(metadata.etag ?? "nil") lastModifiedAt=\(metadata.lastModifiedAt?.description ?? "nil")")
                }
                return
            }
            fetchResult = try await getRssData(
                rssUrl: requestedRSSURL, lastFetchedETag: nil,
                lastFetchedModifiedAt: nil, allowNotModified: false
            )
            try checkRequestIsCurrent()
        }
        switch fetchResult {
        case .notModified:
            throw FeedError.downloadFailed
        case .fetched(var rssData, let documentURL, let metadata):
            if shouldLogNiponica {
                logNiponica(
                    "stage=feed.fetch.fetched feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) bytes=\(rssData.count) etag=\(metadata.etag ?? "nil") lastModifiedAt=\(metadata.lastModifiedAt?.description ?? "nil")"
                )
            }
            rssData = cleanRssData(rssData)
            let atomCollections = parseManabiAtomCollections(from: rssData)
            if shouldLogNiponica {
                logNiponica(
                    "stage=feed.fetch.preParse feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) cleanedBytes=\(rssData.count) atomCollections=\(atomCollections.count)"
                )
            }
            let parser = FeedKit.FeedParser(data: rssData)
            let parsedFeed: FeedKit.Feed
            do {
                parsedFeed = try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        // FeedKit invokes this callback on its parsing queue. Only the
                        // parsed value crosses back; the original request owns all writes.
                        parser.parseAsync { result in
                            switch result {
                            case .success(let feed): continuation.resume(returning: feed)
                            case .failure(let error): continuation.resume(throwing: error)
                            }
                        }
                    }
                } onCancel: {
                    // Retire callback authority immediately; only the original task
                    // may resume from parsing and enter the admitted write path.
                    FeedRefreshRegistry.shared.end(refreshLease)
                }
            } catch {
                try Task.checkCancellation()
#if DEBUG
                if makeFeedSessionOverrideForTesting != nil {
                    debugPrint("FeedKit rejected fixture (\(rssData.count) bytes): \(error)")
                }
#endif
                if shouldLogNiponica {
                    logNiponica("stage=feed.fetch.parserError feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) feedType=unknown reason=parseFailure error=\(String(describing: error))")
                }
                throw FeedError.parserFailed
            }
            try checkRequestIsCurrent()
            var feedType = "unknown"
            var itemCount = 0
            let isComplete: Bool
            do {
                switch parsedFeed {
                case .rss(let rssFeed):
                    guard let items = rssFeed.items else {
                        if shouldLogNiponica { logNiponica("stage=feed.fetch.parserError feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) feedType=rss reason=nilItems") }
                        throw FeedError.parserFailed
                    }
                    feedType = "rss"
                    itemCount = items.count
                    if shouldLogNiponica { logNiponica("stage=feed.fetch.parsed feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) feedType=rss items=\(items.count)") }
                    isComplete = try await persist(
                        rssItems: items, documentURL: documentURL, owner: owner,
                        deleteOrphans: deleteOrphans
                    )
                case .atom(let atomFeed):
                    guard let items = atomFeed.entries else {
                        if shouldLogNiponica { logNiponica("stage=feed.fetch.parserError feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) feedType=atom reason=nilEntries collections=\(atomCollections.count)") }
                        throw FeedError.parserFailed
                    }
                    try resolveAtomEntryLinks(items, from: rssData, documentURL: documentURL)
                    feedType = "atom"
                    itemCount = items.count
                    if shouldLogNiponica { logNiponica("stage=feed.fetch.parsed feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) feedType=atom entries=\(items.count) collections=\(atomCollections.count)") }
                    isComplete = try await persist(
                        atomItems: items, collections: atomCollections,
                        owner: owner, deleteOrphans: deleteOrphans
                    )
                case .json:
                    if shouldLogNiponica { logNiponica("stage=feed.fetch.parserError feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) feedType=json reason=unsupported") }
                    throw FeedError.parserFailed
                }
                try checkRequestIsCurrent()
                if isComplete {
                    try await persistFetchMetadata(
                        metadata, replacesValidators: true, owner: owner
                    )
                }
                if shouldLogNiponica { logNiponica("stage=feed.fetch.persisted feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) feedType=\(feedType) items=\(itemCount) collections=\(atomCollections.count)") }
            } catch {
                if shouldLogNiponica { logNiponica("stage=feed.fetch.error feedID=\(diagnosticFeedID.uuidString) title=\(diagnosticTitle) rssURL=\(requestedRSSURL.absoluteString) phase=persist feedType=\(feedType) error=\(String(describing: error)) localized=\(error.localizedDescription)") }
                throw error
            }
        }
    }
}

@RealmBackgroundActor
fileprivate func checkFeedRefreshIsCurrent(
    in realm: Realm, owner: FeedFetchOwner
) throws {
    try Task.checkCancellation()
    try owner.validateStorage()
    guard let feed = realm.object(ofType: Feed.self, forPrimaryKey: owner.feedID),
          !feed.isDeleted, feed.rssUrl == owner.expectedRSSURL,
          feedRefreshRowKey(feed) == owner.feedRowKey,
          FeedRefreshRegistry.shared.isCurrent(owner.refreshLease) else {
        throw CancellationError()
    }
}

@RealmBackgroundActor
fileprivate func retireFeedFetchValidators(in realm: Realm, feedID: UUID) throws -> Bool {
    guard let feed = realm.object(ofType: Feed.self, forPrimaryKey: feedID) else { throw CancellationError() }
    feed.retireFetchMetadata()
    return feed.deleteOrphans
}

/// Parse and hash outside the writer. Both RSS and Atom resolve *physical*
/// keys after admission, including rows added or changed while waiting.
/// A feed refresh may wait for another writer. Require the same row and
/// revision before replacing or retiring entries and collections.
struct FeedRefreshRowVersion: Equatable, Sendable {
    let rowKey: UInt64
    let modifiedAt: Date
    let isDeleted: Bool
    let address: [UInt8]?

    init<T: ObjectKeyIdentifiable & ChangeMetadataRecordable>(_ row: T, url: URL?) {
        rowKey = feedRefreshRowKey(row)
        modifiedAt = row.modifiedAt
        isDeleted = row.isDeleted
        address = url.map { Array($0.absoluteString.utf8) }
    }
}

struct FeedCollectionRefreshBatch {
    private let feedID: UUID
    private let originals: [String: FeedRefreshRowVersion]

    init(feedID: UUID, in realm: Realm) {
        self.feedID = feedID
        originals = Dictionary(uniqueKeysWithValues:
            realm.objects(FeedEntryCollection.self).where { $0.feedID == feedID }
                .map { ($0.compoundKey, FeedRefreshRowVersion($0, url: $0.url)) })
    }

    func persist(_ incoming: [FeedEntryCollection], deleteOrphans: Bool, in realm: Realm) throws {
        precondition(realm.isInWriteTransaction)
        var remaining = originals
        for collection in incoming {
            try Task.checkCancellation()
            remaining.removeValue(forKey: collection.compoundKey)
            if let existing = realm.object(ofType: FeedEntryCollection.self, forPrimaryKey: collection.compoundKey) {
                guard existing.feedID == feedID,
                      existing.scheme.utf8.elementsEqual(collection.scheme.utf8),
                      existing.term.utf8.elementsEqual(collection.term.utf8),
                      originals[collection.compoundKey] == FeedRefreshRowVersion(existing, url: existing.url) else { continue }
                collection.createdAt = existing.createdAt
                collection.explicitlyModifiedAt = existing.explicitlyModifiedAt
            } else if originals[collection.compoundKey] != nil {
                continue
            }
            realm.add(collection, update: .modified)
        }
        guard deleteOrphans else { return }
        let now = Date()
        for (key, prior) in remaining where !prior.isDeleted {
            try Task.checkCancellation()
            guard let orphan = realm.object(ofType: FeedEntryCollection.self, forPrimaryKey: key),
                  orphan.feedID == feedID, FeedRefreshRowVersion(orphan, url: orphan.url) == prior else { continue }
            orphan.isDeleted = true
            try orphan.refreshChangeMetadataThrowing(explicitlyModified: true, at: now)
        }
    }
}

@RealmBackgroundActor
var rssFeedPersistBatchGateForTesting: (@Sendable (Int) async -> Void)?

struct FeedEntryRefreshBatch {
    private let feedID: UUID
    private struct Incoming {
        let entry: FeedEntry
        let key: String
        let legacy: String
        let original: (key: String, version: FeedRefreshRowVersion)?
    }

    private let incoming: [Incoming]
    private let orphanCandidates: [String: FeedRefreshRowVersion]
    private let deferMirrorMetadata: Bool

    init(entries: [FeedEntry], feedID: UUID, deleteOrphans: Bool, in realm: Realm,
         deferMirrorMetadata: Bool = false) {
        self.feedID = feedID
        self.deferMirrorMetadata = deferMirrorMetadata
        let parsed = entries.map { entry in
            precondition(entry.realm == nil && entry.feedID == feedID)
            let body = entry.url.canUseHTMLForReaderContentKey ? entry.html : nil
            // Both helpers always return a key for a non-optional URL.
            let key = makeReaderContentCompoundKey(url: entry.url, html: body)!
            let legacy = legacyReaderContentCompoundKey(url: entry.url, html: body)!
            return (entry: entry, key: key, legacy: legacy, scoped: FeedEntry.scopedRefreshKey(key, feedID: feedID))
        }
        orphanCandidates = deleteOrphans ? Self.orphanCandidates(for: feedID, in: realm) : [:]
        let candidateKeys = Array(Set(parsed.flatMap { [$0.key, $0.legacy, $0.scoped] }))
        let rows: [String: FeedEntry] = candidateKeys.isEmpty ? [:] : Dictionary(uniqueKeysWithValues:
            realm.objects(FeedEntry.self)
                .where { $0.feedID == feedID && $0.compoundKey.in(candidateKeys) }
                .map { ($0.compoundKey, $0) })
        incoming = parsed.map { item in
            // Match the writer's precedence. A legacy hash alone is not proof
            // that a row belongs to this URL or HTML body.
            let prior = rows[item.scoped] ?? rows[item.key] ?? rows[item.legacy].flatMap {
                item.entry.matchesFeedIdentity($0) ? $0 : nil
            }
            return Incoming(entry: item.entry, key: item.key, legacy: item.legacy,
                            original: prior.map { ($0.compoundKey, FeedRefreshRowVersion($0, url: $0.url)) })
        }
    }

    fileprivate func removeRetainedKeys(from candidates: inout [String: FeedRefreshRowVersion]) {
        for item in incoming {
            // A colliding legacy hash cannot authorize deleting its occupant.
            candidates.removeValue(forKey: item.legacy)
            // A committed entry may already be invalidated after a batch
            // write suspends. Only use keys captured before the write.
            candidates.removeValue(forKey: item.key)
            if let original = item.original { candidates.removeValue(forKey: original.key) }
        }
    }

    static func orphanCandidates(for feedID: UUID, in realm: Realm) -> [String: FeedRefreshRowVersion] {
        Dictionary(uniqueKeysWithValues: realm.objects(FeedEntry.self)
            .where { $0.feedID == feedID && !$0.isDeleted }
            .map { ($0.compoundKey, FeedRefreshRowVersion($0, url: $0.url)) })
    }

    static func pruneOrphans<S: Sequence>(
        _ candidates: S, for feedID: UUID, in realm: Realm, at timestamp: Date
    ) throws where S.Element == (key: String, value: FeedRefreshRowVersion) {
        for (key, prior) in candidates {
            try Task.checkCancellation()
            guard let orphan = realm.object(ofType: FeedEntry.self, forPrimaryKey: key),
                  orphan.feedID == feedID, FeedRefreshRowVersion(orphan, url: orphan.url) == prior else { continue }
            orphan.isDeleted = true
            try orphan.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
        }
    }

    @RealmBackgroundActor
    fileprivate func persistRSS(
        in realm: Realm, owner: FeedFetchOwner, containsFullContent: Bool
    ) async throws -> [FeedEntryPayload] {
        let limit = 128
        if incoming.count + orphanCandidates.count <= limit {
            return try await realm.asyncWritePreservingOwnership {
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                let allowsPruning = try retireFeedFetchValidators(in: realm, feedID: feedID)
                let result = try persist(in: realm, containsFullContent: containsFullContent, allowsPruning: allowsPruning)
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                return result
            }
        }

        // Keep the original row snapshots across all writer waits. Collapse
        // duplicates first so an earlier chunk cannot shadow a later revision.
        var unique = [Incoming]()
        var indices = [String: Int]()
        for item in incoming {
            try Task.checkCancellation()
            if let index = indices[item.key] {
                guard item.entry.matchesFeedIdentity(unique[index].entry) else {
                    throw ReaderContentIdentityError.conflictingURL
                }
                unique[index] = item
            } else {
                indices[item.key] = unique.count
                unique.append(item)
            }
        }
        var payloads = [FeedEntryPayload]()
        // Even an empty feed must retire validators before touching orphans.
        for start in stride(from: 0, to: max(1, unique.count), by: limit) {
            let end = min(start + limit, unique.count)
            let chunk = unique[start..<end]
            let result = try await realm.asyncWritePreservingOwnership {
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                if start == 0 { _ = try retireFeedFetchValidators(in: realm, feedID: feedID) }
                let result = try persistEntries(chunk, in: realm, containsFullContent: containsFullContent)
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                return result
            }
            payloads.append(contentsOf: result)
            if end < unique.count {
                await rssFeedPersistBatchGateForTesting?(end)
                await Task.yield()
            }
        }

        // Only a complete body reaches pruning. Respect intervening edits
        // to both the feed preference and each candidate row.
        var orphans = orphanCandidates
        removeRetainedKeys(from: &orphans)
        let remaining = Array(orphans)
        let timestamp = Date()
        for start in stride(from: 0, to: remaining.count, by: limit) {
            let chunk = remaining[start..<min(start + limit, remaining.count)]
            try await realm.asyncWritePreservingOwnership {
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
                guard realm.object(ofType: Feed.self, forPrimaryKey: feedID)?.deleteOrphans == true else { return }
                try Self.pruneOrphans(chunk, for: feedID, in: realm, at: timestamp)
                try checkFeedRefreshIsCurrent(in: realm, owner: owner)
            }
            await Task.yield()
        }
        return payloads
    }

    func persist(
        in realm: Realm, containsFullContent: Bool, allowsPruning: Bool = true
    ) throws -> [FeedEntryPayload] {
        let payloads = try persistEntries(incoming[...], in: realm, containsFullContent: containsFullContent)
        if allowsPruning && !orphanCandidates.isEmpty {
            var orphans = orphanCandidates
            removeRetainedKeys(from: &orphans)
            try Self.pruneOrphans(orphans, for: feedID, in: realm, at: Date())
        }
        return payloads
    }

    private func persistEntries(
        _ incoming: ArraySlice<Incoming>, in realm: Realm, containsFullContent: Bool
    ) throws -> [FeedEntryPayload] {
        precondition(realm.isInWriteTransaction)
        var resolved = [FeedEntry]()
        var indices = [String: Int]()
        var existing = [String: FeedEntry]()
        for item in incoming {
            try Task.checkCancellation()
            let entry = item.entry
            let incumbent = try entry.resolveRefreshIdentity(in: realm, key: item.key, legacyKey: item.legacy)
            if let original = item.original {
                // A deletion or competing membership can change which key
                // resolves. Never recreate the old row through another alias.
                guard entry.compoundKey == original.key, let incumbent,
                      original.version == FeedRefreshRowVersion(incumbent, url: incumbent.url) else { continue }
            } else if let incumbent {
                // Only accept a newly arrived compatible, unedited legacy cache row.
                guard entry.compoundKey == item.legacy, incumbent.explicitlyModifiedAt == nil else { continue }
            }
            if let incumbent {
                entry.preserveReaderState(from: incumbent)
                existing[entry.compoundKey] = incumbent
            }
            if let index = indices[entry.compoundKey] {
                guard entry.matchesFeedIdentity(resolved[index]) else {
                    throw ReaderContentIdentityError.conflictingURL
                }
                resolved[index] = entry
            } else {
                indices[entry.compoundKey] = resolved.count
                resolved.append(entry)
            }
        }
        let mirrorMetadata = existing.mapValues { FeedMirrorMetadata(entry: $0) }
        // Saved and History can be in a separate Realm. Keep the last
        // comparison values durable until both mirrors have accepted this
        // transition. If a chunk or mirror write is interrupted, a retry can
        // still distinguish feed-owned values from a reader's edits.
        var pendingMetadata = [String: FeedMirrorMetadata]()
        if deferMirrorMetadata {
            for entry in resolved {
                guard let prior = mirrorMetadata[entry.compoundKey], !prior.matches(entry) else { continue }
                pendingMetadata[entry.compoundKey] = FeedMirrorMetadata(entry: entry)
                prior.assign(to: entry)
            }
        }
        let changes = filterEntriesToPersist(entries: resolved, existingEntriesDict: existing)
        realm.add(changes, update: .modified)
        // A prior attempt may have committed this body but failed to mirror it.
        return try resolved.map { entry in
            guard let stored = realm.object(ofType: FeedEntry.self, forPrimaryKey: entry.compoundKey) else {
                throw CancellationError()
            }
            return FeedEntryPayload(
                entry: stored, containsFullContent: containsFullContent,
                previous: mirrorMetadata[entry.compoundKey] ?? FeedMirrorMetadata(entry: nil),
                pendingMetadata: pendingMetadata[entry.compoundKey]
            )
        }
    }
}

private extension FeedEntry {
    static func scopedRefreshKey(_ key: String, feedID: UUID) -> String {
        "\(feedID.uuidString)|\(key)"
    }

    func resolveRefreshIdentity(in realm: Realm, key: String, legacyKey: String) throws -> FeedEntry? {
        precondition(self.realm == nil)
        guard let feedID else { throw ReaderContentIdentityError.conflictingURL }
        let scopedKey = Self.scopedRefreshKey(key, feedID: feedID)
        if let scoped = realm.object(ofType: FeedEntry.self, forPrimaryKey: scopedKey) {
            guard scoped.feedID == feedID, matchesFeedIdentity(scoped) else {
                throw ReaderContentIdentityError.conflictingURL
            }
            compoundKey = scopedKey
            return scoped
        }
        let primary = realm.object(ofType: FeedEntry.self, forPrimaryKey: key)
        if let primary, primary.feedID == feedID {
            guard matchesFeedIdentity(primary) else { throw ReaderContentIdentityError.conflictingURL }
            compoundKey = key
            return primary
        }
        if let legacy = realm.object(ofType: FeedEntry.self, forPrimaryKey: legacyKey),
           legacy.feedID == feedID, matchesFeedIdentity(legacy) {
            compoundKey = legacyKey
            return legacy
        }
        compoundKey = primary == nil ? key : scopedKey
        return nil
    }

    func preserveReaderState(from incumbent: FeedEntry) {
        createdAt = incumbent.createdAt
        explicitlyModifiedAt = incumbent.explicitlyModifiedAt
        if content == nil { content = incumbent.content }
        retainedLegacyReaderModeOfferHidden = incumbent.retainedLegacyReaderModeOfferHidden
        isTitlePrefixOfContent = incumbent.isTitlePrefixOfContent
        isPhysicalMedia = incumbent.isPhysicalMedia
        autoOpenMediaPlayer = incumbent.autoOpenMediaPlayer
        primaryMediaIdentity = incumbent.primaryMediaIdentity
        primaryMediaSourceURL = incumbent.primaryMediaSourceURL
        primaryMediaKindRawValue = incumbent.primaryMediaKindRawValue
        primaryMediaDuration = incumbent.primaryMediaDuration
        primaryMediaLastPlaybackTime = incumbent.primaryMediaLastPlaybackTime
        offlineMediaID = incumbent.offlineMediaID
    }

    func matchesFeedIdentity(_ row: FeedEntry) -> Bool {
        guard url.absoluteString.utf8.elementsEqual(row.url.absoluteString.utf8) else { return false }
        guard url.canUseHTMLForReaderContentKey, content != row.content else { return true }
        // The same HTML may have been compressed by a different OS version.
        guard let html, let stored = row.html else { return false }
        return html.utf8.elementsEqual(stored.utf8)
    }
}

private func filterEntriesToPersist(entries: [FeedEntry], existingEntriesDict: [String: FeedEntry]) -> [FeedEntry] {
    entries.filter { entry in
        guard let existing = existingEntriesDict[entry.compoundKey] else { return true }
        return entry.objectSchema.properties.contains { property in
            switch property.name {
            case "createdAt", "modifiedAt":
                return false
            case "voiceAudioURLs":
                return !entry.voiceAudioURLs.elementsEqual(existing.voiceAudioURLs) {
                    $0.absoluteString.utf8.elementsEqual($1.absoluteString.utf8)
                }
            default:
                return entry[property.name] as? NSObject != existing[property.name] as? NSObject
            }
        }
    }
}

struct FeedMirrorMetadata: Codable, Sendable {
    let title: String
    let author: String
    let imageURL: URL?

    init(entry: FeedEntry?) {
        title = entry?.title ?? ""
        author = entry?.author ?? ""
        imageURL = entry?.imageUrl
    }

    func matches(_ entry: FeedEntry) -> Bool {
        title.utf8.elementsEqual(entry.title.utf8) && author.utf8.elementsEqual(entry.author.utf8)
            && imageURL == entry.imageUrl
    }

    func assign(to entry: FeedEntry) {
        entry.title = title
        entry.author = author
        entry.imageUrl = imageURL
    }
}

struct FeedEntryPayload: Sendable {
    let sourceKey: String
    let previous: FeedMirrorMetadata
    let pendingMetadata: FeedMirrorMetadata?
    fileprivate let sourceRow: UInt64?
    fileprivate let sourceModifiedAt: Date
    let url: URL
    let title: String
    let author: String
    let imageUrl: URL?
    let sourceIconURL: URL?
    let publicationDate: Date?
    let readerContentKindRawValue: String
    let feedEntryCollectionKey: String?
    let feedEntryCollectionScheme: String?
    let feedEntryCollectionTerm: String?
    let feedEntryCollectionTitle: String?
    let content: Data?
    let containsFullContent: Bool
    let voiceFrameUrl: URL?
    let voiceAudioURL: URL?
    let voiceAudioURLs: [URL]
    let audioSubtitlesURL: URL?
    let audioSubtitlesRoleRawValue: String?
    let redditTranslationsUrl: URL?
    let redditTranslationsTitle: String?

    func isCurrent(in realm: Realm, feedID: UUID) -> Bool {
        guard let sourceRow, let entry = realm.object(ofType: FeedEntry.self, forPrimaryKey: sourceKey) else {
            return false
        }
        return feedRefreshRowKey(entry) == sourceRow && !entry.isDeleted && entry.feedID == feedID
            && entry.modifiedAt == sourceModifiedAt && entry.content == content
            && (pendingMetadata == nil || previous.matches(entry))
            && entry.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
    }

    init(entry: FeedEntry, containsFullContent: Bool, previous: FeedMirrorMetadata = FeedMirrorMetadata(entry: nil),
         pendingMetadata: FeedMirrorMetadata? = nil) {
        self.previous = previous
        self.pendingMetadata = pendingMetadata
        sourceKey = entry.compoundKey
        sourceRow = entry.realm == nil ? nil : feedRefreshRowKey(entry)
        sourceModifiedAt = entry.modifiedAt
        self.containsFullContent = containsFullContent
        url = entry.url
        let metadata = pendingMetadata ?? FeedMirrorMetadata(entry: entry)
        title = metadata.title
        author = metadata.author
        imageUrl = metadata.imageURL
        sourceIconURL = entry.sourceIconURL
        publicationDate = entry.publicationDate
        readerContentKindRawValue = entry.readerContentKindRawValue
        feedEntryCollectionKey = entry.feedEntryCollectionKey
        feedEntryCollectionScheme = entry.feedEntryCollectionScheme
        feedEntryCollectionTerm = entry.feedEntryCollectionTerm
        feedEntryCollectionTitle = entry.feedEntryCollectionTitle
        content = entry.content
        voiceFrameUrl = entry.voiceFrameUrl
        voiceAudioURLs = entry.resolvedVoiceAudioURLs
        voiceAudioURL = voiceAudioURLs.first
        audioSubtitlesURL = entry.audioSubtitlesURL
        audioSubtitlesRoleRawValue = entry.audioSubtitlesRoleRawValue
            ?? (entry.audioSubtitlesURL != nil ? AudioSubtitlesRole.content.rawValue : nil)
        redditTranslationsUrl = entry.redditTranslationsUrl
        redditTranslationsTitle = entry.redditTranslationsTitle
    }
}

/// Feed metadata can change independently of a captured reader body. Missing
/// bodies never revoke a capture, and a summary cannot replace a full article.
/// Callers own the Realm transaction and its final change-metadata refresh.
@discardableResult
func applyFeedBody(
    _ body: Data?,
    containsFullContent: Bool,
    to content: any ReaderContentProtocol
) -> Bool {
    guard let body, !body.isEmpty,
          containsFullContent || !content.rssContainsFullContent else { return false }
    var didChange = false
    if content.content != body || content.htmlContent != nil {
        // Legacy HTML takes precedence when reading. Retire it only when
        // this refresh is authorized to replace the captured body.
        content.htmlContent = nil
        content.content = body
        didChange = true
    }
    if containsFullContent, !content.rssContainsFullContent {
        content.rssContainsFullContent = true
        didChange = true
    }
    return didChange
}

@discardableResult
func applyPayload(
    _ payload: FeedEntryPayload,
    to content: any ReaderContentProtocol,
    previous: FeedMirrorMetadata? = nil,
    metadataOnly: Bool = false
) -> Bool {
    var didChange = false
    let canRefreshTitle = previous.map { content.title.utf8.elementsEqual($0.title.utf8) } ?? true
    if !payload.title.isEmpty, content.title.isEmpty || canRefreshTitle, !content.title.utf8.elementsEqual(payload.title.utf8) {
        content.title = payload.title
        didChange = true
    }
    let canRefreshAuthor = previous.map { content.author.utf8.elementsEqual($0.author.utf8) } ?? true
    if !payload.author.isEmpty, content.author.isEmpty || canRefreshAuthor, !content.author.utf8.elementsEqual(payload.author.utf8) {
        content.author = payload.author
        didChange = true
    }
    if let imageURL = payload.imageUrl, content.imageUrl != imageURL,
       previous == nil || content.imageUrl == nil || content.imageUrl == previous?.imageURL {
        content.imageUrl = imageURL
        didChange = true
    }
    if metadataOnly { return didChange }
    if content.sourceIconURL != payload.sourceIconURL {
        content.sourceIconURL = payload.sourceIconURL
        didChange = true
    }
    if content.publicationDate != payload.publicationDate {
        content.publicationDate = payload.publicationDate
        didChange = true
    }
    if content.readerContentKindRawValue != payload.readerContentKindRawValue {
        content.readerContentKindRawValue = payload.readerContentKindRawValue
        didChange = true
    }
    if content.feedEntryCollectionKey != payload.feedEntryCollectionKey {
        content.feedEntryCollectionKey = payload.feedEntryCollectionKey
        didChange = true
    }
    if content.feedEntryCollectionScheme != payload.feedEntryCollectionScheme {
        content.feedEntryCollectionScheme = payload.feedEntryCollectionScheme
        didChange = true
    }
    if content.feedEntryCollectionTerm != payload.feedEntryCollectionTerm {
        content.feedEntryCollectionTerm = payload.feedEntryCollectionTerm
        didChange = true
    }
    if content.feedEntryCollectionTitle != payload.feedEntryCollectionTitle {
        content.feedEntryCollectionTitle = payload.feedEntryCollectionTitle
        didChange = true
    }
    if applyFeedBody(payload.content, containsFullContent: payload.containsFullContent, to: content) {
        didChange = true
    }
    if content.voiceFrameUrl != payload.voiceFrameUrl {
        content.voiceFrameUrl = payload.voiceFrameUrl
        didChange = true
    }
    if content.voiceAudioURL != payload.voiceAudioURL {
        content.voiceAudioURL = payload.voiceAudioURL
        didChange = true
    }
    let existingVoiceAudioURLs = Array(content.voiceAudioURLs)
    if existingVoiceAudioURLs != payload.voiceAudioURLs {
        content.voiceAudioURLs.removeAll()
        content.voiceAudioURLs.append(objectsIn: payload.voiceAudioURLs)
        didChange = true
    }
    if content.audioSubtitlesURL != payload.audioSubtitlesURL {
        content.audioSubtitlesURL = payload.audioSubtitlesURL
        didChange = true
    }
    if content.audioSubtitlesRoleRawValue != payload.audioSubtitlesRoleRawValue {
        content.audioSubtitlesRoleRawValue = payload.audioSubtitlesRoleRawValue
        didChange = true
    }
    if content.redditTranslationsUrl != payload.redditTranslationsUrl {
        content.redditTranslationsUrl = payload.redditTranslationsUrl
        didChange = true
    }
    if content.redditTranslationsTitle != payload.redditTranslationsTitle {
        content.redditTranslationsTitle = payload.redditTranslationsTitle
        didChange = true
    }
    return didChange
}

// One in-flight transition per feed, outside both synchronized schemas.
// Only needed when the mirror transaction can outlive the source transaction.
@objc(LakeLocalFeedMirrorTransition)
final class LocalFeedMirrorTransition: Object {
    override class func shouldIncludeInDefaultSchema() -> Bool { false }
    @Persisted(primaryKey: true) var feedID: UUID
    @Persisted var generation: UUID
    @Persisted var transition: Data

    // A schema migration can change the actor cache key without replacing
    // the file. Keep durable identity separate from live open admission.
    static func physicalIdentity(for configurations: [Realm.Configuration]) throws -> Data? {
        var keys = [String]()
        for configuration in configurations {
            let key = configuration.encryptionKey.map { Data(SHA256.hash(data: $0)).base64EncodedString() } ?? "plain"
            if let memory = configuration.inMemoryIdentifier {
                keys.append("memory:\(key):\(memory)")
                continue
            }
            guard let url = configuration.fileURL else { return nil }
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
            guard let device = attributes[.systemNumber] as? NSNumber,
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let created = attributes[.creationDate] as? Date else {
                throw RealmBackgroundActorError.realmFileChangedDuringOpen
            }
            keys.append("file:\(key):\(device):\(inode):\(created.timeIntervalSinceReferenceDate.bitPattern)")
        }
        return Data(SHA256.hash(data: try JSONEncoder().encode(keys)))
    }

    static func configuration(for source: Realm.Configuration) -> Realm.Configuration {
        var result = Realm.Configuration()
        result.objectTypes = [LocalFeedMirrorTransition.self]
        result.encryptionKey = source.encryptionKey
        if let memory = source.inMemoryIdentifier {
            result.fileURL = nil
            result.inMemoryIdentifier = memory + ".feed-mirrors-v1"
        } else {
            // Do not try to open a retired account's encrypted receipt with
            // its successor's key if both configurations use the same path.
            let suffix = source.encryptionKey.map { key in
                SHA256.hash(data: key).prefix(16).map { String(format: "%02x", $0) }.joined()
            } ?? "plain"
            result.fileURL = source.fileURL?.appendingPathExtension("feed-mirrors-v1-" + suffix + ".realm")
        }
        return result
    }
}

#if DEBUG
enum FeedMirrorTestHooks {
    @TaskLocal static var afterMirrorCommit: (@Sendable () throws -> Void)?
}
#endif

private struct FeedMirrorTransition: Codable {
    let storage: Data
    let physicalStorage: Data?
    let feedRow: UInt64
    let feedURL: String
    let entryKey: String
    let entryRow: UInt64
    let entryURL: String
    let modifiedAt: Date
    let contentDigest: Data?
    let previous: FeedMirrorMetadata
    let next: FeedMirrorMetadata
    let mirrorRows: [String: UInt64]

    static func configurations(_ owner: FeedFetchOwner) -> [Realm.Configuration] {
        let storage = owner.discoveryStorage
        return [owner.configuration, storage.bookmarkConfiguration, storage.historyConfiguration]
    }

    // Preserve decoding and downgrade compatibility with the first v1 receipts.
    static func storageIdentity(_ owner: FeedFetchOwner) -> Data {
        let keys = configurations(owner).map { RealmBackgroundActor.shared.realmCacheKey(for: $0) }
        return Data(SHA256.hash(data: Data(keys.joined(separator: "\u{0}").utf8)))
    }

    func replay(in source: Realm, owner: FeedFetchOwner) throws -> FeedEntryPayload? {
        if let physicalStorage {
            guard try LocalFeedMirrorTransition.physicalIdentity(for: Self.configurations(owner)) == physicalStorage
            else { return nil }
        } else if storage != Self.storageIdentity(owner) { return nil }
        // Opening the media player can advance modifiedAt without changing
        // the comparison. Capture the live timestamp in the replay payload
        // so subsequent edits during writer admission still cancel the write.
        guard feedRow == owner.feedRowKey, feedURL.utf8.elementsEqual(owner.expectedRSSURL.absoluteString.utf8),
              let entry = source.object(ofType: FeedEntry.self, forPrimaryKey: entryKey),
              !entry.isDeleted, entry.feedID == owner.feedID, feedRefreshRowKey(entry) == entryRow,
              entry.url.absoluteString.utf8.elementsEqual(entryURL.utf8),
              previous.matches(entry), entry.content.map({ Data(SHA256.hash(data: $0)) }) == contentDigest
        else { return nil }
        return FeedEntryPayload(entry: entry, containsFullContent: false, previous: previous, pendingMetadata: next)
    }
}

@RealmBackgroundActor
private func acknowledgeFeedMirror(_ generation: UUID, in recovery: Realm, owner: FeedFetchOwner) async throws {
    try await recovery.asyncWritePreservingOwnership {
        guard let row = recovery.object(ofType: LocalFeedMirrorTransition.self, forPrimaryKey: owner.feedID),
              row.generation == generation else { return }
        recovery.delete(row)
    }
}

@RealmBackgroundActor
private func resumeFeedMirrorIfNeeded(owner: FeedFetchOwner) async throws {
    let config = LocalFeedMirrorTransition.configuration(for: owner.configuration)
    let actor = RealmBackgroundActor.shared
    let recovery: Realm
    if config.inMemoryIdentifier != nil {
        guard let cached = await actor.existingCachedRealm(for: config) else { return }
        recovery = cached
    } else {
        guard let url = config.fileURL, FileManager.default.fileExists(atPath: url.path) else { return }
        recovery = try await actor.cachedRealm(for: config)
    }
    if !recovery.isInWriteTransaction { await recovery.asyncRefresh() }
    let committed = recovery.isInWriteTransaction ? recovery.freeze() : recovery
    guard let row = committed.object(ofType: LocalFeedMirrorTransition.self, forPrimaryKey: owner.feedID) else { return }
    let generation = row.generation
    let transition = try JSONDecoder().decode(FeedMirrorTransition.self, from: row.transition)
    let source = try await actor.cachedRealm(for: owner.configuration, storageAdmission: owner.storageAdmission)
    // A competing actor turn can own a provisional deletion. Never
    // acknowledge a receipt based on a row that could still roll back.
    if !source.isInWriteTransaction { await source.asyncRefresh() }
    let snapshot = source.isInWriteTransaction ? source.freeze() : source
    try checkFeedRefreshIsCurrent(in: snapshot, owner: owner)
    if let payload = try transition.replay(in: snapshot, owner: owner) {
        try await syncRelatedReaderContent(with: payload, sourceRealm: source, owner: owner,
                                           replayRows: transition.mirrorRows)
    }
    // A completed source commit or a changed physical row also retires this
    // receipt. Never delete the transition a successor has since installed.
    try await acknowledgeFeedMirror(generation, in: recovery, owner: owner)
}

@RealmBackgroundActor
fileprivate func syncRelatedReaderContent(
    with payload: FeedEntryPayload, sourceRealm: Realm,
    owner: FeedFetchOwner, replayRows: [String: UInt64]? = nil
) async throws {
    let mirrors = try await ReaderContentLoader.loadAll(
        url: payload.url, skipContentFiles: false, skipFeedEntries: true, storage: owner.discoveryStorage
    )
    if !sourceRealm.isInWriteTransaction { await sourceRealm.asyncRefresh() }
    try checkFeedRefreshIsCurrent(
        in: sourceRealm.isInWriteTransaction ? sourceRealm.freeze() : sourceRealm, owner: owner
    )
    // Write all mirrors sharing a store together. If the source also lives
    // there, advance its comparison values in that same transaction, last.
    typealias Mirror = (object: Object & ReaderContentProtocol,
                        reference: ReaderContentLoader.ContentReference, realm: Realm)
    var targets = [Mirror]()
    var stores = [Realm]()
    for case let object as (Object & ReaderContentProtocol) in mirrors {
        guard !object.isInvalidated, let realm = object.realm,
              let reference = owner.discoveryStorage.reference(for: object) else { continue }
        if let replayRows, replayRows[reference.contentType.className()] != feedRefreshRowKey(object) { continue }
        targets.append((object, reference, realm))
        if realm != sourceRealm && !stores.contains(realm) { stores.append(realm) }
    }
    var outstanding: (realm: Realm, generation: UUID)?
    if replayRows == nil, !stores.isEmpty, let next = payload.pendingMetadata, let row = payload.sourceRow {
        let recovery = try await RealmBackgroundActor.shared.cachedRealm(
            for: LocalFeedMirrorTransition.configuration(for: owner.configuration))
        let generation = UUID()
        try await recovery.asyncWritePreservingOwnership(holdingReadLockIn: sourceRealm) {
            try checkFeedRefreshIsCurrent(in: sourceRealm, owner: owner)
            guard payload.isCurrent(in: sourceRealm, feedID: owner.feedID),
                  recovery.object(ofType: LocalFeedMirrorTransition.self, forPrimaryKey: owner.feedID) == nil
            else { throw CancellationError() }
            var rows = [String: UInt64]()
            for target in targets where !target.object.isInvalidated {
                try target.reference.validateStorage()
                rows[target.reference.contentType.className()] = feedRefreshRowKey(target.object)
            }
            guard let physicalStorage = try LocalFeedMirrorTransition.physicalIdentity(
                for: FeedMirrorTransition.configurations(owner)
            ) else { throw RealmBackgroundActorError.realmFileChangedDuringOpen }
            let transition = FeedMirrorTransition(
                storage: FeedMirrorTransition.storageIdentity(owner), physicalStorage: physicalStorage,
                feedRow: owner.feedRowKey,
                feedURL: owner.expectedRSSURL.absoluteString, entryKey: payload.sourceKey, entryRow: row,
                entryURL: payload.url.absoluteString, modifiedAt: payload.sourceModifiedAt,
                contentDigest: payload.content.map { Data(SHA256.hash(data: $0)) },
                previous: payload.previous, next: next, mirrorRows: rows)
            let record = LocalFeedMirrorTransition()
            record.feedID = owner.feedID
            record.generation = generation
            record.transition = try JSONEncoder().encode(transition)
            recovery.add(record)
        }
        outstanding = (recovery, generation)
    }
    if payload.pendingMetadata != nil || targets.contains(where: { $0.realm == sourceRealm }) {
        stores.append(sourceRealm)
    }
    for realm in stores {
        @RealmBackgroundActor
        func applyMirrors() throws {
            try checkFeedRefreshIsCurrent(in: sourceRealm, owner: owner)
            guard payload.isCurrent(in: sourceRealm, feedID: owner.feedID) else { throw CancellationError() }
            let timestamp = Date()
            for target in targets where target.realm == realm {
                try target.reference.validateStorage()
                let object = target.object
                guard !object.isInvalidated, !object.isDeleted,
                      object.url.absoluteString.utf8.elementsEqual(payload.url.absoluteString.utf8),
                      !payload.url.canUseHTMLForReaderContentKey || object.content == payload.content else { continue }
                if applyPayload(payload, to: object, previous: payload.previous, metadataOnly: replayRows != nil) {
                    try object.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
                }
            }
            if realm == sourceRealm, let metadata = payload.pendingMetadata {
                guard let entry = realm.object(ofType: FeedEntry.self, forPrimaryKey: payload.sourceKey)
                else { throw CancellationError() }
                metadata.assign(to: entry)
                try entry.refreshChangeMetadataThrowing(explicitlyModified: false, at: timestamp)
            }
            try checkFeedRefreshIsCurrent(in: sourceRealm, owner: owner)
        }
        if realm == sourceRealm {
            try await realm.asyncWritePreservingOwnership { try applyMirrors() }
        } else {
            try await realm.asyncWritePreservingOwnership(holdingReadLockIn: sourceRealm) { try applyMirrors() }
#if DEBUG
            if outstanding != nil { try FeedMirrorTestHooks.afterMirrorCommit?() }
#endif
        }
    }
    if let outstanding {
        try await acknowledgeFeedMirror(outstanding.generation, in: outstanding.realm, owner: owner)
    }
}

extension FeedEntry: SyncSkippablePropertiesModel {
    public func skipSyncingProperties() -> Set<String>? {
        ["retainedLegacyReaderModeOfferHidden"]
    }
}

fileprivate func cleanRssData(_ rssData: Data) -> Data {
    guard let rssString = String(data: rssData, encoding: .utf8) else { return rssData }
    let cleanedString = rssString.replacingOccurrences(of: "<前編>", with: "&lt;前編&gt;")
    return cleanedString.data(using: .utf8) ?? rssData
}
