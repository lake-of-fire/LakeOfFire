import XCTest
import BigSyncKit
import CloudKit
import RealmSwift
@testable import RealmSwiftGaps
@testable import LakeOfFireContent

final class ReaderContentAuthorityTests: XCTestCase {
    func testInboundURLCollisionRejectsEditsAndSoftDeletionInEachContentTable() throws {
        let objects = [Bookmark(), HistoryRecord(), ContentFile(), ContentPackageFile()]
        for object in objects {
            let prefix = object is ContentFile || object is ContentPackageFile
                ? "file:///articles/" : "https://example.com/articles/"
            object.url = try XCTUnwrap(URL(string: prefix + "14fvu6x"))
            object.compoundKey = try XCTUnwrap(legacyReaderContentCompoundKey(url: object.url, html: nil))
            let otherURL = try XCTUnwrap(URL(string: prefix + "1ufqmqw"))
            XCTAssertEqual(object.compoundKey, legacyReaderContentCompoundKey(url: otherURL, html: nil))
            XCTAssertNotEqual(ReaderPersistentIdentity.url(object.url), ReaderPersistentIdentity.url(otherURL))
            let model: Object.Type = type(of: object)
            let validator = try XCTUnwrap(model as? BigSyncInboundSemanticReplacementValidating.Type)
            let record = try inboundRecord(for: object, address: otherURL)
            for deleted in [false, true] {
                record["isDeleted"] = deleted as CKRecordValue
                XCTAssertThrowsError(try validator.inboundSemanticReplacementDisposition(record, existingObject: object)) {
                    XCTAssertEqual(
                        ($0 as? BigSyncInboundSemanticValidationFailure)?.bigSyncValidationCode,
                        "reader-content-url-collision"
                    )
                }
            }
            record["url"] = object.url.absoluteString as CKRecordValue
            XCTAssertEqual(try validator.inboundSemanticReplacementDisposition(record, existingObject: object),
                           .applyIncomingRecord)
        }
    }

    func testLegacyMediaCollisionCannotReplaceOrDeleteAnotherURL() throws {
        let status = MediaStatus()
        status.url = try XCTUnwrap(URL(string: "https://example.com/articles/14fvu6x"))
        status.compoundKey = ReaderPersistentIdentity.legacy(status.url.absoluteString)
        let other = "https://example.com/articles/1ufqmqw"
        XCTAssertEqual(status.compoundKey, ReaderPersistentIdentity.legacy(other))
        let name = try XCTUnwrap(BigSyncRecordIdentity.recordName(for: status))
        let record = CKRecord(recordType: MediaStatus.className(), recordID: .init(recordName: name))
        record["url"] = other as CKRecordValue
        XCTAssertNoThrow(try MediaStatus.validateInboundSemanticRecord(record))
        for deleted in [false, true] {
            record["isDeleted"] = deleted as CKRecordValue
            XCTAssertThrowsError(try MediaStatus.validateInboundSemanticReplacement(record, existingObject: status)) {
                XCTAssertEqual(($0 as? BigSyncInboundSemanticValidationFailure)?.bigSyncValidationCode,
                               "reader-content-url-collision")
            }
        }
        record["url"] = status.url.absoluteString as CKRecordValue
        record["providerMediaID"] = "new-provider-id" as CKRecordValue
        XCTAssertNoThrow(try MediaStatus.validateInboundSemanticReplacement(record, existingObject: status))
        record["url"] = nil
        XCTAssertThrowsError(try MediaStatus.validateInboundSemanticRecord(record))
    }

    func testInboundURLRequiresAValidWireAddressForNewRows() throws {
        let bookmark = Bookmark()
        bookmark.url = try XCTUnwrap(URL(string: "https://example.com/article"))
        bookmark.updateCompoundKey()
        let record = try inboundRecord(for: bookmark, address: bookmark.url)
        XCTAssertNoThrow(try Bookmark.validateInboundSemanticRecord(record))
        record["url"] = nil
        XCTAssertThrowsError(try Bookmark.validateInboundSemanticRecord(record))
        record["url"] = NSNumber(value: 42)
        XCTAssertThrowsError(try Bookmark.validateInboundSemanticReplacement(record, existingObject: nil))
        for address in ["articles/example", "https:/articles/example", "internal://local/load/reader"] {
            record["url"] = address as CKRecordValue
            XCTAssertThrowsError(try Bookmark.validateInboundSemanticRecord(record), address)
        }
    }

