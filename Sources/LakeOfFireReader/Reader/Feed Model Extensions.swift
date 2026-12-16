import Foundation
import LakeOfFireWeb
import LakeOfFireFiles
import LakeOfFireContentUI
import LakeOfFireContent
import LakeOfFireCore
import RealmSwift
import RealmSwiftGaps

public struct FeedGroupSeenTarget: Hashable, Sendable {
    public let sourceFeedID: UUID
    public let sourceCreatedAt: Date
    public let canonicalFeedURLKey: String

    public init(sourceFeedID: UUID, sourceCreatedAt: Date, canonicalFeedURLKey: String) {
        self.sourceFeedID = sourceFeedID
        self.sourceCreatedAt = sourceCreatedAt
        self.canonicalFeedURLKey = canonicalFeedURLKey
    }
}

public enum FeedGroupSeenIntent: Hashable, Sendable {
    case viewed
    case allEntries

    fileprivate var timestamp: ReferenceWritableKeyPath<Feed, Date?> {
        switch self {
        case .viewed: return \.lastViewedAt
        case .allEntries: return \.lastSeenFeedEntriesAt
        }
    }
}

public struct FeedGroupSeenReceipt: Sendable {
    public let target: FeedGroupSeenTarget
    public let storageIdentity: String
    public let feedIDs: Set<UUID>
    public let intent: FeedGroupSeenIntent
    public let markedAt: Date
}

public enum FeedGroupSeenCommandError: LocalizedError {
    case sourceFeedUnavailable

    public var errorDescription: String? {
        "This feed changed before its seen status could be saved."
    }
}

public enum FeedGroupSeenCommand {
    @RealmBackgroundActor
    public static func perform(
        target: FeedGroupSeenTarget,
        intent: FeedGroupSeenIntent,
        configuration: Realm.Configuration,
        storageAdmission: RealmStorageAdmission,
        markedAt: Date
    ) async throws -> FeedGroupSeenReceipt {
        let actor = RealmBackgroundActor.shared
        let realm = try await actor.cachedRealm(for: configuration, storageAdmission: storageAdmission)
        return try await realm.asyncWritePreservingOwnership {
            try Task.checkCancellation()
            guard storageAdmission.matchesCurrentStorageIdentity({ actor.realmCacheKey(for: configuration) }) else {
                throw RealmBackgroundActorError.realmFileChangedDuringOpen
            }
            guard let source = realm.object(ofType: Feed.self, forPrimaryKey: target.sourceFeedID),
                  !source.isDeleted, !source.isArchived, source.createdAt == target.sourceCreatedAt,
                  source.canonicalFollowingFeedURLKey == target.canonicalFeedURLKey else {
                throw FeedGroupSeenCommandError.sourceFeedUnavailable
            }
            let ids = Set(Feed.activeFeedGroupIDs(canonicalFeedURLKey: target.canonicalFeedURLKey, in: realm))
            let members = realm.objects(Feed.self).where { $0.id.in(ids) }
            let field = intent.timestamp
            // These two fields are device-local. Preserve the same value for
            // each admitted member without generating synchronized changes.
            for member in members where member[keyPath: field].map({ $0 < markedAt }) ?? true {
                member[keyPath: field] = markedAt
            }
            try Task.checkCancellation()
            guard storageAdmission.matchesCurrentStorageIdentity({ actor.realmCacheKey(for: configuration) }) else {
                throw RealmBackgroundActorError.realmFileChangedDuringOpen
            }
            return FeedGroupSeenReceipt(
                target: target, storageIdentity: storageAdmission.scopeIdentity,
                feedIDs: ids, intent: intent, markedAt: markedAt
            )
        }
    }
}

public extension Feed {
    static let automaticEntriesRefreshInterval: TimeInterval = 30 * 60

    @MainActor
    public func fetch() async throws {
        try await fetch(realmConfiguration: ReaderContentLoader.feedEntryRealmConfiguration)
    }

    public var hasRecentlyRefreshedEntries: Bool {
        guard lastFetchedRSSURL == rssUrl, let lastRefreshedEntriesAt else { return false }
        return Date().timeIntervalSince(lastRefreshedEntriesAt) < Self.automaticEntriesRefreshInterval
    }

    public var shouldRefreshAutomaticallyOnFeedAppear: Bool {
        !hasRecentlyRefreshedEntries
    }

