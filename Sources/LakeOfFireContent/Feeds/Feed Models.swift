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
    /// Historical local UI bytes, separate from the current no-op protocol API.
    @Persisted public var retainedLegacyReaderModeOfferHidden = false

    public override class func propertiesMapping() -> [String: String] {
        ["retainedLegacyReaderModeOfferHidden": "isReaderModeOfferHidden"]
    }

    @Persisted(primaryKey: true) public var compoundKey = ""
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
    
    /// The import writer needs the display image without starting a second,
    /// independently committing feed-cache write.
    @RealmBackgroundActor
    func importImageURLWithoutCaching() -> URL? {
        if let imageUrl { return imageUrl }
        guard extractImageFromContent, let html else { return nil }
        return Self.imageURLExtractedFromContent(htmlContent: html)
    }

    @MainActor
    public func imageURLToDisplay() async throws -> URL? {
        if let imageUrl {
            return imageUrl
        }
        guard let configuration = realm?.configuration else { return nil }
        let compoundKey = compoundKey
        return try await { @FeedEntryActor () -> URL? in
            let realm = try await Realm.open(configuration: configuration)
            guard let feedEntry = realm.object(ofType: FeedEntry.self, forPrimaryKey: compoundKey),
                  !feedEntry.isDeleted else { return nil }
            if feedEntry.extractImageFromContent {
                let legacyHTMLContent = feedEntry.htmlContent
                let ref = compoundKey
                let existingImageURL = feedEntry.imageUrl
                if let html = Self.contentToHTML(
                    legacyHTMLContent: legacyHTMLContent,
                    content: feedEntry.content
                ), let url = Self.imageURLExtractedFromContent(
                    htmlContent: html
                ), existingImageURL != url {
                    try await { @RealmBackgroundActor in
                        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
                        try await realm.asyncWritePreservingOwnership {
                            guard let entry = realm.object(ofType: FeedEntry.self, forPrimaryKey: ref),
                                  !entry.isDeleted, entry.imageUrl == existingImageURL else { return }
                            entry.imageUrl = url
                            try entry.refreshChangeMetadataThrowing(explicitlyModified: true)
                        }
                    }()
                    return url
                }
                return nil
            }
            return nil
        }()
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
    static func imageURLExtractedFromContent(htmlContent: String) -> URL? {
        guard let doc = try? SwiftSoup.parse(htmlContent) else { return nil }
        doc.outputSettings().prettyPrint(pretty: false)
        do {
            let threshold: Float = 0.3
            
            let imageElements: [Element] = try Array(doc.getElementsByTag("img"))
            let filteredImageElements: [Element] = imageElements.filter({ (imageTag: Element) -> Bool in
                if let src: String = try? imageTag.attr("src"), src.contains("doubleclick.net") {
                    return false
                }
                
                do {
                    let height: Float? = try Float(imageTag.attr("height")),
                        width: Float? = try Float(imageTag.attr("width"))
                    if let width: Float = width, let height: Float = height {
                        return Float(height / width) > threshold
                    } else {
                        return (height ?? 1.0) / (width ?? 1.0) > threshold
                    }
                } catch {
                    return true
                }
            })
            let imageElement: Element? = filteredImageElements.first
            var imageUrlOptional: String? = try imageElement?.attr("src")
            
            // Match images without width or height specified if we can't find an ideal image before.
            if imageUrlOptional == nil {
                imageUrlOptional = try doc.getElementsByTag("img").filter({ imageTag -> Bool in
                    if let src = try? imageTag.attr("src"), src.contains("doubleclick.net") {
                        return false
                    }
                    
                    do {
                        let height = try Float(imageTag.attr("height")),
                            width = try Float(imageTag.attr("width"))
                        return height != nil || width != nil
                    } catch {
                        return true
                    }
                }).first?.attr("src")
            }
            
            // Match YouTube links for thumbnails.
            if imageUrlOptional == nil {
                imageUrlOptional = try doc.getElementsByTag("iframe").compactMap({ iframeTag -> String? in
                    if let src = try? iframeTag.attr("src"),
                       src.hasPrefix("https://www.youtube.com"),
                       let components = URLComponents(string: src),
                       let youtubeId = components.percentEncodedPath.split(separator: "/").last {
                        return "https://img.youtube.com/vi/\(youtubeId)/0.jpg"
                    }
                    return nil
                }).first
            }
            if let imageUrl = imageUrlOptional {
                return URL(string: imageUrl)
            }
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
        // An empty URI reference names the base document itself. Resolve it
        // explicitly rather than relying on Foundation's empty-relative-URL
        // behavior. An absent href is filtered before resolution.
        if reference.isEmpty { return baseURL?.absoluteURL }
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

internal struct ParsedFeedEntryCollection: Equatable {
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

internal func parseManabiAtomCollections(from data: Data) -> [ParsedFeedEntryCollection] {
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

var makeFeedSessionOverrideForTesting: (() -> URLSession)?

fileprivate func makeFeedSession() -> URLSession {
    if let makeFeedSessionOverrideForTesting {
        return makeFeedSessionOverrideForTesting()
    }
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

    // An unsupported HEAD describes an error representation, not the feed.
    let isPartialHead = headHTTPResponse.statusCode == 206
        || headHTTPResponse.value(forHTTPHeaderField: "Content-Range") != nil
    let headMetadata = !isPartialHead && isSuccessfulFeedRefreshStatus(headHTTPResponse.statusCode)
        ? feedFetchMetadata(from: headHTTPResponse)
        : FeedFetchMetadata(etag: nil, lastModifiedAt: nil)
    if shouldLogNiponica {
        logNiponica(
            "stage=feedFetch.http.head rssURL=\(rssUrl.absoluteString) status=\(headHTTPResponse.statusCode) contentType=\(headHTTPResponse.value(forHTTPHeaderField: "Content-Type") ?? "nil") contentLength=\(headHTTPResponse.value(forHTTPHeaderField: "Content-Length") ?? "nil") etag=\(headMetadata.etag ?? "nil") lastModifiedAt=\(headMetadata.lastModifiedAt?.description ?? "nil")"
        )
    }
    switch isPartialHead ? 206 : headHTTPResponse.statusCode {
    case 405, 501, 206:
        // An unsupported or partial HEAD cannot validate a complete body.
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

    // Only validators from the response that delivered the body describe
    // the stored entries. A HEAD may describe a different revision.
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
    case 200..<300:
        // A partial response can contain parseable XML but cannot establish
        // membership for orphan deletion or advance the feed's validators.
        guard getHTTPResponse.statusCode != 206 else {
            throw FeedError.downloadFailed
        }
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
    let rowKey: UInt64?
}

// Feed's stored UUID shadows ObjectKeyIdentifiable.id on the concrete type.
// The protocol witness supplies Realm's physical row key for managed and
// frozen objects, so a same-UUID delete/recreate cannot adopt an old fetch.
fileprivate func feedRefreshRowKey<T: ObjectKeyIdentifiable>(_ object: T) -> UInt64 { object.id }

final class FeedRefreshRegistry: @unchecked Sendable {
    static let shared = FeedRefreshRegistry()

    private let lock = NSLock()
    private var currentGenerationByFeedID = [UUID: UUID]()

    func begin(feedID: UUID, rowKey: UInt64? = nil) -> FeedRefreshLease {
        let lease = FeedRefreshLease(feedID: feedID, generation: UUID(), rowKey: rowKey)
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

/// Preserves pre-commit `FeedEntry` metadata baselines across failed mirror sync
/// attempts so replaying an unchanged feed entry still refreshes stale
/// `Bookmark`/`HistoryRecord` mirrors without overwriting user edits.
final class FeedPendingMirrorBaselineStore: @unchecked Sendable {
    static let shared = FeedPendingMirrorBaselineStore()

    private struct Key: Hashable {
        let storageIdentity: String
        let feedID: UUID
        let compoundKey: String
    }

    private struct PendingEntry {
        let baseline: FeedMirrorMetadata
        let allowsUnmodifiedMirrorRecovery: Bool
        var latestLeaseGeneration: UUID
    }

    private let lock = NSLock()
    private var entries = [Key: PendingEntry]()

    func resolveAndTrack(
        payloads: [FeedEntryPayload],
        storageIdentity: String,
        feedID: UUID,
        hadUnsettledRefresh: Bool,
        lease: FeedRefreshLease
    ) -> [FeedEntryPayload] {
        lock.lock()
        defer { lock.unlock() }
        return payloads.map { payload in
            var tracked = payload
            let key = Key(
                storageIdentity: storageIdentity,
                feedID: feedID,
                compoundKey: payload.sourceKey
            )
            if var existing = entries[key] {
                existing.latestLeaseGeneration = lease.generation
                entries[key] = existing
                tracked.previous = existing.baseline
                tracked.allowsUnmodifiedMirrorRecovery = existing.allowsUnmodifiedMirrorRecovery
            } else {
                let allowsRecovery = hadUnsettledRefresh && payload.hadExistingEntry
                entries[key] = PendingEntry(
                    baseline: payload.previous,
                    allowsUnmodifiedMirrorRecovery: allowsRecovery,
                    latestLeaseGeneration: lease.generation
                )
                tracked.allowsUnmodifiedMirrorRecovery = allowsRecovery
            }
            return tracked
        }
    }

    func clear(
        storageIdentity: String,
        feedID: UUID,
        compoundKey: String,
        lease: FeedRefreshLease
    ) {
        lock.lock()
        defer { lock.unlock() }
        let key = Key(
            storageIdentity: storageIdentity,
            feedID: feedID,
            compoundKey: compoundKey
        )
        guard entries[key]?.latestLeaseGeneration == lease.generation,
              FeedRefreshRegistry.shared.isCurrent(lease) else {
            return
        }
        entries.removeValue(forKey: key)
    }

    func clearAll(
        storageIdentity: String,
        feedID: UUID,
        lease: FeedRefreshLease
    ) {
        lock.lock()
        defer { lock.unlock() }
        guard FeedRefreshRegistry.shared.isCurrent(lease) else { return }
        entries = entries.filter { key, _ in
            !(key.storageIdentity == storageIdentity
                && key.feedID == feedID)
        }
    }

    func reset() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}

/// Realm-free value snapshot of one parsed RSS item. FeedKit models stay on
/// the parser callback executor; these immutable values cross into Realm.
private struct RSSFeedEntrySnapshot: Sendable {
    let compoundKey: String
    let url: URL
    let title: String
    let author: String
    let imageURL: URL?
    let publicationDate: Date?
    let content: Data?
    let audioSubtitlesURL: URL?
    let audioSubtitlesRoleRawValue: String?

    init?(item: RSSFeedItem, documentURL: URL) {
        guard let link = item.link?.trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty,
              let resolvedURL = URL(string: link, relativeTo: documentURL)?.absoluteURL
                ?? link.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)
                    .flatMap({ URL(string: $0, relativeTo: documentURL)?.absoluteURL }),
              isUsableFeedArticleURL(resolvedURL) else { return nil }

        let url = rssReadingURL(resolvedURL)
        let imageURL = rssImageURL(for: item, documentURL: documentURL)
        let rawContent = item.content?.contentEncoded ?? item.description
        let subtitlesURL = resolveRSSItemURL(
            item.media?.mediaSubTitle?.attributes?.href, documentURL: documentURL, allowLegacyEscaping: true
        )

        var title = item.title
        if let unescapedTitle = item.title?.unescapeHTML(), unescapedTitle.contains("<"),
           let document = try? SwiftSoup.parse(unescapedTitle) {
            do {
                document.outputSettings().prettyPrint(pretty: false)
                try collapseRubyTags(doc: document, restrictToReaderContentElement: false)
                title = try document.text()
            } catch { }
        }
        title = title?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let compoundKey = FeedEntry.makePrimaryKey(url: url, html: rawContent) else { return nil }
        self.compoundKey = compoundKey
        self.url = url
        self.title = title ?? ""
        author = item.author ?? ""
        self.imageURL = imageURL
        publicationDate = item.pubDate ?? item.dublinCore?.dcDate
        content = rawContent?.readerContentData
        audioSubtitlesURL = subtitlesURL
        audioSubtitlesRoleRawValue = subtitlesURL != nil ? AudioSubtitlesRole.content.rawValue : nil
    }

    func makeEntry(feedID: UUID, iconURL: URL, contentKind: ReaderContentKind) -> FeedEntry {
        let entry = FeedEntry()
        entry.compoundKey = compoundKey
        entry.feedID = feedID
        entry.url = url
        entry.title = title
        entry.author = author
        entry.imageUrl = imageURL
        entry.sourceIconURL = iconURL
        entry.publicationDate = publicationDate
        entry.content = content
        entry.readerContentKindRawValue = contentKind.rawValue
        entry.audioSubtitlesURL = audioSubtitlesURL
        entry.audioSubtitlesRoleRawValue = audioSubtitlesRoleRawValue
        return entry
    }


}

@RealmBackgroundActor
var rssFeedPersistBatchGateForTesting: (@Sendable (Int) async -> Void)? = nil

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
        expectedRSSURL: URL,
        refreshLease: FeedRefreshLease,
        realmConfiguration: Realm.Configuration,
        storage: ReaderContentLoader.DiscoveryStorage? = nil
    ) async throws -> Bool {
        let feedID = id
        let storage = storage ?? .forFeed(configuration: realmConfiguration)
        return try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                for: realmConfiguration,
                storageAdmission: storage.feedAdmission
            )
            await realm.asyncRefresh()
            return try await realm.asyncWritePreservingOwnership {
                let feed = try requireOwnedFeed(
                    in: realm,
                    feedID: feedID,
                    storage: storage,
                    expectedRSSURL: expectedRSSURL,
                    refreshLease: refreshLease
                )
                if let expectedValidators {
                    guard feed.lastFetchedRSSURL == expectedRSSURL,
                          expectedValidators.etag?.isEmpty == false || expectedValidators.lastModifiedAt != nil,
                          feed.lastFetchedETag == expectedValidators.etag,
                          feed.lastFetchedModifiedAt == expectedValidators.lastModifiedAt,
                          !realm.objects(FeedEntry.self).where({ $0.feedID == feedID && !$0.isDeleted }).isEmpty else {
                        return false
                    }
                }
                feed.lastFetchedRSSURL = expectedRSSURL
                feed.lastRefreshedEntriesAt = Date()
                feed.lastFetchedETag = replacesValidators ? metadata.etag : metadata.etag ?? feed.lastFetchedETag
                feed.lastFetchedModifiedAt = replacesValidators ? metadata.lastModifiedAt : metadata.lastModifiedAt ?? feed.lastFetchedModifiedAt
                return true
            }
        }()
    }

    @MainActor
    private func persist(
        snapshots: [RSSFeedEntrySnapshot],
        expectedRSSURL: URL,
        refreshLease: FeedRefreshLease,
        realmConfiguration: Realm.Configuration,
        deleteOrphans: Bool,
        storage: ReaderContentLoader.DiscoveryStorage? = nil
    ) async throws {
        let feedID = id
        let iconUrl = iconUrl
        let entryContentKind = entryContentKind
        let containsFullContent = rssContainsFullContent
        let storage = storage ?? .forFeed(configuration: realmConfiguration)
        try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                for: realmConfiguration,
                storageAdmission: storage.feedAdmission
            )
            let batchSize = 128
            var didCommitAnyBatch = false
            var hadUnsettledRefresh = false
            var mirroredEntries = [FeedEntryPayload]()
            let storageIdentity = storage.feedAdmission.scopeIdentity
            await realm.asyncRefresh()
            try requireOwnedFeed(
                in: realm, feedID: feedID, storage: storage,
                expectedRSSURL: expectedRSSURL, refreshLease: refreshLease
            )
            // Every chunk must compare against the same pre-write membership.
            // A live read for a later chunk could recreate a row deleted during
            // an earlier commit. A frozen read keeps entry allocation bounded.
            let initial = snapshots.count > batchSize ? realm.freeze() : realm
            var orphanCandidates = deleteOrphans
                ? FeedEntryRefreshBatch.orphanCandidates(for: feedID, in: initial) : [:]
            var unique = [RSSFeedEntrySnapshot]()
            var indices = [String: Int]()
            for item in snapshots {
                try Task.checkCancellation()
                if let index = indices[item.compoundKey] {
                    let prior = unique[index]
                    guard prior.url.absoluteString.utf8.elementsEqual(item.url.absoluteString.utf8),
                          !item.url.canUseHTMLForReaderContentKey || prior.content == item.content else {
                        throw ReaderContentIdentityError.conflictingURL
                    }
                    unique[index] = item
                } else {
                    indices[item.compoundKey] = unique.count
                    unique.append(item)
                }
            }
            for start in stride(from: 0, to: unique.count, by: batchSize) {
                let end = min(start + batchSize, unique.count)
                let entries = unique[start..<end].map {
                    $0.makeEntry(feedID: feedID, iconURL: iconUrl, contentKind: entryContentKind)
                }
                let batch = FeedEntryRefreshBatch(entries: entries, feedID: feedID, deleteOrphans: false, in: initial)
                let (payloads, batchHadUnsettledRefresh) = try await realm.asyncWritePreservingOwnership {
                    let feed = try requireOwnedFeed(
                        in: realm, feedID: feedID, storage: storage,
                        expectedRSSURL: expectedRSSURL, refreshLease: refreshLease
                    )
                    let batchHadUnsettledRefresh = !didCommitAnyBatch ? (feed.lastRefreshedEntriesAt == nil) : hadUnsettledRefresh
                    if !didCommitAnyBatch { feed.retireFetchMetadata() }
                    let payloads = try batch.persist(in: realm, containsFullContent: containsFullContent)
                    return (payloads, batchHadUnsettledRefresh)
                }
                if !didCommitAnyBatch {
                    hadUnsettledRefresh = batchHadUnsettledRefresh
                }
                let trackedPayloads = FeedPendingMirrorBaselineStore.shared.resolveAndTrack(
                    payloads: payloads,
                    storageIdentity: storageIdentity,
                    feedID: feedID,
                    hadUnsettledRefresh: hadUnsettledRefresh,
                    lease: refreshLease
                )
                mirroredEntries.append(contentsOf: trackedPayloads)
                if deleteOrphans {
                    batch.removeRetainedKeys(from: &orphanCandidates)
                }
                didCommitAnyBatch = true
                if end < unique.count {
                    await rssFeedPersistBatchGateForTesting?(end)
                    await Task.yield()
                }
            }

            // An empty or malformed body also has to retire stale validators.
            if !didCommitAnyBatch {
                await realm.asyncRefresh()
                try await realm.asyncWritePreservingOwnership {
                    let feed = try requireOwnedFeed(
                        in: realm,
                        feedID: feedID,
                        storage: storage,
                        expectedRSSURL: expectedRSSURL,
                        refreshLease: refreshLease
                    )
                    feed.retireFetchMetadata()
                }
            }

            // Preserve all old entries until the incoming snapshot is complete.
            let orphanTimestamp = Date()
            let remaining = Array(orphanCandidates)
            for start in stride(from: 0, to: remaining.count, by: batchSize) {
                let candidates = remaining[start..<min(start + batchSize, remaining.count)]
                try await realm.asyncWritePreservingOwnership {
                    let feed = try requireOwnedFeed(
                        in: realm, feedID: feedID, storage: storage,
                        expectedRSSURL: expectedRSSURL, refreshLease: refreshLease
                    )
                    guard feed.deleteOrphans else { return }
                    try FeedEntryRefreshBatch.pruneOrphans(candidates, for: feedID, in: realm, at: orphanTimestamp)
                }
                await Task.yield()
            }

            for payload in mirroredEntries {
                try await syncRelatedReaderContent(
                    with: payload,
                    sourceRealm: realm,
                    storage: storage,
                    expectedRSSURL: expectedRSSURL,
                    refreshLease: refreshLease
                )
                FeedPendingMirrorBaselineStore.shared.clear(
                    storageIdentity: storageIdentity,
                    feedID: feedID,
                    compoundKey: payload.sourceKey,
                    lease: refreshLease
                )
            }
            FeedPendingMirrorBaselineStore.shared.clearAll(
                storageIdentity: storageIdentity,
                feedID: feedID,
                lease: refreshLease
            )
        }()
    }
    
    @MainActor
    fileprivate func persist(
        atomItems: [AtomFeedEntry],
        collections: [ParsedFeedEntryCollection],
        expectedRSSURL: URL,
        refreshLease: FeedRefreshLease,
        realmConfiguration: Realm.Configuration,
        deleteOrphans: Bool,
        storage: ReaderContentLoader.DiscoveryStorage? = nil
    ) async throws -> Bool {
        let feedID = id
        let sourceIconURL = iconUrl
        let entryContentKind = entryContentKind
        let containsFullContent = rssContainsFullContent
        let storage = storage ?? .forFeed(configuration: realmConfiguration)
        return try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(
                for: realmConfiguration,
                storageAdmission: storage.feedAdmission
            )
            await realm.asyncRefresh()
            try requireOwnedFeed(
                in: realm,
                feedID: feedID,
                storage: storage,
                expectedRSSURL: expectedRSSURL,
                refreshLease: refreshLease
            )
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
            let canPrune = deleteOrphans && feedEntries.count == atomItems.count
            let batch = FeedEntryRefreshBatch(entries: feedEntries, feedID: feedID, deleteOrphans: canPrune, in: realm)
            await realm.asyncRefresh()
            try requireOwnedFeed(
                in: realm,
                feedID: feedID,
                storage: storage,
                expectedRSSURL: expectedRSSURL,
                refreshLease: refreshLease
            )
            let storageIdentity = storage.feedAdmission.scopeIdentity
            let (payloads, hadUnsettledRefresh) = try await realm.asyncWritePreservingOwnership {
                let feed = try requireOwnedFeed(
                    in: realm, feedID: feedID, storage: storage,
                    expectedRSSURL: expectedRSSURL, refreshLease: refreshLease
                )
                let hadUnsettledRefresh = feed.lastRefreshedEntriesAt == nil
                feed.retireFetchMetadata()
                try collectionBatch.persist(collectionObjects, deleteOrphans: canPrune && feed.deleteOrphans, in: realm)
                let payloads = try batch.persist(
                    in: realm, containsFullContent: containsFullContent, allowsPruning: feed.deleteOrphans
                )
                return (payloads, hadUnsettledRefresh)
            }
            let trackedPayloads = FeedPendingMirrorBaselineStore.shared.resolveAndTrack(
                payloads: payloads,
                storageIdentity: storageIdentity,
                feedID: feedID,
                hadUnsettledRefresh: hadUnsettledRefresh,
                lease: refreshLease
            )
            for payload in trackedPayloads {
                try await syncRelatedReaderContent(
                    with: payload,
                    sourceRealm: realm,
                    storage: storage,
                    expectedRSSURL: expectedRSSURL,
                    refreshLease: refreshLease
                )
                FeedPendingMirrorBaselineStore.shared.clear(
                    storageIdentity: storageIdentity,
                    feedID: feedID,
                    compoundKey: payload.sourceKey,
                    lease: refreshLease
                )
            }
            FeedPendingMirrorBaselineStore.shared.clearAll(
                storageIdentity: storageIdentity,
                feedID: feedID,
                lease: refreshLease
            )
            return feedEntries.count == atomItems.count
        }()
    }
    
    @MainActor
    func fetch(realmConfiguration: Realm.Configuration) async throws {
        guard !isInvalidated, realm != nil else { throw CancellationError() }
        let requestedRSSURL = rssUrl
        let refreshLease = FeedRefreshRegistry.shared.begin(feedID: id, rowKey: feedRefreshRowKey(self))
        defer { FeedRefreshRegistry.shared.end(refreshLease) }
        let capturedStorage = ReaderContentLoader.DiscoveryStorage.forFeed(configuration: realmConfiguration)
        func checkRequestIsCurrent() throws {
            try Task.checkCancellation()
            try capturedStorage.validate(includeFeed: true)
            guard !isInvalidated,
                  !isDeleted,
                  rssUrl == requestedRSSURL,
                  FeedRefreshRegistry.shared.isCurrent(refreshLease) else {
                throw CancellationError()
            }
        }
        let shouldLogNiponica = title.localizedCaseInsensitiveContains("niponica")
            || isNiponicaFeedURL(requestedRSSURL)
        if shouldLogNiponica {
            logNiponica(
                "stage=feed.fetch.begin feedID=\(id.uuidString) title=\(title) rssURL=\(rssUrl.absoluteString) lastViewedAt=\(lastViewedAt?.description ?? "nil") lastRefreshedEntriesAt=\(lastRefreshedEntriesAt?.description ?? "nil") lastFetchedModifiedAt=\(lastFetchedModifiedAt?.description ?? "nil") lastFetchedETag=\(lastFetchedETag ?? "nil")"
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
                    "stage=feed.fetch.error feedID=\(id.uuidString) title=\(title) rssURL=\(rssUrl.absoluteString) phase=http error=\(String(describing: error)) localized=\(error.localizedDescription)"
                )
            }
            throw error
        }
        try checkRequestIsCurrent()
        if case .notModified(let metadata) = fetchResult {
            if try await persistFetchMetadata(
                metadata, expectedValidators: requestedValidators,
                expectedRSSURL: requestedRSSURL, refreshLease: refreshLease,
                realmConfiguration: realmConfiguration,
                storage: capturedStorage
            ) { return }
            // A validator can outlive a purged/failed local feed cache. Retry
            // once without conditions and require a response body rather than
            // accepting a second 304 that would leave the feed permanently
            // empty.
            fetchResult = try await getRssData(
                rssUrl: requestedRSSURL,
                lastFetchedETag: nil,
                lastFetchedModifiedAt: nil,
                allowNotModified: false
            )
            try checkRequestIsCurrent()
        }
        switch fetchResult {
        case .notModified:
            throw FeedError.downloadFailed
        case .fetched(var rssData, let documentURL, let metadata):
            if shouldLogNiponica {
                logNiponica(
                    "stage=feed.fetch.fetched feedID=\(id.uuidString) title=\(title) rssURL=\(rssUrl.absoluteString) bytes=\(rssData.count) etag=\(metadata.etag ?? "nil") lastModifiedAt=\(metadata.lastModifiedAt?.description ?? "nil")"
                )
            }
            rssData = cleanRssData(rssData)
            let atomCollections = parseManabiAtomCollections(from: rssData)
            if shouldLogNiponica {
                logNiponica(
                    "stage=feed.fetch.preParse feedID=\(id.uuidString) title=\(title) rssURL=\(rssUrl.absoluteString) cleanedBytes=\(rssData.count) atomCollections=\(atomCollections.count)"
                )
            }
            let parser = FeedKit.FeedParser(data: rssData)
            let atomDocumentData = rssData
            let feedIDString = id.uuidString
            let feedTitleSnapshot = title
            let feedRSSURLString = requestedRSSURL.absoluteString
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation({ (continuation: CheckedContinuation<(), Error>) in
                parser.parseAsync { parserResult in
                    switch parserResult {
                    case .success(let feed):
                        switch feed {
                        case .rss(let rssFeed):
                            guard let items = rssFeed.items else {
                                if shouldLogNiponica {
                                    logNiponica(
                                        "stage=feed.fetch.parserError feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=rss reason=nilItems"
                                    )
                                }
                                continuation.resume(throwing: FeedError.parserFailed)
                                return
                            }
                            if shouldLogNiponica {
                                logNiponica(
                                    "stage=feed.fetch.parsed feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=rss items=\(items.count)"
                                )
                            }
                            let snapshots = items.reversed().compactMap {
                                RSSFeedEntrySnapshot(item: $0, documentURL: documentURL)
                            }
                            let itemCount = items.count
                            guard itemCount == 0 || !snapshots.isEmpty else {
                                continuation.resume(throwing: FeedError.parserFailed)
                                return
                            }
                            Task { @MainActor in
                                do {
                                    guard !Task.isCancelled, !self.isInvalidated, !self.isDeleted, self.rssUrl == requestedRSSURL,
                                          FeedRefreshRegistry.shared.isCurrent(refreshLease) else {
                                        throw CancellationError()
                                    }
                                    try await self.persist(
                                        snapshots: snapshots,
                                        expectedRSSURL: requestedRSSURL,
                                        refreshLease: refreshLease,
                                        realmConfiguration: realmConfiguration,
                                        // An unidentifiable item may be a previously cached entry.
                                        deleteOrphans: self.deleteOrphans && snapshots.count == itemCount,
                                        storage: capturedStorage
                                    )
                                    guard !Task.isCancelled, !self.isInvalidated, !self.isDeleted, self.rssUrl == requestedRSSURL,
                                          FeedRefreshRegistry.shared.isCurrent(refreshLease) else {
                                        throw CancellationError()
                                    }
                                    if snapshots.count == itemCount {
                                        try await self.persistFetchMetadata(
                                            metadata,
                                            replacesValidators: true,
                                            expectedRSSURL: requestedRSSURL,
                                            refreshLease: refreshLease,
                                            realmConfiguration: realmConfiguration,
                                            storage: capturedStorage
                                        )
                                    }
                                    if shouldLogNiponica {
                                        logNiponica(
                                            "stage=feed.fetch.persisted feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=rss items=\(itemCount)"
                                        )
                                    }
                                    continuation.resume(returning: ())
                                } catch {
                                    if shouldLogNiponica {
                                        logNiponica(
                                            "stage=feed.fetch.error feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) phase=persist feedType=rss error=\(String(describing: error)) localized=\(error.localizedDescription)"
                                        )
                                    }
                                    continuation.resume(throwing: error)
                                }
                            }
                            return
                        case .atom(let atomFeed):
                            guard let items = atomFeed.entries else {
                                if shouldLogNiponica {
                                    logNiponica(
                                        "stage=feed.fetch.parserError feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=atom reason=nilEntries collections=\(atomCollections.count)"
                                    )
                                }
                                continuation.resume(throwing: FeedError.parserFailed)
                                return
                            }
                            if shouldLogNiponica {
                                logNiponica(
                                    "stage=feed.fetch.parsed feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=atom entries=\(items.count) collections=\(atomCollections.count)"
                                )
                            }
                            Task { @MainActor in
                                do {
                                    guard !Task.isCancelled, !self.isInvalidated, !self.isDeleted, self.rssUrl == requestedRSSURL,
                                          FeedRefreshRegistry.shared.isCurrent(refreshLease) else {
                                        throw CancellationError()
                                    }
                                    try resolveAtomEntryLinks(items, from: atomDocumentData, documentURL: documentURL)
                                    let complete = try await self.persist(
                                        atomItems: items,
                                        collections: atomCollections,
                                        expectedRSSURL: requestedRSSURL,
                                        refreshLease: refreshLease,
                                        realmConfiguration: realmConfiguration,
                                        deleteOrphans: self.deleteOrphans,
                                        storage: capturedStorage
                                    )
                                    guard !Task.isCancelled, !self.isInvalidated, !self.isDeleted, self.rssUrl == requestedRSSURL,
                                          FeedRefreshRegistry.shared.isCurrent(refreshLease) else {
                                        throw CancellationError()
                                    }
                                    if complete {
                                        try await self.persistFetchMetadata(
                                            metadata,
                                            replacesValidators: true,
                                            expectedRSSURL: requestedRSSURL,
                                            refreshLease: refreshLease,
                                            realmConfiguration: realmConfiguration,
                                            storage: capturedStorage
                                        )
                                    }
                                    if shouldLogNiponica {
                                        logNiponica(
                                            "stage=feed.fetch.persisted feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=atom entries=\(items.count) collections=\(atomCollections.count)"
                                        )
                                    }
                                    continuation.resume(returning: ())
                                } catch {
                                    if shouldLogNiponica {
                                        logNiponica(
                                            "stage=feed.fetch.error feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) phase=persist feedType=atom error=\(String(describing: error)) localized=\(error.localizedDescription)"
                                        )
                                    }
                                    continuation.resume(throwing: error)
                                }
                            }
                            return
                        case .json:
                            if shouldLogNiponica {
                                logNiponica(
                                    "stage=feed.fetch.parserError feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=json reason=unsupported"
                                )
                            }
                            continuation.resume(throwing: FeedError.parserFailed)
                            return
                        }
                    case .failure(let error):
                        if shouldLogNiponica {
                            logNiponica(
                                "stage=feed.fetch.parserError feedID=\(feedIDString) title=\(feedTitleSnapshot) rssURL=\(feedRSSURLString) feedType=unknown reason=parseFailure error=\(String(describing: error))"
                            )
                        }
                        continuation.resume(throwing: FeedError.parserFailed)
                        return
                    }
                }
                })
            } onCancel: {
                // FeedKit's callback creates an unstructured task; revoke its write authority too.
                FeedRefreshRegistry.shared.end(refreshLease)
            }
        }
    }
}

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

    init(entries: [FeedEntry], feedID: UUID, deleteOrphans: Bool, in realm: Realm) {
        self.feedID = feedID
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

    func persist(
        in realm: Realm, containsFullContent: Bool, allowsPruning: Bool = true
    ) throws -> [FeedEntryPayload] {
        precondition(realm.isInWriteTransaction)
        var orphans = orphanCandidates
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
        if allowsPruning && !orphans.isEmpty {
            removeRetainedKeys(from: &orphans)
            try Self.pruneOrphans(orphans, for: feedID, in: realm, at: Date())
        }
        let mirrorMetadata = existing.mapValues { FeedMirrorMetadata(entry: $0) }
        let changes = filterEntriesToPersist(entries: resolved, existingEntriesDict: existing)
        realm.add(changes, update: .modified)
        // A prior attempt may have committed this body but failed to mirror it.
        return try resolved.map { entry in
            guard let stored = realm.object(ofType: FeedEntry.self, forPrimaryKey: entry.compoundKey) else {
                throw CancellationError()
            }
            return FeedEntryPayload(
                entry: stored,
                containsFullContent: containsFullContent,
                previous: mirrorMetadata[entry.compoundKey] ?? FeedMirrorMetadata(entry: nil),
                hadExistingEntry: mirrorMetadata[entry.compoundKey] != nil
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

struct FeedMirrorMetadata: Sendable {
    let title: String
    let author: String
    let imageURL: URL?

    init(entry: FeedEntry?) {
        title = entry?.title ?? ""
        author = entry?.author ?? ""
        imageURL = entry?.imageUrl
    }
}

struct FeedEntryPayload: Sendable {
    let sourceKey: String
    var previous: FeedMirrorMetadata
    let hadExistingEntry: Bool
    var allowsUnmodifiedMirrorRecovery: Bool
    private let sourceRow: UInt64?
    private let sourceModifiedAt: Date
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
            && entry.url.absoluteString.utf8.elementsEqual(url.absoluteString.utf8)
    }

    init(
        entry: FeedEntry,
        containsFullContent: Bool,
        previous: FeedMirrorMetadata = FeedMirrorMetadata(entry: nil),
        hadExistingEntry: Bool = false,
        allowsUnmodifiedMirrorRecovery: Bool = false
    ) {
        self.previous = previous
        self.hadExistingEntry = hadExistingEntry
        self.allowsUnmodifiedMirrorRecovery = allowsUnmodifiedMirrorRecovery
        sourceKey = entry.compoundKey
        sourceRow = entry.realm == nil ? nil : feedRefreshRowKey(entry)
        sourceModifiedAt = entry.modifiedAt
        self.containsFullContent = containsFullContent
        url = entry.url
        title = entry.title
        author = entry.author
        imageUrl = entry.imageUrl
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

@RealmBackgroundActor
func filterEntriesToPersist(realm: Realm, entries: [FeedEntry]) async throws -> [FeedEntry] {
    var existing = [String: FeedEntry]()
    for entry in entries {
        let body = entry.url.canUseHTMLForReaderContentKey ? entry.html : nil
        guard let key = makeReaderContentCompoundKey(url: entry.url, html: body),
              let legacy = legacyReaderContentCompoundKey(url: entry.url, html: body) else { continue }
        if let incumbent = try entry.resolveRefreshIdentity(in: realm, key: key, legacyKey: legacy) {
            entry.preserveReaderState(from: incumbent)
            existing[entry.compoundKey] = incumbent
        }
    }
    return filterEntriesToPersist(entries: entries, existingEntriesDict: existing)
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
    if content.content != body {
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
    previous: FeedMirrorMetadata? = nil
) -> Bool {
    var didChange = false
    let canRefreshTitle = previous.map { content.title.utf8.elementsEqual($0.title.utf8) } ?? true
    if content.title != payload.title, !payload.title.isEmpty, content.title.isEmpty || canRefreshTitle {
        content.title = payload.title
        didChange = true
    }
    let canRefreshAuthor = previous.map { content.author.utf8.elementsEqual($0.author.utf8) } ?? true
    if content.author != payload.author, !payload.author.isEmpty, content.author.isEmpty || canRefreshAuthor {
        content.author = payload.author
        didChange = true
    }
    if let imageURL = payload.imageUrl, content.imageUrl != imageURL,
       previous == nil || content.imageUrl == nil || content.imageUrl == previous?.imageURL {
        content.imageUrl = imageURL
        didChange = true
    }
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

@RealmBackgroundActor
@discardableResult
fileprivate func requireOwnedFeed(
    in realm: Realm,
    feedID: UUID,
    storage: ReaderContentLoader.DiscoveryStorage,
    expectedRSSURL: URL,
    refreshLease: FeedRefreshLease,
    validateAllStores: Bool = false
) throws -> Feed {
    try Task.checkCancellation()
    if validateAllStores {
        try storage.validate(includeFeed: true)
    } else {
        guard storage.feedAdmission.matchesCurrentStorageIdentity({
            RealmBackgroundActor.shared.realmCacheKey(for: storage.feedConfiguration)
        }) else {
            throw CancellationError()
        }
    }
    guard FeedRefreshRegistry.shared.isCurrent(refreshLease),
          let feed = realm.object(ofType: Feed.self, forPrimaryKey: feedID),
          !feed.isDeleted,
          refreshLease.rowKey == nil || refreshLease.rowKey == feedRefreshRowKey(feed),
          feed.rssUrl == expectedRSSURL else {
        throw CancellationError()
    }
    return feed
}

@RealmBackgroundActor
fileprivate func syncRelatedReaderContent(
    with payload: FeedEntryPayload,
    sourceRealm: Realm,
    storage: ReaderContentLoader.DiscoveryStorage,
    expectedRSSURL: URL,
    refreshLease: FeedRefreshLease
) async throws {
    await sourceRealm.asyncRefresh()
    try requireOwnedFeed(
        in: sourceRealm,
        feedID: refreshLease.feedID,
        storage: storage,
        expectedRSSURL: expectedRSSURL,
        refreshLease: refreshLease,
        validateAllStores: true
    )
    let mirrors = try await ReaderContentLoader.loadAll(
        url: payload.url,
        skipFeedEntries: true,
        storage: storage
    )
    let timestamp = Date()
    for case let object as (Object & ReaderContentProtocol) in mirrors {
        guard let realm = object.realm else { continue }
        await sourceRealm.asyncRefresh()
        try await realm.asyncWritePreservingOwnership {
            if sourceRealm != realm { sourceRealm.refresh() }
            try requireOwnedFeed(
                in: sourceRealm,
                feedID: refreshLease.feedID,
                storage: storage,
                expectedRSSURL: expectedRSSURL,
                refreshLease: refreshLease,
                validateAllStores: true
            )
            guard payload.isCurrent(in: sourceRealm, feedID: refreshLease.feedID) else { throw CancellationError() }
            guard !object.isInvalidated, !object.isDeleted,
                  HistoryRecord.canonicalHistoryURL(for: object.url) == HistoryRecord.canonicalHistoryURL(for: payload.url),
                  !payload.url.canUseHTMLForReaderContentKey || object.content == payload.content
            else { return }
            let previous: FeedMirrorMetadata? =
                payload.allowsUnmodifiedMirrorRecovery && object.explicitlyModifiedAt == nil
                ? nil
                : payload.previous
            if applyPayload(payload, to: object, previous: previous) {
                try object.refreshChangeMetadataThrowing(explicitlyModified: true, at: timestamp)
            }
        }
    }
}

fileprivate func cleanRssData(_ rssData: Data) -> Data {
    guard let rssString = String(data: rssData, encoding: .utf8) else { return rssData }
    let cleanedString = rssString.replacingOccurrences(of: "<前編>", with: "&lt;前編&gt;")
    return cleanedString.data(using: .utf8) ?? rssData
}

extension FeedEntry: SyncSkippablePropertiesModel {
    public func skipSyncingProperties() -> Set<String>? {
        ["retainedLegacyReaderModeOfferHidden"]
    }
}
