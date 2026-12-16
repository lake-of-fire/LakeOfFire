import XCTest
import RealmSwift
@testable import RealmSwiftGaps
import Combine
@testable import LakeOfFireContent
@testable import LakeOfFireReader
@testable import LakeOfFireLibrary

final class FeedStateIndicatorTests: XCTestCase {
    @MainActor
    func testSeenCommandMarksOnlyTheActiveCanonicalGroupAndKeepsLaterEntriesNew() async throws {
        let configuration = makeConfiguration()
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let feedURL = URL(string: "https://example.com/group.xml")!
        let source = Feed()
        source.rssUrl = feedURL
        source.showsUnseenBadge = true
        let duplicate = Feed()
        duplicate.rssUrl = feedURL
        let archived = Feed()
        archived.rssUrl = feedURL
        archived.isArchived = true
        let other = Feed()
        other.rssUrl = URL(string: "https://example.com/other.xml")!
        try realm.write { realm.add([source, duplicate, archived, other]) }

        let target = FeedGroupSeenTarget(
            sourceFeedID: source.id, sourceCreatedAt: source.createdAt,
            canonicalFeedURLKey: source.canonicalFollowingFeedURLKey
        )
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: configuration)
        let viewedAt = Date(timeIntervalSince1970: 10)
        let viewed = try await FeedGroupSeenCommand.perform(
            target: target, intent: .viewed, configuration: configuration,
            storageAdmission: admission, markedAt: viewedAt
        )
        await realm.asyncRefresh()
        XCTAssertEqual(viewed.feedIDs, Set([source.id, duplicate.id]))
        XCTAssertEqual(source.lastViewedAt, viewedAt)
        XCTAssertEqual(duplicate.lastViewedAt, viewedAt)
        XCTAssertNil(archived.lastViewedAt)
        XCTAssertNil(other.lastViewedAt)
        XCTAssertNil(source.lastSeenFeedEntriesAt)
        XCTAssertNil(duplicate.lastSeenFeedEntriesAt)

        let allSeenAt = Date(timeIntervalSince1970: 20)
        _ = try await FeedGroupSeenCommand.perform(
            target: target, intent: .allEntries, configuration: configuration,
            storageAdmission: admission, markedAt: allSeenAt
        )
        _ = try await FeedGroupSeenCommand.perform(
            target: target, intent: .allEntries, configuration: configuration,
            storageAdmission: admission, markedAt: viewedAt
        )
        await realm.asyncRefresh()
        XCTAssertEqual(source.lastViewedAt, viewedAt)
        XCTAssertEqual(source.lastSeenFeedEntriesAt, allSeenAt)
        XCTAssertEqual(duplicate.lastSeenFeedEntriesAt, allSeenAt)
        XCTAssertNil(archived.lastSeenFeedEntriesAt)
        XCTAssertNil(other.lastSeenFeedEntriesAt)

