import BigSyncKit
import Foundation
import RealmSwift
import RealmSwiftGaps
import XCTest
@testable import LakeOfFireContent

final class LibraryJournalIdentityTests: XCTestCase, @unchecked Sendable {
    @RealmBackgroundActor
    func testAddRSSFeedRollsBackNewCategoryAndMembershipWhenFeedIdentityFails() async throws {
        let (configuration, realm) = try await makeRealm()
        let manager = LibraryDataManager(observesChanges: false)
        let rssURL = try XCTUnwrap(URL(string: "https://example.test/feed.xml"))

        installIdentity(for: configuration, successfulReads: 2)
        do {
            _ = try await manager.addRSSFeed(
                rssURL: rssURL, title: "News", toCategory: nil, realmConfiguration: configuration
            )
            XCTFail("The feed must not commit without a journal identity")
        } catch BigSyncMutationIdentityError.unavailable {}

        XCTAssertTrue(realm.objects(Feed.self).isEmpty)
        XCTAssertTrue(realm.objects(FeedCategory.self).isEmpty)
        XCTAssertTrue(realm.objects(LibraryConfiguration.self).isEmpty)
        XCTAssertTrue(realm.objects(BigSyncPendingMutation.self).isEmpty)

        installIdentity(for: configuration)
        let result = try await manager.addRSSFeed(
            rssURL: rssURL, title: "News", toCategory: nil, realmConfiguration: configuration
        )
        let category = try XCTUnwrap(realm.object(ofType: FeedCategory.self, forPrimaryKey: result.categoryID))
        let feed = try XCTUnwrap(realm.object(ofType: Feed.self, forPrimaryKey: result.feedID))
        let library = try XCTUnwrap(realm.objects(LibraryConfiguration.self).first)

        XCTAssertEqual(category.title, "My Library")
        XCTAssertEqual(feed.categoryID, category.id)
        XCTAssertEqual(feed.rssUrl, rssURL)
        XCTAssertEqual(feed.title, "News")
        XCTAssertEqual(Array(library.categoryIDs), [category.id])
        assertJournal(in: realm, objects: [category, library, feed], at: feed.modifiedAt)
    }

    @RealmBackgroundActor
    func testAddingFeedsToADeletedCategoryLeavesMembershipUnchanged() async throws {
        let (configuration, realm) = try await makeRealm()
        let manager = LibraryDataManager(observesChanges: false)
        let categoryID = try await manager.createEmptyCategory(
            addToLibrary: true, realmConfiguration: configuration
        )
        let category = try XCTUnwrap(realm.object(ofType: FeedCategory.self, forPrimaryKey: categoryID))
        let addReference = ThreadSafeReference(to: category)
        let emptyReference = ThreadSafeReference(to: category)
        try realm.write {
            category.isDeleted = true
            try category.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
        let baseline = Array(realm.objects(BigSyncPendingMutation.self).map(\.generation))
        let rssURL = try XCTUnwrap(URL(string: "https://example.test/feed.xml"))

        do {
            _ = try await manager.addRSSFeed(
                rssURL: rssURL, title: "News", toCategory: addReference, realmConfiguration: configuration
            )
            XCTFail("An explicitly selected category must not be replaced")
        } catch LibraryFeedCreationError.categoryUnavailable {}
        let emptyFeedID = try await manager.createEmptyFeed(
            inCategory: emptyReference, realmConfiguration: configuration
        )

        XCTAssertNil(emptyFeedID)
        XCTAssertTrue(realm.objects(Feed.self).isEmpty)
        XCTAssertEqual(realm.objects(FeedCategory.self).count, 1)
        XCTAssertEqual(Array(realm.objects(BigSyncPendingMutation.self).map(\.generation)), baseline)
    }

    @RealmBackgroundActor
    func testCreateScriptRollsBackInsertionWhenExistingMembershipIdentityFails() async throws {
        let (configuration, realm) = try await makeRealm()
        let manager = LibraryDataManager(observesChanges: false)
        let library = LibraryConfiguration()

        installIdentity(for: configuration)
        try realm.write {
            realm.add(library)
            try library.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
        let originalTimestamp = library.modifiedAt
        let originalGeneration = try XCTUnwrap(realm.objects(BigSyncPendingMutation.self).first?.generation)

        installIdentity(for: configuration, successfulReads: 1)
        do {
            _ = try await manager.createEmptyScript(addToLibrary: true, realmConfiguration: configuration)
            XCTFail("A script must not commit when membership journaling fails")
        } catch BigSyncMutationIdentityError.unavailable {}

        XCTAssertTrue(library.userScriptIDs.isEmpty)
        XCTAssertEqual(library.modifiedAt, originalTimestamp)
        XCTAssertTrue(realm.objects(UserScript.self).isEmpty)
        XCTAssertEqual(Array(realm.objects(BigSyncPendingMutation.self).map(\.generation)), [originalGeneration])

        installIdentity(for: configuration)
        let scriptID = try await manager.createEmptyScript(addToLibrary: true, realmConfiguration: configuration)
        let script = try XCTUnwrap(realm.object(ofType: UserScript.self, forPrimaryKey: scriptID))
        XCTAssertEqual(Array(library.userScriptIDs), [scriptID])
        assertJournal(in: realm, objects: [library, script], at: script.modifiedAt)
    }

    @RealmBackgroundActor
    private func makeRealm() async throws -> (Realm.Configuration, Realm) {
        var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuration.objectTypes = [
            BigSyncPendingMutation.self, Feed.self, FeedCategory.self, LibraryConfiguration.self, UserScript.self
        ]
        installIdentity(for: configuration)
        let testConfiguration = configuration
        addTeardownBlock {
            _ = await RealmBackgroundActor.shared.removeCachedRealm(for: testConfiguration)
        }
        let realm = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
        return (configuration, realm)
    }

    private func installIdentity(for configuration: Realm.Configuration, successfulReads: Int? = nil) {
        let identityReads = IdentityReads(remaining: successfulReads)
        BigSyncMutationTracking.install(
            configurations: [configuration],
            excludedClassNames: [],
            mutationJournalIdentityProvider: {
                try identityReads.read()
            }
        )
    }

    private func assertJournal(in realm: Realm, objects: [Object], at timestamp: Date) {
        let journal = realm.objects(BigSyncPendingMutation.self)
        XCTAssertEqual(Set(journal.map(\.entityType)), Set(objects.map { $0.objectSchema.className }))
        XCTAssertEqual(journal.count, objects.count)
        XCTAssertTrue(journal.allSatisfy { $0.changedAt == timestamp })
    }

    private final class IdentityReads: @unchecked Sendable {
        private let lock = NSLock()
        private var remaining: Int?

        init(remaining: Int?) {
            self.remaining = remaining
        }

        func read() throws -> BigSyncMutationJournalIdentity {
            lock.lock()
            defer { lock.unlock() }
            if let remaining {
                guard remaining > 0 else { throw BigSyncMutationIdentityError.unavailable }
                self.remaining = remaining - 1
            }
            return .init(installationIdentifier: "library-test", replicaBindingGenerationIdentifier: "binding")
        }
    }
}