    public var shouldMarkAsViewedOnAppear: Bool {
        guard let latestEntryCreatedAt else {
            return lastViewedAt == nil
        }
        guard let effectiveFeedSeenDate else {
            return true
        }
        return latestEntryCreatedAt > effectiveFeedSeenDate
    }

    public var firstEntryHasAudio: Bool {
        getEntries()?.first?.hasAudio ?? false
    }

    public var hasActiveEntries: Bool {
        guard let realm else { return false }
        return !activeEntries(in: realm).isEmpty
    }

    public var anyEntryHasAudio: Bool {
        guard let realm else {
            print("Warning: Unexpectedly unmanaged object")
            return false
        }
        return activeEntries(in: realm)
            .contains { $0.hasAudio }
    }

    public var latestEntryCreatedAt: Date? {
        guard let realm else {
            return nil
        }
        return activeEntries(in: realm)
            .max(of: \.createdAt)
    }

    public var latestHistoryRecordLastVisitedAtForFeedEntries: Date? {
        guard let realm else { return nil }
        return latestHistoryRecordLastVisitedAtForFeedEntries(activeEntries(in: realm))
    }

    private func latestHistoryRecordLastVisitedAtForFeedEntries(
        _ entries: Results<FeedEntry>
    ) -> Date? {
        guard let historyRealm = try? RealmWriteExecutionProtection.openRealm(configuration: ReaderContentLoader.historyRealmConfiguration) else {
            return nil
        }
        let entryURLStrings = Set(
            entries.flatMap {
                HistoryRecord.historyIdentityURLStrings(for: $0.url)
            }
        )
        guard !entryURLStrings.isEmpty else { return nil }
        return historyRealm.objects(HistoryRecord.self)
            .where { !$0.isDeleted }
            .filter(NSPredicate(format: "url IN %@", Array(entryURLStrings)))
            .max(of: \.lastVisitedAt)
    }

    public var effectiveFeedSeenDate: Date? {
        resolvedFeedSeenDate(latestHistoryLastVisitedAt: latestHistoryRecordLastVisitedAtForFeedEntries)
    }

    private func resolvedFeedSeenDate(latestHistoryLastVisitedAt: Date?) -> Date? {
        [lastViewedAt, lastSeenFeedEntriesAt, latestHistoryLastVisitedAt]
            .compactMap { $0 }
            .max()
    }

    public func hasUnseenEntries(_ entries: [FeedEntry]) -> Bool {
        guard showsUnseenBadge else { return false }
        guard let historyRealm = try? RealmWriteExecutionProtection.openRealm(configuration: ReaderContentLoader.historyRealmConfiguration) else {
            return entries.contains { isEntryUnseen($0, latestHistoryLastVisitedAt: nil) }
        }
        return entries.contains { entry in
            let latestHistoryLastVisitedAt = HistoryRecord.latestLastVisitedAt(for: entry.url, in: historyRealm)
            return isEntryUnseen(entry, latestHistoryLastVisitedAt: latestHistoryLastVisitedAt)
        }
    }

    public var hasEntriesNewerThanLastViewedAt: Bool {
        guard showsUnseenBadge else { return false }
        guard let realm else { return false }
        let entries = activeEntries(in: realm)
        guard let newestEntryCreatedAt = entries.max(of: \.createdAt) else {
            return false
        }

        let feedSeenDate = resolvedFeedSeenDate(latestHistoryLastVisitedAt: nil)
        if let feedSeenDate, feedSeenDate >= newestEntryCreatedAt {
            return false
        }

        let latestHistoryLastVisitedAt = latestHistoryRecordLastVisitedAtForFeedEntries(entries)
        guard let effectiveLastViewedAt = resolvedFeedSeenDate(
            latestHistoryLastVisitedAt: latestHistoryLastVisitedAt
        ) else {
            return false
        }
        return newestEntryCreatedAt > effectiveLastViewedAt
    }

    var shouldRefreshOnCategoryAppear: Bool {
        guard !hasRecentlyRefreshedEntries else { return false }
        guard let realm else { return true }
        let entries = activeEntries(in: realm)
        guard !entries.isEmpty else { return true }
        guard let lastViewedAt,
              let latestEntryCreatedAt = entries.max(of: \.createdAt) else {
            return false
        }
        return latestEntryCreatedAt < lastViewedAt
    }

    private func activeEntries(in realm: Realm) -> Results<FeedEntry> {
        realm.objects(FeedEntry.self)
            .where { $0.feedID == id && !$0.isDeleted }
    }
}