    func testInboundHistoryRecognizesLoaderAliasesAndClipboardSnippetRebinding() throws {
        let history = HistoryRecord()
        history.url = try XCTUnwrap(URL(string: "https://example.com/article#first"))
        history.updateCompoundKey()
        let loader = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: history.url))
        let loaderRecord = try inboundRecord(for: history, address: loader)
        XCTAssertNoThrow(try HistoryRecord.validateInboundSemanticReplacement(loaderRecord, existingObject: history))
        loaderRecord["url"] = "https://example.com/article#second" as CKRecordValue
        XCTAssertThrowsError(try HistoryRecord.validateInboundSemanticReplacement(loaderRecord, existingObject: history))

        let original = try XCTUnwrap(ReaderContentLoader.snippetURL(key: "original-snippet"))
        history.url = original
        history.updateCompoundKey()
        let html = "<p>Original clipboard snippet</p>"
        history.html = html
        let rebound = try XCTUnwrap(ReaderContentLoader.snippetURL(key: history.compoundKey))
        let originalRecord = try inboundRecord(for: history, address: original)
        let reboundRecord = try inboundRecord(for: history, address: rebound)
        originalRecord["htmlContent"] = html as CKRecordValue
        reboundRecord["content"] = try XCTUnwrap(html.readerContentData) as CKRecordValue
        XCTAssertNoThrow(try HistoryRecord.validateInboundSemanticReplacement(reboundRecord, existingObject: history))
        history.url = rebound
        XCTAssertNoThrow(try HistoryRecord.validateInboundSemanticReplacement(originalRecord, existingObject: history))
    }

    func testInboundClipboardRebindingRejectsCollidingEditsAndTombstonesWithoutMatchingBody() throws {
        let original = try XCTUnwrap(ReaderContentLoader.snippetURL(key: "14fvu6x"))
        let collision = try XCTUnwrap(ReaderContentLoader.snippetURL(key: "1ufqmqw"))
        let history = HistoryRecord()
        history.url = original
        history.compoundKey = ReaderPersistentIdentity.legacy(original.absoluteString)
        XCTAssertEqual(history.compoundKey, ReaderPersistentIdentity.legacy(collision.absoluteString))
        XCTAssertNotEqual(HistoryRecord.makePrimaryKey(url: original), HistoryRecord.makePrimaryKey(url: collision))
        let rebound = try XCTUnwrap(ReaderContentLoader.snippetURL(key: history.compoundKey))
        history.html = "<p>Original clipboard content</p>"

        for (storedURL, incomingURL) in [(rebound, collision), (collision, rebound)] {
            history.url = storedURL
            let incoming = try inboundRecord(for: history, address: incomingURL)
            for deleted in [false, true] {
                incoming["isDeleted"] = deleted as CKRecordValue
                for body in [nil, "", "<p>Different clipboard content</p>"] as [String?] {
                    incoming["htmlContent"] = body.map { $0 as CKRecordValue }
                    XCTAssertThrowsError(try HistoryRecord.validateInboundSemanticReplacement(incoming, existingObject: history)) {
                        XCTAssertEqual(
                            ($0 as? BigSyncInboundSemanticValidationFailure)?.bigSyncValidationCode,
                            "reader-content-url-collision"
                        )
                    }
                }
            }
        }
    }

    func testInboundHTMLBookmarksAcceptSnippetAliasesAndVerifyRebindingBody() throws {
        let html = "<p>猫</p>"
        let bookmark = Bookmark()
        bookmark.compoundKey = try XCTUnwrap(Bookmark.makePrimaryKey(html: html))
        bookmark.url = try XCTUnwrap(ReaderContentLoader.snippetURL(key: "original-snippet"))
        bookmark.html = html
        let legacy = try XCTUnwrap(URL(string: "about:snippet?key=original-snippet"))
        let alias = try inboundRecord(for: bookmark, address: legacy)
        XCTAssertNoThrow(try Bookmark.validateInboundSemanticReplacement(alias, existingObject: bookmark))

        let other = try XCTUnwrap(ReaderContentLoader.snippetURL(key: "another-snippet"))
        let record = try inboundRecord(for: bookmark, address: other)
        record["content"] = try XCTUnwrap(html.readerContentData) as CKRecordValue
        XCTAssertNoThrow(try Bookmark.validateInboundSemanticReplacement(record, existingObject: bookmark))
        record["htmlContent"] = "<p>別の記事</p>" as CKRecordValue
        XCTAssertThrowsError(try Bookmark.validateInboundSemanticReplacement(record, existingObject: bookmark))
    }

    func testInboundCollidingHTMLCannotReuseTheSameGeneratedSnippetURL() throws {
        let first = "<p>14fvu6x</p>"
        let second = "<p>1ufqmqw</p>"
        for row in [Bookmark(), HistoryRecord()] {
            try checkSnippetCollision(row: row, first: first, second: second)
        }
    }

    private func checkSnippetCollision(row bookmark: Bookmark, first: String, second: String) throws {
        let validator = type(of: bookmark)
        let key = ReaderPersistentIdentity.legacy(first)
        XCTAssertEqual(ReaderPersistentIdentity.legacy(second), key)
        XCTAssertNotEqual(Bookmark.makePrimaryKey(html: first), Bookmark.makePrimaryKey(html: second))
        let snippet = try XCTUnwrap(ReaderContentLoader.snippetURL(key: key))
        let alias = try XCTUnwrap(URL(string: "about:snippet?key=" + key))
        for (stored, incoming) in [(first, second), (second, first)] {
            bookmark.compoundKey = key
            bookmark.url = snippet
            bookmark.html = stored
            for address in [snippet, alias] {
                for deleted in [false, true] {
                    let record = try inboundRecord(for: bookmark, address: address)
                    record["isDeleted"] = deleted as CKRecordValue
                    XCTAssertThrowsError(try validator.validateInboundSemanticReplacement(record, existingObject: bookmark))
                    record["content"] = try XCTUnwrap(incoming.readerContentData) as CKRecordValue
                    XCTAssertThrowsError(try validator.validateInboundSemanticReplacement(record, existingObject: bookmark)) {
                        XCTAssertEqual(($0 as? BigSyncInboundSemanticValidationFailure)?.bigSyncValidationCode,
                                       "reader-content-url-collision")
                    }
                    record["content"] = nil
                    record["htmlContent"] = incoming as CKRecordValue
                    XCTAssertThrowsError(try validator.validateInboundSemanticReplacement(record, existingObject: bookmark))
                    record["htmlContent"] = stored as CKRecordValue
                    XCTAssertNoThrow(try validator.validateInboundSemanticReplacement(record, existingObject: bookmark))
                }
                let edit = try inboundRecord(for: bookmark, address: address)
                edit["htmlContent"] = "<p>An in-place edit</p>" as CKRecordValue
                XCTAssertNoThrow(try validator.validateInboundSemanticReplacement(edit, existingObject: bookmark))
            }
        }
    }

    private func inboundRecord(for content: Bookmark, address: URL) throws -> CKRecord {
        let record = CKRecord(
            recordType: content.objectSchema.className,
            recordID: CKRecord.ID(recordName: try XCTUnwrap(BigSyncRecordIdentity.recordName(for: content)))
        )
        record["url"] = address.absoluteString as CKRecordValue
        return record
    }

    func testSummaryAndMissingFeedBodiesPreserveCapturedBookmarkAndHistory() {
        let fullBody = Data("<article>Captured full article.</article>".utf8)
        let mirrors: [any ReaderContentProtocol] = [Bookmark(), HistoryRecord()]
        for content in mirrors {
            content.content = fullBody
            content.rssContainsFullContent = true
            let incomingBodies: [Data?] = [Data("<p>Updated teaser.</p>".utf8), nil]
            for incomingBody in incomingBodies {
                let incoming = FeedEntry()
                incoming.title = incomingBody == nil ? "Metadata-only refresh" : "Updated title"
                incoming.content = incomingBody
                XCTAssertTrue(applyPayload(FeedEntryPayload(entry: incoming, containsFullContent: false), to: content))
                XCTAssertEqual(content.title, incoming.title)
                XCTAssertEqual(content.content, fullBody)
                XCTAssertTrue(content.rssContainsFullContent)
            }
        }
    }

    func testAuthoritativeFeedBodyPromotesSummaryAndNoBodyNeverClearsCapture() {
        let bookmark = Bookmark()
        let fullBody = Data("<article>Complete article.</article>".utf8)
        XCTAssertTrue(applyFeedBody(fullBody, containsFullContent: true, to: bookmark))
        XCTAssertEqual(bookmark.content, fullBody)
        XCTAssertTrue(bookmark.rssContainsFullContent)
        XCTAssertFalse(applyFeedBody(nil, containsFullContent: true, to: bookmark))
        XCTAssertFalse(applyFeedBody(Data(), containsFullContent: true, to: bookmark))
        XCTAssertFalse(applyFeedBody(fullBody, containsFullContent: true, to: bookmark))
        XCTAssertEqual(bookmark.content, fullBody)
    }

    @MainActor
    func testImmediateHistoryReloadPreservesCapturedFieldsAfterCachedMiss() async throws {
        var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuration.objectTypes = [Bookmark.self, ContentFile.self, HistoryRecord.self, FeedEntry.self]
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let previousBookmark = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        let previousFeed = ReaderContentLoader.feedEntryRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmark
            ReaderContentLoader.historyRealmConfiguration = previousHistory
            ReaderContentLoader.feedEntryRealmConfiguration = previousFeed
        }
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        await ReaderContentLoader.resetTransientCachesForTesting()
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let url = URL(string: "https://example.com/\(UUID().uuidString)")!
        let missing = try await ReaderContentLoader.lookupStoredContent(url: url)
        XCTAssertNil(missing)
        let first = try await ReaderContentLoader.load(url: url, persist: true, countsAsHistoryVisit: true)
        let key = try XCTUnwrap(first?.compoundKey)
        await realm.asyncRefresh()
        let stored = try XCTUnwrap(realm.object(ofType: HistoryRecord.self, forPrimaryKey: key))
        let fullBody = Data("<article>Captured full article.</article>".utf8)
        try realm.write {
            stored.title = "Captured title"
            stored.content = fullBody
            stored.rssContainsFullContent = true
            stored.isReaderModeByDefault = true
            stored.refreshChangeMetadata(explicitlyModified: true)
        }
        let second = try await ReaderContentLoader.load(url: url, persist: true, countsAsHistoryVisit: true)
        XCTAssertEqual(second?.compoundKey, key)
        XCTAssertEqual(second?.title, "Captured title")
        XCTAssertEqual(second?.content, fullBody)
        XCTAssertEqual(second?.rssContainsFullContent, true)
        XCTAssertEqual(second?.isReaderModeByDefault, true)
        let lookedUp = try await ReaderContentLoader.lookupStoredContent(url: url)
        XCTAssertEqual(lookedUp?.compoundKey, key)
        await realm.asyncRefresh()
        XCTAssertEqual(realm.objects(HistoryRecord.self).count, 1)
        await ReaderContentLoader.resetTransientCachesForTesting()
    }

    @MainActor
    private func guardedWriteFixture() async throws -> (Realm, HistoryRecord) {
        var configuration = Realm.Configuration(
            inMemoryIdentifier: "GuardedContentWrite-\(UUID().uuidString)",
            objectTypes: [HistoryRecord.self]
        )
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let capturedConfiguration = configuration
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: capturedConfiguration)
        }
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let record = HistoryRecord()
        record.url = URL(string: "https://example.com/exact-write")!
        record.title = "Original"
        record.updateCompoundKey()
        try realm.write { realm.add(record) }
        return (realm, record)
    }

    @MainActor
    func testLiveManagedContentWritesInsideOwnedTransaction() async throws {
        let (realm, record) = try await guardedWriteFixture()
        try await record.asyncWrite { targetRealm, content in
            XCTAssertTrue(targetRealm.isInWriteTransaction)
            content.title = "Edited"
            content.refreshChangeMetadata(explicitlyModified: true)
        }
        realm.refresh()
        XCTAssertEqual(record.title, "Edited")
        XCTAssertEqual(realm.objects(BigSyncPendingMutation.self).count, 1)
    }

    @MainActor
    func testFrozenLiveRowWritesWithoutRefreshingFrozenRealm() async throws {
        let (realm, record) = try await guardedWriteFixture()
        let frozen = record.freeze()
        try await frozen.asyncWrite { targetRealm, content in
            XCTAssertTrue(targetRealm.isInWriteTransaction)
            content.title = "Edited"
            content.refreshChangeMetadata(explicitlyModified: true)
        }
        realm.refresh()
        XCTAssertEqual(record.title, "Edited")
        XCTAssertEqual(frozen.title, "Original")
        XCTAssertEqual(realm.objects(BigSyncPendingMutation.self).count, 1)
    }

    @MainActor
    func testFrozenDeletedRowDoesNotRunMutation() async throws {
        let (realm, record) = try await guardedWriteFixture()
        let frozen = record.freeze()
        try realm.write { realm.delete(record) }
        XCTAssertFalse(frozen.isInvalidated, "Historical frozen row remains readable.")
        try await frozen.asyncWrite { _, _ in
            XCTFail("A physically deleted row must not run the mutation.")
        }
        realm.refresh()
        XCTAssertTrue(realm.objects(HistoryRecord.self).isEmpty)
    }

    @MainActor
    private func assertSuspendedWriteRejectsReplacement(
        frozen: Bool, recreate: Bool, replaceURL: Bool
    ) async throws {
        let (realm, record) = try await guardedWriteFixture()
        let source = frozen ? record.freeze() : record
        let configuration = realm.configuration
        let key = record.compoundKey
        let originalURL = record.url
        let replacementURL = replaceURL ? URL(string: "https://example.com/replacement")! : originalURL
        let replacementBody = Data("<article>Replacement body.</article>".utf8)
        // Open the actual writer before holding its transaction. Its queued
        // begin ticket cannot be admitted until we commit the replacement.
        try await { @RealmBackgroundActor in
            let writer = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
            try writer.beginWrite()
        }()
        let submitted = expectation(description: "captured source write submitted")
        let task = Task { @MainActor in
            try await RealmWriteSubmissionObservation.$willSubmit.withValue({ submitted.fulfill() }) {
                try await source.asyncWrite { _, content in
                    XCTFail("A replacement must not receive the captured source body")
                    content.content = Data("<article>Stale captured body.</article>".utf8)
                    content.rssContainsFullContent = true
                    content.refreshChangeMetadata(explicitlyModified: true)
                }
            }
        }
        await fulfillment(of: [submitted], timeout: 3)
        do {
            try await { @RealmBackgroundActor in
                let writer = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
                defer { if writer.isInWriteTransaction { writer.cancelWrite() } }
                let original = try XCTUnwrap(writer.object(ofType: HistoryRecord.self, forPrimaryKey: key))
                let replacement: HistoryRecord
                if recreate {
                    writer.delete(original)
                    replacement = HistoryRecord()
                    replacement.compoundKey = key
                    writer.add(replacement)
                } else {
                    replacement = original
                }
                replacement.url = replacementURL
                replacement.title = "Replacement"
                replacement.content = replacementBody
                try writer.commitWrite()
            }()
        } catch {
            task.cancel()
            _ = try? await task.value
            throw error
        }
        try await task.value
        realm.refresh()
        let replacement = try XCTUnwrap(realm.object(ofType: HistoryRecord.self, forPrimaryKey: key))
        XCTAssertEqual(replacement.url, replacementURL)
        XCTAssertEqual(replacement.title, "Replacement")
        XCTAssertEqual(replacement.content, replacementBody)
        XCTAssertFalse(replacement.rssContainsFullContent)
        XCTAssertTrue(realm.objects(BigSyncPendingMutation.self).isEmpty)
    }

    @MainActor
    func testLiveWriteDoesNotMutateSameKeyRecreatedRow() async throws {
        try await assertSuspendedWriteRejectsReplacement(frozen: false, recreate: true, replaceURL: false)
    }

    @MainActor
    func testFrozenWriteDoesNotMutateSameKeyRecreatedRow() async throws {
        try await assertSuspendedWriteRejectsReplacement(frozen: true, recreate: true, replaceURL: false)
    }

    @MainActor
    func testLiveWriteDoesNotMutateSameKeyRecreatedRowWithDifferentURL() async throws {
        try await assertSuspendedWriteRejectsReplacement(frozen: false, recreate: true, replaceURL: true)
    }

    @MainActor
    func testFrozenWriteDoesNotMutateSameKeyRecreatedRowWithDifferentURL() async throws {
        try await assertSuspendedWriteRejectsReplacement(frozen: true, recreate: true, replaceURL: true)
    }

    @MainActor
    func testLiveWriteDoesNotApplyCapturedBodyAfterURLReplacement() async throws {
        try await assertSuspendedWriteRejectsReplacement(frozen: false, recreate: false, replaceURL: true)
    }

    @MainActor
    func testFrozenWriteDoesNotApplyCapturedBodyAfterURLReplacement() async throws {
        try await assertSuspendedWriteRejectsReplacement(frozen: true, recreate: false, replaceURL: true)
    }

    @MainActor
    func testAlreadyInvalidatedRowDoesNotReadIdentityOrRunMutation() async throws {
        let (realm, record) = try await guardedWriteFixture()
        try realm.write { realm.delete(record) }
        XCTAssertTrue(record.isInvalidated)
        try await record.asyncWrite { _, _ in XCTFail("Invalidated input must be ignored") }
        XCTAssertTrue(realm.objects(HistoryRecord.self).isEmpty)
    }

    @MainActor
    func testUnmanagedContentDoesNotOpenDefaultStorage() async throws {
        let (realm, stored) = try await guardedWriteFixture()
        let previous = Realm.Configuration.defaultConfiguration
        Realm.Configuration.defaultConfiguration = realm.configuration
        defer { Realm.Configuration.defaultConfiguration = previous }
        let record = HistoryRecord()
        record.url = stored.url
        record.updateCompoundKey()
        XCTAssertEqual(record.compoundKey, stored.compoundKey)
        try await record.asyncWrite { _, content in
            XCTFail("Unmanaged input cannot nominate a same-key row in default storage")
            content.title = "Unexpected default-store write"
            content.refreshChangeMetadata(explicitlyModified: true)
        }
        realm.refresh()
        XCTAssertNil(record.realm)
        XCTAssertEqual(stored.title, "Original")
        XCTAssertTrue(realm.objects(BigSyncPendingMutation.self).isEmpty)
    }

    @MainActor
    func testPreCancelledWriteLeavesOriginalContentUnchanged() async throws {
        let (realm, record) = try await guardedWriteFixture()
        let cancelled = await Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try await record.asyncWrite { _, _ in XCTFail("Cancelled write must not mutate") }
                return false
            } catch is CancellationError {
                return true
            } catch {
                XCTFail("Unexpected error: \(error)")
                return false
            }
        }.value
        XCTAssertTrue(cancelled)
        realm.refresh()
        XCTAssertEqual(record.title, "Original")
        XCTAssertTrue(realm.objects(BigSyncPendingMutation.self).isEmpty)
    }

    @MainActor
    func testMediaStatusGetOrCreatePrefersLiveLegacyOverDeletedPrimary() async throws {
        var configuration = Realm.Configuration(
            inMemoryIdentifier: "MediaStatusPrecedence-\(UUID().uuidString)",
            objectTypes: [MediaStatus.self]
        )
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let capturedConfiguration = configuration
        let previousConfiguration = LibraryDataManager.realmConfiguration
        LibraryDataManager.realmConfiguration = configuration
        defer { LibraryDataManager.realmConfiguration = previousConfiguration }
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: capturedConfiguration)
        }
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)

        // 1. Deleted primary v2 row + live matching legacy row -> prefer live legacy without resurrecting primary.
        let liveLegacyURL = try XCTUnwrap(URL(string: "https://example.com/media/live-legacy"))
        let liveLegacyPrimaryKey = MediaStatus.makeCompoundKey(url: liveLegacyURL)
        let liveLegacyKey = ReaderPersistentIdentity.legacy(liveLegacyURL.absoluteString)
        try realm.write {
            let primary = MediaStatus()
            primary.url = liveLegacyURL
            primary.compoundKey = liveLegacyPrimaryKey
            primary.isDeleted = true
            realm.add(primary)

            let legacy = MediaStatus()
            legacy.url = liveLegacyURL
            legacy.compoundKey = liveLegacyKey
            legacy.isDeleted = false
            legacy.providerMediaID = "legacy-provider"
            realm.add(legacy)
        }

        let liveLegacyResult = try await { @RealmBackgroundActor in
            let resolved = try await MediaStatus.getOrCreate(url: liveLegacyURL)
            return (resolved.compoundKey, resolved.isDeleted, resolved.providerMediaID)
        }()
        XCTAssertEqual(liveLegacyResult.0, liveLegacyKey)
        XCTAssertFalse(liveLegacyResult.1)
        XCTAssertEqual(liveLegacyResult.2, "legacy-provider")
        realm.refresh()
        XCTAssertEqual(realm.object(ofType: MediaStatus.self, forPrimaryKey: liveLegacyPrimaryKey)?.isDeleted, true)
        XCTAssertTrue(realm.objects(BigSyncPendingMutation.self).isEmpty)

        // 2. Deleted primary v2 row + deleted matching legacy row -> resurrect primary, keep legacy deleted.
        let bothDeletedURL = try XCTUnwrap(URL(string: "https://example.com/media/both-deleted"))
        let bothDeletedPrimaryKey = MediaStatus.makeCompoundKey(url: bothDeletedURL)
        let bothDeletedLegacyKey = ReaderPersistentIdentity.legacy(bothDeletedURL.absoluteString)
        try realm.write {
            let primary = MediaStatus()
            primary.url = bothDeletedURL
            primary.compoundKey = bothDeletedPrimaryKey
            primary.isDeleted = true
            realm.add(primary)

            let legacy = MediaStatus()
            legacy.url = bothDeletedURL
            legacy.compoundKey = bothDeletedLegacyKey
            legacy.isDeleted = true
            realm.add(legacy)
        }

        let bothDeletedResult = try await { @RealmBackgroundActor in
            let resolved = try await MediaStatus.getOrCreate(url: bothDeletedURL)
            return (resolved.compoundKey, resolved.isDeleted)
        }()
        XCTAssertEqual(bothDeletedResult.0, bothDeletedPrimaryKey)
        XCTAssertFalse(bothDeletedResult.1)
        realm.refresh()
        XCTAssertEqual(realm.object(ofType: MediaStatus.self, forPrimaryKey: bothDeletedPrimaryKey)?.isDeleted, false)
        XCTAssertEqual(realm.object(ofType: MediaStatus.self, forPrimaryKey: bothDeletedLegacyKey)?.isDeleted, true)

        // 3. Deleted primary v2 row + live colliding-URL legacy row -> ignore colliding legacy and resurrect primary.
        let collisionTargetURL = try XCTUnwrap(URL(string: "https://example.com/articles/14fvu6x"))
        let collisionOtherURL = try XCTUnwrap(URL(string: "https://example.com/articles/1ufqmqw"))
        let collisionPrimaryKey = MediaStatus.makeCompoundKey(url: collisionTargetURL)
        let collisionLegacyKey = ReaderPersistentIdentity.legacy(collisionTargetURL.absoluteString)
        XCTAssertEqual(collisionLegacyKey, ReaderPersistentIdentity.legacy(collisionOtherURL.absoluteString))
        try realm.write {
            let primary = MediaStatus()
            primary.url = collisionTargetURL
            primary.compoundKey = collisionPrimaryKey
            primary.isDeleted = true
            realm.add(primary)

            let collidingLegacy = MediaStatus()
            collidingLegacy.url = collisionOtherURL
            collidingLegacy.compoundKey = collisionLegacyKey
            collidingLegacy.isDeleted = false
            realm.add(collidingLegacy)
        }

        let collisionResult = try await { @RealmBackgroundActor in
            let resolved = try await MediaStatus.getOrCreate(url: collisionTargetURL)
            return (resolved.compoundKey, resolved.isDeleted)
        }()
        XCTAssertEqual(collisionResult.0, collisionPrimaryKey)
        XCTAssertFalse(collisionResult.1)

        // 4. Missing primary v2 row + deleted matching legacy row -> resurrect legacy.
        let onlyDeletedLegacyURL = try XCTUnwrap(URL(string: "https://example.com/media/only-deleted-legacy"))
        let onlyDeletedLegacyKey = ReaderPersistentIdentity.legacy(onlyDeletedLegacyURL.absoluteString)
        try realm.write {
            let legacy = MediaStatus()
            legacy.url = onlyDeletedLegacyURL
            legacy.compoundKey = onlyDeletedLegacyKey
            legacy.isDeleted = true
            realm.add(legacy)
        }

        let onlyDeletedLegacyResult = try await { @RealmBackgroundActor in
            let resolved = try await MediaStatus.getOrCreate(url: onlyDeletedLegacyURL)
            return (resolved.compoundKey, resolved.isDeleted)
        }()
        XCTAssertEqual(onlyDeletedLegacyResult.0, onlyDeletedLegacyKey)
        XCTAssertFalse(onlyDeletedLegacyResult.1)
    }
}