        let arrived = FeedEntry()
        arrived.createdAt = allSeenAt
        XCTAssertFalse(source.isEntryUnseen(arrived, latestHistoryLastVisitedAt: nil))
        arrived.createdAt = allSeenAt.addingTimeInterval(1)
        XCTAssertTrue(source.isEntryUnseen(arrived, latestHistoryLastVisitedAt: nil))
        XCTAssertTrue(realm.objects(HistoryRecord.self).isEmpty)
    }

    @MainActor
    func testSeenCommandRejectsRecreatedSourceBeforeChangingOtherGroupMembers() async throws {
        let configuration = makeConfiguration()
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let feedURL = URL(string: "https://example.com/recreated.xml")!
        let source = Feed()
        source.rssUrl = feedURL
        let duplicate = Feed()
        duplicate.rssUrl = feedURL
        try realm.write { realm.add([source, duplicate]) }
        let target = FeedGroupSeenTarget(
            sourceFeedID: source.id, sourceCreatedAt: source.createdAt,
            canonicalFeedURLKey: source.canonicalFollowingFeedURLKey
        )
        let admission = RealmBackgroundActor.shared.captureStorageAdmission(for: configuration)
        let replacement = Feed()
        replacement.id = target.sourceFeedID
        replacement.rssUrl = feedURL
        replacement.createdAt = target.sourceCreatedAt.addingTimeInterval(60)
        try realm.write {
            realm.delete(source)
            realm.add(replacement)
        }

        do {
            _ = try await FeedGroupSeenCommand.perform(
                target: target, intent: .allEntries, configuration: configuration,
                storageAdmission: admission, markedAt: Date()
            )
            XCTFail("The recreated feed must not inherit the old command")
        } catch FeedGroupSeenCommandError.sourceFeedUnavailable {}
        await realm.asyncRefresh()
        XCTAssertNil(replacement.lastSeenFeedEntriesAt)
        XCTAssertNil(duplicate.lastSeenFeedEntriesAt)
    }

    @MainActor
    func testExplicitSeenWriteFinishesAfterFeedViewRetiresWithoutPublishing() async throws {
        let configuration = makeConfiguration()
        let originalConfiguration = ReaderContentLoader.feedEntryRealmConfiguration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        defer { ReaderContentLoader.feedEntryRealmConfiguration = originalConfiguration }
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let url = URL(string: "https://example.com/queued-seen.xml")!
        let source = Feed()
        source.rssUrl = url
        let duplicate = Feed()
        duplicate.rssUrl = url
        try realm.write { realm.add([source, duplicate]) }
        let request = try XCTUnwrap(FeedGroupSeenRequest.capture(feed: source))
        let coordinator = FeedGroupSeenCoordinator()
        coordinator.updateScope(request.scope)

        try await { @RealmBackgroundActor in
            let writer = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
            try writer.beginWrite()
        }()
        let queued = expectation(description: "Explicit seen write is waiting for the Realm writer")
        let task = RealmWriteSubmissionObservation.$willSubmit.withValue({
            Task { @RealmBackgroundActor in queued.fulfill() }
        }) {
            coordinator.submit(request, intent: .allEntries)
        }
        if task != nil { await fulfillment(of: [queued], timeout: 5) }
        coordinator.retire(scope: request.scope)
        try await { @RealmBackgroundActor in
            let writer = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
            defer { if writer.isInWriteTransaction { writer.cancelWrite() } }
            try writer.commitWrite()
        }()
        await task?.value
        XCTAssertNotNil(task)
        await realm.asyncRefresh()

        let markedAt = try XCTUnwrap(source.lastSeenFeedEntriesAt)
        XCTAssertEqual(duplicate.lastSeenFeedEntriesAt, markedAt)
        XCTAssertTrue(coordinator.receipts.isEmpty)
        XCTAssertNil(coordinator.errorMessage)
    }

    @MainActor
    func testSeenCommandCannotAdoptAnotherStoreWithTheSameFeedIdentity() async throws {
        let originalConfiguration = makeConfiguration()
        let successorConfiguration = makeConfiguration()
        let originalRealm = try await Realm(configuration: originalConfiguration, actor: MainActor.shared)
        let successorRealm = try await Realm(configuration: successorConfiguration, actor: MainActor.shared)
        let url = URL(string: "https://example.com/replaced-store.xml")!
        let source = Feed()
        source.rssUrl = url
        try originalRealm.write { originalRealm.add(source) }
        let target = FeedGroupSeenTarget(
            sourceFeedID: source.id, sourceCreatedAt: source.createdAt,
            canonicalFeedURLKey: source.canonicalFollowingFeedURLKey
        )
        let copiedFeed = Feed()
        copiedFeed.id = target.sourceFeedID
        copiedFeed.createdAt = target.sourceCreatedAt
        copiedFeed.rssUrl = url
        try successorRealm.write { successorRealm.add(copiedFeed) }
        let capturedAdmission = RealmBackgroundActor.shared.captureStorageAdmission(for: originalConfiguration)

        do {
            _ = try await FeedGroupSeenCommand.perform(
                target: target, intent: .allEntries, configuration: successorConfiguration,
                storageAdmission: capturedAdmission, markedAt: Date()
            )
            XCTFail("An old command must not write to a different feed store")
        } catch RealmBackgroundActorError.realmFileChangedDuringOpen {}
        await originalRealm.asyncRefresh()
        await successorRealm.asyncRefresh()
        XCTAssertNil(source.lastSeenFeedEntriesAt)
        XCTAssertNil(copiedFeed.lastSeenFeedEntriesAt)
    }

    private func makeConfiguration(identifier: String = UUID().uuidString) -> Realm.Configuration {
        var configuration = Realm.Configuration(inMemoryIdentifier: identifier)
        configuration.objectTypes = [
            Feed.self,
            FeedEntry.self,
            Bookmark.self,
            HistoryRecord.self,
            ContentFile.self,
        ]
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        return configuration
    }

    private func makeManagedFeed(
        entries: [(publicationDate: Date, createdAt: Date, hasAudio: Bool)],
        lastViewedAt: Date? = nil,
        identifier: String = UUID().uuidString
    ) throws -> Feed {
        let realm = try Realm(configuration: makeConfiguration(identifier: identifier))
        let feedURL = URL(string: "https://example.com/\(identifier).xml")!

        let feed = Feed()
        feed.title = "Feed \(identifier)"
        feed.rssUrl = feedURL
        feed.iconUrl = feedURL
        feed.lastViewedAt = lastViewedAt

        try realm.write {
            realm.add(feed)
            for (index, entryData) in entries.enumerated() {
                let entry = FeedEntry()
                entry.feedID = feed.id
                entry.url = URL(string: "https://example.com/articles/\(identifier)/\(index)")!
                entry.updateCompoundKey()
                entry.publicationDate = entryData.publicationDate
                entry.createdAt = entryData.createdAt
                if entryData.hasAudio {
                    entry.voiceAudioURL = URL(string: "https://example.com/audio/\(identifier)/\(index).mp3")!
                }
                realm.add(entry)
            }
        }

        return feed
    }

    private func withReaderContentLoaderConfigurations<T>(
        configuration: Realm.Configuration,
        body: () throws -> T
    ) rethrows -> T {
        let originalFeedEntryConfiguration = ReaderContentLoader.feedEntryRealmConfiguration
        let originalHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        defer {
            ReaderContentLoader.feedEntryRealmConfiguration = originalFeedEntryConfiguration
            ReaderContentLoader.historyRealmConfiguration = originalHistoryConfiguration
        }
        return try body()
    }

    func testFirstEntryHasAudioUsesOnlyFirstFeedEntry() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let firstAudioFeed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate, true),
                (baseDate.addingTimeInterval(60), baseDate.addingTimeInterval(60), false)
            ]
        )
        XCTAssertTrue(firstAudioFeed.firstEntryHasAudio)

        let laterAudioFeed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate, false),
                (baseDate.addingTimeInterval(60), baseDate.addingTimeInterval(60), true)
            ]
        )
        XCTAssertFalse(laterAudioFeed.firstEntryHasAudio)
    }

    func testActiveEntryQueriesConsistentlyExcludeDeletedEntries() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(entries: [(date, date, true)])
        let realm = try XCTUnwrap(feed.realm)

        XCTAssertTrue(feed.hasActiveEntries)
        XCTAssertTrue(feed.anyEntryHasAudio)
        XCTAssertEqual(feed.latestEntryCreatedAt, date)

        try realm.write {
            realm.objects(FeedEntry.self).first?.isDeleted = true
        }

        XCTAssertFalse(feed.hasActiveEntries)
        XCTAssertFalse(feed.anyEntryHasAudio)
        XCTAssertNil(feed.latestEntryCreatedAt)
    }

    func testHasEntriesNewerThanLastViewedAtUsesCreatedAt() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate.addingTimeInterval(-60), false),
                (baseDate.addingTimeInterval(60), baseDate.addingTimeInterval(60), false)
            ],
            lastViewedAt: baseDate
        )

        let configuration = try XCTUnwrap(feed.realm).configuration
        withReaderContentLoaderConfigurations(configuration: configuration) {
            XCTAssertTrue(feed.hasEntriesNewerThanLastViewedAt)
        }
    }

    func testFeedUnreadBadgeUsesNewestLiveCanonicalHistoryDate() throws {
        let identifier = UUID().uuidString
        let configuration = makeConfiguration(identifier: identifier)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [(baseDate, baseDate.addingTimeInterval(60), false)],
            lastViewedAt: baseDate,
            identifier: identifier
        )
        let realm = try XCTUnwrap(feed.realm)
        let entry = try XCTUnwrap(feed.getEntries()?.first)
        let loaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: entry.url))

        try realm.write {
            let liveHistory = HistoryRecord()
            liveHistory.url = loaderURL
            liveHistory.updateCompoundKey()
            liveHistory.lastVisitedAt = baseDate.addingTimeInterval(120)
            realm.add(liveHistory)

            let deletedNewerHistory = HistoryRecord()
            deletedNewerHistory.url = entry.url
            deletedNewerHistory.updateCompoundKey()
            deletedNewerHistory.compoundKey += "-deleted"
            deletedNewerHistory.lastVisitedAt = baseDate.addingTimeInterval(180)
            deletedNewerHistory.isDeleted = true
            realm.add(deletedNewerHistory)
        }

        try withReaderContentLoaderConfigurations(configuration: configuration) {
            XCTAssertFalse(feed.hasEntriesNewerThanLastViewedAt)
        }

        try realm.write {
            realm.objects(HistoryRecord.self).where { !$0.isDeleted }.first?.lastVisitedAt =
                baseDate.addingTimeInterval(-120)
        }

        try withReaderContentLoaderConfigurations(configuration: configuration) {
            XCTAssertTrue(feed.hasEntriesNewerThanLastViewedAt)
        }
    }

    @MainActor
    func testBookmarkStatusCachePublishesOnlyRealStateTransitions() {
        let cache = BookmarkStatusCache()
        let entry = FeedEntry()
        entry.url = URL(string: "https://example.com/bookmark/\(UUID().uuidString)")!
        entry.updateCompoundKey()
        var publicationCount = 0
        let cancellable = cache.objectWillChange.sink {
            publicationCount += 1
        }

        cache.setIsBookmarked(false, for: entry)
        cache.setIsBookmarked(true, for: entry)
        cache.setIsBookmarked(true, for: entry)
        cache.setIsBookmarked(false, for: entry)
        cache.setIsBookmarked(false, for: entry)

        XCTAssertEqual(publicationCount, 2)
        withExtendedLifetime(cancellable) { }
    }

    func testFollowingEntriesInterleavesOneNewEntryPerFollowedFeedByRound() throws {
        let configuration = makeConfiguration()
        let realm = try Realm(configuration: configuration)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let firstFeed = Feed()
        firstFeed.title = "First"
        firstFeed.rssUrl = URL(string: "https://example.com/first.xml")!
        firstFeed.iconUrl = firstFeed.rssUrl
        firstFeed.isFollowed = true

        let secondFeed = Feed()
        secondFeed.title = "Second"
        secondFeed.rssUrl = URL(string: "https://example.com/second.xml")!
        secondFeed.iconUrl = secondFeed.rssUrl
        secondFeed.isFollowed = true

        try realm.write {
            realm.add([firstFeed, secondFeed])
            realm.add(makeEntry(feed: firstFeed, suffix: "first-1", date: baseDate.addingTimeInterval(100)))
            realm.add(makeEntry(feed: firstFeed, suffix: "first-2", date: baseDate.addingTimeInterval(10)))
            realm.add(makeEntry(feed: secondFeed, suffix: "second-1", date: baseDate.addingTimeInterval(90)))
            realm.add(makeEntry(feed: secondFeed, suffix: "second-2", date: baseDate.addingTimeInterval(80)))
        }

        let followingEntries = Feed.followingEntries(from: [firstFeed, secondFeed])

        XCTAssertEqual(
            followingEntries.map(\.title),
            ["first-1", "second-1", "second-2", "first-2"]
        )
    }

    func testFollowingEntriesIgnoresUnfollowedAndHistorySeenEntries() throws {
        let configuration = makeConfiguration()
        let realm = try Realm(configuration: configuration)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let followedFeed = Feed()
        followedFeed.title = "Followed"
        followedFeed.rssUrl = URL(string: "https://example.com/followed.xml")!
        followedFeed.iconUrl = followedFeed.rssUrl
        followedFeed.isFollowed = true

        let unfollowedFeed = Feed()
        unfollowedFeed.title = "Unfollowed"
        unfollowedFeed.rssUrl = URL(string: "https://example.com/unfollowed.xml")!
        unfollowedFeed.iconUrl = unfollowedFeed.rssUrl

        let seenHistory = HistoryRecord()
        seenHistory.url = URL(string: "https://example.com/articles/\(followedFeed.id.uuidString)/seen")!
        seenHistory.updateCompoundKey()
        seenHistory.lastVisitedAt = baseDate.addingTimeInterval(50)

        try realm.write {
            realm.add([followedFeed, unfollowedFeed])
            realm.add(makeEntry(feed: followedFeed, suffix: "seen", date: baseDate.addingTimeInterval(40)))
            realm.add(makeEntry(feed: followedFeed, suffix: "new", date: baseDate.addingTimeInterval(60)))
            realm.add(makeEntry(feed: unfollowedFeed, suffix: "ignored", date: baseDate.addingTimeInterval(70)))
            realm.add(seenHistory)
        }

        let followingEntries = Feed.followingEntries(from: [followedFeed, unfollowedFeed], historyRealm: realm)

        XCTAssertEqual(followingEntries.map(\.title), ["new"])
    }

    func testFeedCacheMergeUsesNewestCanonicalArticleAndStableTieBreak() {
        let feed = Feed()
        let duplicate = Feed()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let older = makeEntry(feed: feed, suffix: "old", url: URL(string: "https://example.com/article")!, date: date)
        let newer = makeEntry(feed: duplicate, suffix: "new", url: URL(string: "https://EXAMPLE.com:443/article#copy")!, date: date.addingTimeInterval(1))
        let unique = makeEntry(feed: feed, suffix: "unique", date: date)
        XCTAssertEqual(Feed.deduplicatedEntries([older, unique, newer]).map(\.compoundKey), [newer.compoundKey, unique.compoundKey])
        older.publicationDate = newer.publicationDate
        older.createdAt = newer.createdAt
        let expected = min(older.compoundKey, newer.compoundKey)
        XCTAssertEqual(Feed.deduplicatedEntries([newer, older]).map(\.compoundKey), [expected])
        XCTAssertEqual(Feed.deduplicatedEntries([older, newer]).map(\.compoundKey), [expected])
    }

    func testFollowingEntriesDedupesDuplicateFeedURLsAndEntryURLs() throws {
        let configuration = makeConfiguration()
        let realm = try Realm(configuration: configuration)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feedURL = URL(string: "https://example.com/feed.xml")!
        let duplicateFeedURL = URL(string: "https://EXAMPLE.com:443/feed.xml#fragment")!
        let sharedEntryURL = URL(string: "https://example.com/articles/shared")!
        let duplicateSharedEntryURL = URL(string: "https://EXAMPLE.com:443/articles/shared#duplicate")!

        let followedFeed = Feed()
        followedFeed.title = "Followed"
        followedFeed.rssUrl = feedURL
        followedFeed.iconUrl = feedURL
        followedFeed.isFollowed = true

        let duplicateFeed = Feed()
        duplicateFeed.title = "Duplicate"
        duplicateFeed.rssUrl = duplicateFeedURL
        duplicateFeed.iconUrl = feedURL

        let otherFeed = Feed()
        otherFeed.title = "Other"
        otherFeed.rssUrl = URL(string: "https://example.com/other.xml")!
        otherFeed.iconUrl = otherFeed.rssUrl
        otherFeed.isFollowed = true

        try realm.write {
            realm.add([followedFeed, duplicateFeed, otherFeed])
            realm.add(makeEntry(feed: followedFeed, suffix: "shared-old", url: sharedEntryURL, date: baseDate.addingTimeInterval(10)))
            realm.add(makeEntry(feed: duplicateFeed, suffix: "shared-new", url: duplicateSharedEntryURL, date: baseDate.addingTimeInterval(100)))
            realm.add(makeEntry(feed: duplicateFeed, suffix: "duplicate-unique", date: baseDate.addingTimeInterval(80)))
            realm.add(makeEntry(feed: otherFeed, suffix: "other", date: baseDate.addingTimeInterval(90)))
        }

        let followingEntries = Feed.followingEntries(from: [followedFeed, duplicateFeed, otherFeed])

        XCTAssertEqual(
            followingEntries.map(\.title),
            ["shared-new", "other", "duplicate-unique"]
        )
    }

    func testFollowingEntriesDoesNotTreatMarkAllSeenAsArticleSeen() throws {
        let configuration = makeConfiguration()
        let realm = try Realm(configuration: configuration)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feedURL = URL(string: "https://example.com/feed.xml")!

        let followedFeed = Feed()
        followedFeed.title = "Followed"
        followedFeed.rssUrl = feedURL
        followedFeed.iconUrl = feedURL
        followedFeed.isFollowed = true
        followedFeed.lastSeenFeedEntriesAt = baseDate.addingTimeInterval(90)

        let duplicateFeed = Feed()
        duplicateFeed.title = "Duplicate"
        duplicateFeed.rssUrl = URL(string: "https://EXAMPLE.com:443/feed.xml#fragment")!
        duplicateFeed.iconUrl = feedURL

        try realm.write {
            realm.add([followedFeed, duplicateFeed])
            realm.add(makeEntry(feed: duplicateFeed, suffix: "seen-by-group", date: baseDate.addingTimeInterval(80)))
            realm.add(makeEntry(feed: duplicateFeed, suffix: "new-for-group", date: baseDate.addingTimeInterval(100)))
        }

        let followingEntries = Feed.followingEntries(from: [followedFeed, duplicateFeed])

        XCTAssertEqual(followingEntries.map(\.title), ["new-for-group", "seen-by-group"])
    }

    func testFollowingEntriesDoesNotTreatFeedViewAsArticleSeen() throws {
        let configuration = makeConfiguration()
        let realm = try Realm(configuration: configuration)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let followedFeed = Feed()
        followedFeed.title = "Followed"
        followedFeed.rssUrl = URL(string: "https://example.com/followed.xml")!
        followedFeed.iconUrl = followedFeed.rssUrl
        followedFeed.isFollowed = true
        followedFeed.lastViewedAt = baseDate.addingTimeInterval(120)

        try realm.write {
            realm.add(followedFeed)
            realm.add(makeEntry(feed: followedFeed, suffix: "unopened", date: baseDate.addingTimeInterval(60)))
        }

        let followingEntries = Feed.followingEntries(from: [followedFeed], historyRealm: realm)

        XCTAssertEqual(followingEntries.map(\.title), ["unopened"])
    }

    func testFollowingEntriesCanBeLimitedForPagedFollowingLists() throws {
        let configuration = makeConfiguration()
        let realm = try Realm(configuration: configuration)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)

        let firstFeed = Feed()
        firstFeed.title = "First"
        firstFeed.rssUrl = URL(string: "https://example.com/first.xml")!
        firstFeed.iconUrl = firstFeed.rssUrl
        firstFeed.isFollowed = true

        let secondFeed = Feed()
        secondFeed.title = "Second"
        secondFeed.rssUrl = URL(string: "https://example.com/second.xml")!
        secondFeed.iconUrl = secondFeed.rssUrl
        secondFeed.isFollowed = true

        try realm.write {
            realm.add([firstFeed, secondFeed])
            realm.add(makeEntry(feed: firstFeed, suffix: "first-1", date: baseDate.addingTimeInterval(100)))
            realm.add(makeEntry(feed: firstFeed, suffix: "first-2", date: baseDate.addingTimeInterval(10)))
            realm.add(makeEntry(feed: secondFeed, suffix: "second-1", date: baseDate.addingTimeInterval(90)))
            realm.add(makeEntry(feed: secondFeed, suffix: "second-2", date: baseDate.addingTimeInterval(80)))
        }

        let followingEntries = Feed.followingEntries(from: [firstFeed, secondFeed], historyRealm: realm, limit: 2)

        XCTAssertEqual(followingEntries.map(\.title), ["first-1", "second-1"])
    }

    func testFollowingEntriesUsesCanonicalEntryURLForHistorySeenState() throws {
        let configuration = makeConfiguration()
        let realm = try Realm(configuration: configuration)
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feedURL = URL(string: "https://example.com/feed.xml")!

        let followedFeed = Feed()
        followedFeed.title = "Followed"
        followedFeed.rssUrl = feedURL
        followedFeed.iconUrl = feedURL
        followedFeed.isFollowed = true

        let entryURL = URL(string: "https://EXAMPLE.com:443/articles/shared#fragment")!
        let historyURL = URL(string: "https://example.com/articles/shared")!

        let historyRecord = HistoryRecord()
        historyRecord.url = historyURL
        historyRecord.updateCompoundKey()
        historyRecord.lastVisitedAt = baseDate.addingTimeInterval(120)

        try realm.write {
            realm.add(followedFeed)
            realm.add(makeEntry(feed: followedFeed, suffix: "seen-canonical", url: entryURL, date: baseDate.addingTimeInterval(100)))
            realm.add(historyRecord)
        }

        let followingEntries = Feed.followingEntries(from: [followedFeed], historyRealm: realm)

        XCTAssertTrue(followingEntries.isEmpty)
    }

    func testUniqueFollowingFeedRepresentativesCollapseDuplicateFeedURLs() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feedURL = URL(string: "https://example.com/feed.xml")!

        let firstFeed = Feed()
        firstFeed.title = "Unfollowed"
        firstFeed.rssUrl = URL(string: "https://EXAMPLE.com:443/feed.xml#fragment")!
        firstFeed.iconUrl = feedURL
        firstFeed.modifiedAt = baseDate.addingTimeInterval(100)

        let followedDuplicate = Feed()
        followedDuplicate.title = "Followed"
        followedDuplicate.rssUrl = feedURL
        followedDuplicate.iconUrl = feedURL
        followedDuplicate.isFollowed = true
        followedDuplicate.modifiedAt = baseDate

        let otherFeed = Feed()
        otherFeed.title = "Other"
        otherFeed.rssUrl = URL(string: "https://example.com/other.xml")!
        otherFeed.iconUrl = otherFeed.rssUrl

        let representatives = Feed.uniqueFollowingFeedRepresentatives(from: [firstFeed, followedDuplicate, otherFeed])

        XCTAssertEqual(representatives.map(\.title), ["Followed", "Other"])
    }

    private func makeEntry(feed: Feed, suffix: String, date: Date) -> FeedEntry {
        makeEntry(
            feed: feed,
            suffix: suffix,
            url: URL(string: "https://example.com/articles/\(feed.id.uuidString)/\(suffix)")!,
            date: date
        )
    }

    private func makeEntry(feed: Feed, suffix: String, url: URL, date: Date) -> FeedEntry {
        let entry = FeedEntry()
        entry.feedID = feed.id
        entry.title = suffix
        entry.url = url
        entry.updateCompoundKey()
        entry.publicationDate = date
        entry.createdAt = date
        return entry
    }

    func testFeedRefreshResolvesLegacyRowAtWriterAdmissionAndKeepsItsAge() throws {
        let feed = try makeManagedFeed(entries: [])
        let realm = try XCTUnwrap(feed.realm)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let incoming = makeEntry(feed: feed, suffix: "updated", date: date.addingTimeInterval(60))
        let canonical = incoming.compoundKey
        let orphan = makeEntry(feed: feed, suffix: "gone", date: date)
        try realm.write { realm.add(orphan) }
        let batch = FeedEntryRefreshBatch(entries: [incoming], feedID: feed.id, deleteOrphans: true, in: realm)
        // A compatible row arrived after parsing but before this writer won admission.
        let legacy = makeEntry(feed: feed, suffix: "old", url: incoming.url, date: date)
        legacy.compoundKey = try XCTUnwrap(legacyReaderContentCompoundKey(url: legacy.url, html: nil))
        legacy.retainedLegacyReaderModeOfferHidden = true
        try realm.write { realm.add(legacy) }
        let payloads = try realm.write { try batch.persist(in: realm, containsFullContent: false) }
        XCTAssertTrue(orphan.isDeleted)
        XCTAssertFalse(legacy.isDeleted)
        XCTAssertTrue(legacy.retainedLegacyReaderModeOfferHidden)
        XCTAssertEqual(legacy.title, "updated")
        XCTAssertEqual(legacy.createdAt, date)
        XCTAssertNil(realm.object(ofType: FeedEntry.self, forPrimaryKey: canonical))
        let payload = try XCTUnwrap(payloads.first)
        XCTAssertTrue(payload.isCurrent(in: realm, feedID: feed.id))
        let replacement = makeEntry(feed: feed, suffix: "replacement", url: incoming.url, date: date)
        replacement.compoundKey = legacy.compoundKey
        replacement.modifiedAt = legacy.modifiedAt
        try realm.write { realm.delete(legacy); realm.add(replacement) }
        XCTAssertFalse(payload.isCurrent(in: realm, feedID: feed.id))
    }

    func testUnchangedLegacyEntryIsNotOrphanedByRefresh() throws {
        let feed = try makeManagedFeed(entries: [])
        let realm = try XCTUnwrap(feed.realm)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let url = try XCTUnwrap(URL(string: "about:blank"))
        let legacy = makeEntry(feed: feed, suffix: "same", url: url, date: date)
        legacy.html = "<p>元の記事</p>"
        legacy.compoundKey = try XCTUnwrap(legacyReaderContentCompoundKey(url: url, html: legacy.html))
        try realm.write { realm.add(legacy) }
        let incoming = makeEntry(feed: feed, suffix: "same", url: url, date: date)
        incoming.html = legacy.html
        let batch = FeedEntryRefreshBatch(entries: [incoming], feedID: feed.id, deleteOrphans: true, in: realm)
        let payloads = try realm.write { try batch.persist(in: realm, containsFullContent: false) }
        XCTAssertEqual(payloads.count, 1)
        XCTAssertFalse(legacy.isDeleted)
        XCTAssertEqual(realm.objects(FeedEntry.self).count, 1)
    }

    func testRefreshNeverOverwritesAnUnverifiedLegacyURLOrHTMLAlias() throws {
        let feed = try makeManagedFeed(entries: [])
        let realm = try XCTUnwrap(feed.realm)
        for address in ["https://example.org/story", "about:blank"] {
            let url = try XCTUnwrap(URL(string: address))
            let incoming = makeEntry(feed: feed, suffix: "new", url: url, date: Date())
            incoming.html = "new body"
            incoming.updateCompoundKey()
            let other = makeEntry(feed: feed, suffix: "prior", date: Date())
            if address == "about:blank" { other.url = url }
            other.html = "prior body"
            other.compoundKey = try XCTUnwrap(legacyReaderContentCompoundKey(url: url, html: incoming.html))
            try realm.write { realm.add(other) }
            let batch = FeedEntryRefreshBatch(entries: [incoming], feedID: feed.id, deleteOrphans: true, in: realm)
            _ = try realm.write { try batch.persist(in: realm, containsFullContent: true) }
            XCTAssertEqual(other.title, "prior")
            XCTAssertEqual(other.html, "prior body")
            XCTAssertFalse(other.isDeleted)
            XCTAssertEqual(realm.object(ofType: FeedEntry.self, forPrimaryKey: incoming.compoundKey)?.title, "new")
        }
    }

    func testRefreshRejectsCanonicalConflictIntroducedWhileWaitingForWriter() throws {
        let feed = try makeManagedFeed(entries: [])
        let realm = try XCTUnwrap(feed.realm)
        let incoming = makeEntry(feed: feed, suffix: "incoming", date: Date())
        let incumbent = makeEntry(feed: feed, suffix: "incumbent", date: Date())
        incumbent.compoundKey = incoming.compoundKey
        let batch = FeedEntryRefreshBatch(entries: [incoming], feedID: feed.id, deleteOrphans: true, in: realm)
        try realm.write { realm.add(incumbent) }
        XCTAssertThrowsError(try realm.write { try batch.persist(in: realm, containsFullContent: false) })
        XCTAssertEqual(incumbent.title, "incumbent")
        XCTAssertFalse(incumbent.isDeleted)
    }

    func testShouldRefreshOnCategoryAppearReturnsTrueWhenFeedHasNoEntries() throws {
        let feed = try makeManagedFeed(entries: [])
        XCTAssertTrue(feed.shouldRefreshOnCategoryAppear)
    }

    func testShouldRefreshOnCategoryAppearReturnsTrueWhenLatestEntryPredatesLastViewedAt() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate.addingTimeInterval(-120), false),
                (baseDate.addingTimeInterval(60), baseDate.addingTimeInterval(-60), false)
            ],
            lastViewedAt: baseDate
        )

        XCTAssertTrue(feed.shouldRefreshOnCategoryAppear)
    }

    func testShouldRefreshOnCategoryAppearReturnsFalseWhenLatestEntryIsNewerThanLastViewedAt() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate.addingTimeInterval(-60), false),
                (baseDate.addingTimeInterval(60), baseDate.addingTimeInterval(60), false)
            ],
            lastViewedAt: baseDate
        )

        XCTAssertFalse(feed.shouldRefreshOnCategoryAppear)
    }

    func testShouldRefreshOnCategoryAppearReturnsFalseWhenRecentlyRefreshed() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [],
            lastViewedAt: baseDate
        )

        let realm = try XCTUnwrap(feed.realm)
        try realm.write {
            feed.lastRefreshedEntriesAt = Date().addingTimeInterval(-60)
            feed.lastFetchedRSSURL = feed.rssUrl
        }

        XCTAssertFalse(feed.shouldRefreshOnCategoryAppear)
    }

    func testShouldRefreshAutomaticallyOnFeedAppearUsesRefreshTimestamp() throws {
        let feed = try makeManagedFeed(entries: [])
        XCTAssertTrue(feed.shouldRefreshAutomaticallyOnFeedAppear)

        let realm = try XCTUnwrap(feed.realm)
        try realm.write {
            feed.lastRefreshedEntriesAt = Date().addingTimeInterval(-60)
            feed.lastFetchedRSSURL = feed.rssUrl
        }

        XCTAssertFalse(feed.shouldRefreshAutomaticallyOnFeedAppear)
    }

    func testHasEntriesNewerThanLastViewedAtRespectsFeedLevelSeenOverride() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate.addingTimeInterval(-60), false),
                (baseDate.addingTimeInterval(60), baseDate.addingTimeInterval(60), false)
            ],
            lastViewedAt: baseDate.addingTimeInterval(-120)
        )

        let realm = try XCTUnwrap(feed.realm)
        try realm.write {
            feed.lastSeenFeedEntriesAt = baseDate.addingTimeInterval(120)
        }

        XCTAssertFalse(feed.hasEntriesNewerThanLastViewedAt)
    }

    func testHasEntriesNewerThanLastViewedAtRespectsShowUnseenBadgeToggle() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate.addingTimeInterval(60), false)
            ],
            lastViewedAt: baseDate
        )

        let realm = try XCTUnwrap(feed.realm)
        try realm.write {
            feed.showsUnseenBadge = false
        }

        XCTAssertFalse(feed.hasEntriesNewerThanLastViewedAt)
    }

    func testHasUnseenEntriesUsesFeedLevelSeenOverrideUnlessHistoryIsNewer() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let identifier = UUID().uuidString
        let feed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate.addingTimeInterval(60), false)
            ],
            identifier: identifier
        )
        let entry = try XCTUnwrap(feed.getEntries()?.first)
        let realm = try XCTUnwrap(feed.realm)

        try realm.write {
            feed.lastSeenFeedEntriesAt = baseDate

            let historyRecord = HistoryRecord()
            historyRecord.url = entry.url
            historyRecord.updateCompoundKey()
            historyRecord.lastVisitedAt = baseDate.addingTimeInterval(120)
            realm.add(historyRecord)
        }

        try withReaderContentLoaderConfigurations(configuration: realm.configuration) {
            XCTAssertFalse(feed.hasUnseenEntries([entry]))
        }

        try realm.write {
            feed.lastSeenFeedEntriesAt = baseDate
            let historyRecord = realm.objects(HistoryRecord.self).first!
            historyRecord.lastVisitedAt = baseDate.addingTimeInterval(-120)
        }

        try withReaderContentLoaderConfigurations(configuration: realm.configuration) {
            XCTAssertTrue(feed.hasUnseenEntries([entry]))
        }
    }

    func testHasUnseenEntriesReturnsFalseWhenShowUnseenBadgeDisabled() throws {
        let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
        let feed = try makeManagedFeed(
            entries: [
                (baseDate, baseDate.addingTimeInterval(60), false)
            ]
        )
        let entry = try XCTUnwrap(feed.getEntries()?.first)
        let realm = try XCTUnwrap(feed.realm)

        try realm.write {
            feed.showsUnseenBadge = false
        }

        try withReaderContentLoaderConfigurations(configuration: realm.configuration) {
            XCTAssertFalse(feed.hasUnseenEntries([entry]))
        }
    }

    func testHistoryRecordHasOpenedRecordIgnoresDeletedRecords() throws {
        let realm = try Realm(configuration: makeConfiguration())
        let targetURL = try XCTUnwrap(URL(string: "https://example.com/articles/target"))
        let loaderURL = try XCTUnwrap(
            ReaderContentLoader.readerLoaderURL(for: targetURL)
        )

        try realm.write {
            let deletedRecord = HistoryRecord()
            deletedRecord.url = loaderURL
            deletedRecord.updateCompoundKey()
            deletedRecord.compoundKey += "-deleted"
            deletedRecord.isDeleted = true
            realm.add(deletedRecord)

            let liveRecord = HistoryRecord()
            liveRecord.url = targetURL
            liveRecord.updateCompoundKey()
            realm.add(liveRecord)

            let otherRecord = HistoryRecord()
            otherRecord.url = URL(string: "https://example.com/articles/other")!
            otherRecord.updateCompoundKey()
            realm.add(otherRecord)
        }

        XCTAssertTrue(HistoryRecord.hasOpenedRecord(for: targetURL, in: realm))
        XCTAssertFalse(
            HistoryRecord.hasOpenedRecord(
                for: URL(string: "https://example.com/articles/missing")!,
                in: realm
            )
        )
    }

    func testHistoryRecordLatestLastVisitedAtReturnsNewestLiveRecord() throws {
        let realm = try Realm(configuration: makeConfiguration())
        let targetURL = try XCTUnwrap(URL(string: "https://example.com/articles/target"))
        let newerDate = Date(timeIntervalSince1970: 1_700_000_200)

        try realm.write {
            let olderRecord = HistoryRecord()
            olderRecord.url = targetURL
            olderRecord.updateCompoundKey()
            olderRecord.compoundKey += "-older"
            olderRecord.lastVisitedAt = Date(timeIntervalSince1970: 1_700_000_100)
            realm.add(olderRecord)

            let deletedNewerRecord = HistoryRecord()
            deletedNewerRecord.url = targetURL
            deletedNewerRecord.updateCompoundKey()
            deletedNewerRecord.compoundKey += "-deleted-newer"
            deletedNewerRecord.lastVisitedAt = Date(timeIntervalSince1970: 1_700_000_300)
            deletedNewerRecord.isDeleted = true
            realm.add(deletedNewerRecord)

            let liveNewerRecord = HistoryRecord()
            liveNewerRecord.url = targetURL
            liveNewerRecord.updateCompoundKey()
            liveNewerRecord.compoundKey += "-live-newer"
            liveNewerRecord.lastVisitedAt = newerDate
            realm.add(liveNewerRecord)
        }

        XCTAssertEqual(HistoryRecord.latestLastVisitedAt(for: targetURL, in: realm), newerDate)
    }

    @MainActor
    func testConcurrentHistoryVisitsConvergeOnOneCanonicalRecord() async throws {
        let configuration = makeConfiguration()
        let originalFeedEntryConfiguration = ReaderContentLoader.feedEntryRealmConfiguration
        let originalBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let originalHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        defer {
            ReaderContentLoader.feedEntryRealmConfiguration = originalFeedEntryConfiguration
            ReaderContentLoader.bookmarkRealmConfiguration = originalBookmarkConfiguration
            ReaderContentLoader.historyRealmConfiguration = originalHistoryConfiguration
        }

        let targetURL = try XCTUnwrap(
            URL(string: "https://example.com/articles/concurrent-history")
        )
        let realm = try await Realm(configuration: configuration)
        let entry = FeedEntry()
        entry.url = targetURL
        entry.title = "Concurrent history"
        entry.updateCompoundKey()
        try await realm.asyncWrite {
            realm.add(entry)
        }

        async let firstVisit: Void = ReaderContentLoader.recordHistoryVisit(
            for: entry,
            source: "FeedStateIndicatorTests.concurrent.first"
        )
        async let secondVisit: Void = ReaderContentLoader.recordHistoryVisit(
            for: entry,
            source: "FeedStateIndicatorTests.concurrent.second"
        )
        _ = try await (firstVisit, secondVisit)
        await realm.asyncRefresh()

        let matchingRecords = HistoryRecord.records(matching: targetURL, in: realm)
        XCTAssertEqual(matchingRecords.count, 1)
        XCTAssertEqual(matchingRecords.first?.url, targetURL)
        XCTAssertFalse(try XCTUnwrap(matchingRecords.first).isDeleted)
    }

    @MainActor
    func testHistoryVisitFallsBackToURLWhenContentReferenceIsStale() async throws {
        let configuration = makeConfiguration()
        let originalBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let originalFeedEntryConfiguration = ReaderContentLoader.feedEntryRealmConfiguration
        let originalHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = originalBookmarkConfiguration
            ReaderContentLoader.feedEntryRealmConfiguration = originalFeedEntryConfiguration
            ReaderContentLoader.historyRealmConfiguration = originalHistoryConfiguration
        }

        let targetURL = try XCTUnwrap(
            URL(string: "https://example.com/articles/stale-reference")
        )
        let realm = try await Realm(configuration: configuration)
        let entry = FeedEntry()
        entry.url = targetURL
        entry.title = "Stale reference"
        entry.updateCompoundKey()
        try await realm.asyncWrite {
            realm.add(entry)
        }
        let staleEntry = entry.freeze()
        try await realm.asyncWrite {
            realm.delete(entry)
        }

        try await ReaderContentLoader.recordHistoryVisit(
            for: staleEntry,
            source: "FeedStateIndicatorTests.staleReference"
        )
        await realm.asyncRefresh()

        XCTAssertTrue(HistoryRecord.hasOpenedRecord(for: targetURL, in: realm))
    }

    @MainActor
    func testGetContentHonorsCountsAsHistoryVisit() async throws {
        let configuration = makeConfiguration()
        let originalBookmarkConfiguration = ReaderContentLoader.bookmarkRealmConfiguration
        let originalFeedEntryConfiguration = ReaderContentLoader.feedEntryRealmConfiguration
        let originalHistoryConfiguration = ReaderContentLoader.historyRealmConfiguration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = originalBookmarkConfiguration
            ReaderContentLoader.feedEntryRealmConfiguration = originalFeedEntryConfiguration
            ReaderContentLoader.historyRealmConfiguration = originalHistoryConfiguration
        }

        let targetURL = try XCTUnwrap(
            URL(string: "https://example.com/articles/history-visit-semantics")
        )
        let realm = try await Realm(configuration: configuration)
        let entry = FeedEntry()
        entry.url = targetURL
        entry.title = "History visit semantics"
        entry.updateCompoundKey()
        try await realm.asyncWrite {
            realm.add(entry)
        }

        let nonVisitingContent = try await ReaderContentLoader.getContent(
            forURL: targetURL,
            countsAsHistoryVisit: false,
            source: "FeedStateIndicatorTests.nonVisitingLookup"
        )
        await realm.asyncRefresh()

        XCTAssertTrue(nonVisitingContent is FeedEntry)
        XCTAssertFalse(HistoryRecord.hasOpenedRecord(for: targetURL, in: realm))

        let visitingContent = try await ReaderContentLoader.getContent(
            forURL: targetURL,
            countsAsHistoryVisit: true,
            source: "FeedStateIndicatorTests.visitingLookup"
        )
        await realm.asyncRefresh()

        XCTAssertTrue(visitingContent is HistoryRecord)
        XCTAssertTrue(HistoryRecord.hasOpenedRecord(for: targetURL, in: realm))
    }
}
