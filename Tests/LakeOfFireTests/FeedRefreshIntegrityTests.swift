import BigSyncKit
import Foundation
import RealmSwift
import RealmSwiftGaps
import XCTest
@testable import LakeOfFireContent

final class FeedRefreshIntegrityTests: XCTestCase {
    func testParseManabiAtomCollectionsRejectsForeignNamespaceAndPreservesManabi() {
        let foreignAtom = Data("""
            <feed xmlns="http://www.w3.org/2005/Atom" xmlns:other="https://example.com/other" xmlns:manabi="https://example.com/not-manabi">
                <other:collection scheme="https://example.com/s" id="foreign" title="Foreign"/>
                <manabi:collection scheme="https://example.com/s" id="spoofed" title="Spoofed"/>
                <collection scheme="https://example.com/s" id="bare" title="Bare"/>
            </feed>
            """.utf8)
        XCTAssertTrue(parseManabiAtomCollections(from: foreignAtom).isEmpty)

        let manabiAtom = Data("""
            <feed xmlns="http://www.w3.org/2005/Atom" xmlns:manabi="https://manabi.io/feed">
                <manabi:collection scheme="https://example.com/s" id="series-1" title="Manabi Series"/>
            </feed>
            """.utf8)
        let parsed = parseManabiAtomCollections(from: manabiAtom)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.term, "series-1")
        XCTAssertEqual(parsed.first?.title, "Manabi Series")

        let undeclaredManabiPrefix = Data("""
            <feed xmlns="http://www.w3.org/2005/Atom">
                <manabi:collection scheme="https://example.com/s" id="legacy-1" title="Legacy Manabi"/>
                <other:collection scheme="https://example.com/s" id="other-1" title="Other Prefix"/>
            </feed>
            """.utf8)
        let fallbackParsed = parseManabiAtomCollections(from: undeclaredManabiPrefix)
        XCTAssertEqual(fallbackParsed.count, 1)
        XCTAssertEqual(fallbackParsed.first?.term, "legacy-1")
    }

    func testSharedArticleKeepsIndependentFeedMembershipAndReaderState() throws {
        let realm = try Realm(configuration: configuration())
        let firstID = UUID()
        let secondID = UUID()
        let article = FeedEntry()
        article.feedID = firstID
        article.url = try XCTUnwrap(URL(string: "https://example.com/shared-article"))
        article.title = "First feed"
        article.autoOpenMediaPlayer = true
        article.isPhysicalMedia = true
        article.primaryMediaIdentity = "selected-audio"
        article.primaryMediaSourceURL = try XCTUnwrap(URL(string: "https://example.com/audio.mp3"))
        article.primaryMediaLastPlaybackTime = 42
        article.primaryMediaDuration = 96
        article.offlineMediaID = "downloaded-audio"
        article.updateCompoundKey()
        let issuedKey = article.compoundKey
        try realm.write { realm.add(article) }

        let second = FeedEntry()
        second.feedID = secondID
        second.url = article.url
        second.title = "Second feed"
        let secondBatch = FeedEntryRefreshBatch(entries: [second], feedID: secondID, deleteOrphans: true, in: realm)
        let secondKey = try XCTUnwrap(realm.write {
            try secondBatch.persist(in: realm, containsFullContent: false).first
        }).sourceKey
        XCTAssertNotEqual(issuedKey, secondKey)

        let refresh = FeedEntry()
        refresh.feedID = firstID
        refresh.url = article.url
        refresh.title = "First feed updated"
        let firstBatch = FeedEntryRefreshBatch(entries: [refresh], feedID: firstID, deleteOrphans: true, in: realm)
        _ = try realm.write { try firstBatch.persist(in: realm, containsFullContent: false) }

        XCTAssertFalse(article.isDeleted)
        XCTAssertEqual(article.compoundKey, issuedKey)
        XCTAssertEqual(article.feedID, firstID)
        XCTAssertEqual(article.title, "First feed updated")
        XCTAssertTrue(article.autoOpenMediaPlayer)
        XCTAssertTrue(article.isPhysicalMedia)
        XCTAssertEqual(article.primaryMediaIdentity, "selected-audio")
        XCTAssertEqual(article.primaryMediaSourceURL?.absoluteString, "https://example.com/audio.mp3")
        XCTAssertEqual(article.primaryMediaLastPlaybackTime, 42)
        XCTAssertEqual(article.primaryMediaDuration, 96)
        XCTAssertEqual(article.offlineMediaID, "downloaded-audio")
        let secondStored = try XCTUnwrap(realm.object(ofType: FeedEntry.self, forPrimaryKey: secondKey))
        XCTAssertFalse(secondStored.isDeleted)
        XCTAssertEqual(secondStored.feedID, secondID)
        XCTAssertEqual(secondStored.title, "Second feed")
    }

    func testDeletedLegacyEntryCannotReturnUnderCanonicalKeyWhileWaitingForWriter() throws {
        let realm = try Realm(configuration: configuration())
        let feedID = UUID()
        let url = try XCTUnwrap(URL(string: "https://example.com/deleted"))
        let prior = FeedEntry()
        prior.feedID = feedID
        prior.url = url
        prior.compoundKey = try XCTUnwrap(legacyReaderContentCompoundKey(url: url, html: nil))
        try realm.write { realm.add(prior) }

        let incoming = FeedEntry()
        incoming.feedID = feedID
        incoming.url = url
        incoming.updateCompoundKey()
        XCTAssertNotEqual(prior.compoundKey, incoming.compoundKey)
        let batch = FeedEntryRefreshBatch(entries: [incoming], feedID: feedID, deleteOrphans: true, in: realm)
        try realm.write { realm.delete(prior) }

        let payloads = try realm.write { try batch.persist(in: realm, containsFullContent: false) }
        XCTAssertTrue(payloads.isEmpty)
        XCTAssertTrue(realm.objects(FeedEntry.self).isEmpty)
    }

    func testDeletedScopedMembershipCannotReclaimVacatedPrimaryKey() throws {
        let realm = try Realm(configuration: configuration())
        let feedID = UUID()
        let url = try XCTUnwrap(URL(string: "https://example.com/shared"))
        let primary = FeedEntry()
        primary.feedID = UUID()
        primary.url = url
        primary.updateCompoundKey()
        try realm.write { realm.add(primary) }

        func makeBatch() -> FeedEntryRefreshBatch {
            let entry = FeedEntry()
            entry.feedID = feedID
            entry.url = url
            return FeedEntryRefreshBatch(entries: [entry], feedID: feedID, deleteOrphans: false, in: realm)
        }
        let first = makeBatch()
        _ = try realm.write { try first.persist(in: realm, containsFullContent: false) }
        XCTAssertEqual(realm.objects(FeedEntry.self).count, 2)
        let pending = makeBatch()
        try realm.write { realm.delete(realm.objects(FeedEntry.self)) }
        let payloads = try realm.write { try pending.persist(in: realm, containsFullContent: false) }
        XCTAssertTrue(payloads.isEmpty)
        XCTAssertTrue(realm.objects(FeedEntry.self).isEmpty)
    }

    func testRefreshPreservesEditAdmittedAfterParsing() throws {
        let realm = try Realm(configuration: configuration())
        let original = FeedEntry()
        let feedID = UUID()
        original.feedID = feedID
        original.url = try XCTUnwrap(URL(string: "https://example.com/item"))
        original.updateCompoundKey()
        try realm.write { realm.add(original) }

        let incoming = FeedEntry()
        incoming.feedID = feedID
        incoming.url = original.url
        incoming.title = "Parsed title"
        let batch = FeedEntryRefreshBatch(entries: [incoming], feedID: feedID, deleteOrphans: true, in: realm)
        try realm.write {
            original.title = "Newer edit"
            original.modifiedAt = original.modifiedAt.addingTimeInterval(1)
        }
        let payloads = try realm.write { try batch.persist(in: realm, containsFullContent: false) }
        XCTAssertTrue(payloads.isEmpty)
        XCTAssertFalse(original.isDeleted)
        XCTAssertEqual(original.title, "Newer edit")
    }

    func testPruningChecksCurrentPreferenceAndPreservesNewerCollectionEdits() throws {
        let realm = try Realm(configuration: configuration())
        let feedID = UUID()
        let entry = FeedEntry()
        entry.feedID = feedID
        entry.url = try XCTUnwrap(URL(string: "https://example.com/article"))
        entry.updateCompoundKey()

        let existing = FeedEntryCollection()
        existing.feedID = feedID
        existing.scheme = "series"
        existing.term = "term"
        existing.title = "Original"
        existing.updateCompoundKey()
        try realm.write {
            realm.add(entry)
            realm.add(existing)
        }
        let batch = FeedEntryRefreshBatch(entries: [], feedID: feedID, deleteOrphans: true, in: realm)
        let collections = FeedCollectionRefreshBatch(feedID: feedID, in: realm)

        let parsed = FeedEntryCollection()
        parsed.feedID = feedID
        parsed.scheme = existing.scheme
        parsed.term = existing.term
        parsed.title = "Fetched"
        parsed.updateCompoundKey()
        try realm.write {
            existing.title = "Newer edit"
            existing.modifiedAt = existing.modifiedAt.addingTimeInterval(1)
        }
        try realm.write {
            _ = try batch.persist(in: realm, containsFullContent: false, allowsPruning: false)
            try collections.persist([parsed], deleteOrphans: true, in: realm)
            try collections.persist([], deleteOrphans: true, in: realm)
        }
        XCTAssertFalse(entry.isDeleted)
        XCTAssertFalse(existing.isDeleted)
        XCTAssertEqual(existing.title, "Newer edit")
    }

    func testFeedProjectionPreservesManualMetadataAndRefreshesFeedOwnedFields() throws {
        let prior = FeedEntry()
        prior.title = "Original title"
        prior.author = "Original author"
        prior.imageUrl = try XCTUnwrap(URL(string: "https://example.com/original.png"))
        let incoming = FeedEntry()
        incoming.title = "Updated title"
        incoming.author = "Updated author"
        incoming.imageUrl = try XCTUnwrap(URL(string: "https://example.com/updated.png"))
        let customImage = try XCTUnwrap(URL(string: "https://example.com/custom.png"))
        let bookmark = Bookmark()
        bookmark.title = "My title"
        bookmark.author = prior.author
        bookmark.imageUrl = customImage

        XCTAssertTrue(applyPayload(
            FeedEntryPayload(entry: incoming, containsFullContent: false),
            to: bookmark, previous: FeedMirrorMetadata(entry: prior)
        ))
        XCTAssertEqual(bookmark.title, "My title")
        XCTAssertEqual(bookmark.author, "Updated author")
        XCTAssertEqual(bookmark.imageUrl, customImage)
    }

    @MainActor
    private func withFeed(
        fileBacked: Bool = false,
        _ run: @MainActor (Realm.Configuration, Realm, Feed, FeedEntry) async throws -> Void
    ) async throws {
        let config = configuration(fileBacked: fileBacked)
        let recovery = LocalFeedMirrorTransition.configuration(for: config)
        addTeardownBlock {
            for store in [config, recovery] {
                _ = await RealmBackgroundActor.shared.removeCachedRealm(for: store)
                if fileBacked { _ = try? Realm.deleteFiles(for: store) }
            }
        }
        let savedEntries = ReaderContentLoader.feedEntryRealmConfiguration
        let savedBookmarks = ReaderContentLoader.bookmarkRealmConfiguration
        let savedHistory = ReaderContentLoader.historyRealmConfiguration
        let savedOverride = makeFeedSessionOverrideForTesting
        defer {
            ReaderContentLoader.feedEntryRealmConfiguration = savedEntries
            ReaderContentLoader.bookmarkRealmConfiguration = savedBookmarks
            ReaderContentLoader.historyRealmConfiguration = savedHistory
            makeFeedSessionOverrideForTesting = savedOverride
            RefreshIntegrityURLProtocol.response = nil
        }
        ReaderContentLoader.feedEntryRealmConfiguration = config
        ReaderContentLoader.bookmarkRealmConfiguration = config
        ReaderContentLoader.historyRealmConfiguration = config
        addTeardownBlock { await ReaderContentLoader.resetTransientCachesForTesting() }
        makeFeedSessionOverrideForTesting = {
            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [RefreshIntegrityURLProtocol.self]
            return URLSession(configuration: session)
        }

        let realm = try await Realm(configuration: config, actor: MainActor.shared)
        let feed = Feed()
        feed.rssUrl = try XCTUnwrap(URL(string: "https://example.com/news/feed.xml"))
        feed.deleteOrphans = true
        let cached = FeedEntry()
        cached.feedID = feed.id
        cached.url = try XCTUnwrap(URL(string: "https://example.com/older"))
        cached.updateCompoundKey()
        try realm.write {
            realm.add(feed)
            realm.add(cached)
        }

        try await run(config, realm, feed, cached)
    }

    @MainActor
    func testRSSMediaResolvesAgainstDocumentAndPrefersFullWebImages() async throws {
        try await withFeed { config, realm, feed, _ in
            let rss = """
            <rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/"><channel><title>Feed</title>
            <item><title>Full</title><link>one</link>
              <enclosure type="image/png" url="ftp://example.com/legacy.png" length="20"/>
              <media:thumbnail url="small.jpg"/>
              <media:content type="IMAGE/PNG" url="images/cover?x=a%2Fb&amp;y=2"/>
              <media:subTitle type="text/vtt" lang="en" href="captions/one.vtt"/>
            </item>
            <item><title>Nested</title><link>two</link>
              <media:content medium="video" url="movie.mp4"><media:thumbnail url="../cover.jpg"/></media:content>
            </item>
            <item><title>Thumbnail</title><link>three</link>
              <media:thumbnail url="file:///invalid.png"/><media:thumbnail url="//cdn.example.com/small.png"/>
            </item>
            <item><title>Medium</title><link>four</link><media:content medium="image" url="cover"/></item>
            <item><title>Enclosure</title><link>five</link><enclosure type="image/jpeg" url="art.jpg" length="20"/></item>
            </channel></rss>
            """
            RefreshIntegrityURLProtocol.response = (Data(rss.utf8), ["Content-Type": "application/rss+xml"])
            try await feed.freeze().fetch(realmConfiguration: config)
            await realm.asyncRefresh()
            let entries = realm.objects(FeedEntry.self)
            func image(_ title: String) -> String? {
                entries.first { $0.title == title }?.imageUrl?.absoluteString
            }
            XCTAssertEqual(image("Full"), "https://example.com/news/images/cover?x=a%2Fb&y=2")
            XCTAssertEqual(entries.first { $0.title == "Full" }?.audioSubtitlesURL?.absoluteString,
                           "https://example.com/news/captions/one.vtt")
            XCTAssertEqual(image("Nested"), "https://example.com/cover.jpg")
            XCTAssertEqual(image("Thumbnail"), "https://cdn.example.com/small.png")
            XCTAssertEqual(image("Medium"), "https://example.com/news/cover")
            XCTAssertEqual(image("Enclosure"), "https://example.com/news/art.jpg")
        }
    }

    @MainActor
    func testInterruptedRSSBatchKeepsOrphansAndRetryUsesOriginalMembership() async throws {
        try await withFeed { config, realm, feed, cached in
            let later = FeedEntry()
            later.feedID = feed.id
            later.url = try XCTUnwrap(URL(string: "https://example.com/news/0"))
            later.updateCompoundKey()
            let laterKey = later.compoundKey
            later.title = "Old title"
            later.author = "Old author"
            later.imageUrl = URL(string: "https://example.com/old.jpg")
            let bookmark = Bookmark()
            let history = HistoryRecord()
            for mirror in [bookmark, history] {
                mirror.url = later.url
                mirror.updateCompoundKey()
                mirror.title = later.title
                mirror.author = later.author
                mirror.imageUrl = later.imageUrl
            }
            let edited = FeedEntry()
            edited.feedID = feed.id
            edited.url = try XCTUnwrap(URL(string: "https://example.com/news/4"))
            edited.updateCompoundKey()
            edited.title = "Old title"
            let custom = Bookmark()
            custom.url = edited.url
            custom.updateCompoundKey()
            custom.title = "Personal title"
            try realm.write {
                realm.add(edited)
                realm.add(custom)
                realm.add(bookmark)
                realm.add(history)
                feed.lastFetchedRSSURL = feed.rssUrl
                feed.lastFetchedETag = "old"
                realm.add(later)
            }
            let items = (0..<130).map { index in
                let extra = index == 0
                    ? "<author>New author</author><enclosure type='image/jpeg' url='https://example.com/new.jpg' length='20'/>"
                    : ""
                return "<item><title>Article \(index)</title><link>\(index)</link>\(extra)</item>"
            }.joined(separator: "\n")
            let duplicate = "<item><title>Superseded</title><link>0</link></item>"
            let rss = """
            <?xml version="1.0" encoding="UTF-8"?>
            <rss version="2.0"><channel><title>Feed</title>
            \(items)
            \(duplicate)
            </channel></rss>
            """
            RefreshIntegrityURLProtocol.response = (Data(rss.utf8), ["ETag": "new", "Content-Type": "application/rss+xml"])
            addTeardownBlock { await { @RealmBackgroundActor in rssFeedPersistBatchGateForTesting = nil }() }
            await { @RealmBackgroundActor in
                rssFeedPersistBatchGateForTesting = { _, count in
                    XCTAssertEqual(count, 128)
                    throw CancellationError()
                }
            }()
            do {
                try await feed.freeze().fetch(realmConfiguration: config)
                XCTFail("The interrupted batch must stop before pruning")
            } catch is CancellationError { }
            catch {
                XCTFail("Initial interrupted refresh failed before the batch gate: \(error)")
                return
            }
            await realm.asyncRefresh()
            XCTAssertFalse(cached.isDeleted)
            XCTAssertNil(feed.lastFetchedETag)
            XCTAssertNil(feed.lastFetchedRSSURL)
            XCTAssertEqual(realm.objects(FeedEntry.self).count, 129)
            XCTAssertEqual(bookmark.title, "Old title")
            XCTAssertEqual(history.title, "Old title")
            try realm.write { history.author = "Personal author" }

            // Delete a pending member between commits. A new snapshot for
            // the second chunk would incorrectly bring this entry back.
            try realm.write {
                let pending = FeedEntry()
                pending.feedID = feed.id
                pending.url = URL(string: "https://example.com/news/1")!
                pending.updateCompoundKey()
                realm.add(pending, update: .modified)
            }
            await { @RealmBackgroundActor in
                rssFeedPersistBatchGateForTesting = { writer, _ in
                    let pending = try XCTUnwrap(writer.objects(FeedEntry.self).first { $0.url.lastPathComponent == "1" })
                    try writer.write { writer.delete(pending) }
                }
            }()
            try await feed.freeze().fetch(realmConfiguration: config)
            await realm.asyncRefresh()
            XCTAssertTrue(cached.isDeleted)
            XCTAssertFalse(realm.objects(FeedEntry.self).contains { $0.url.lastPathComponent == "1" })
            XCTAssertEqual(realm.object(ofType: FeedEntry.self, forPrimaryKey: laterKey)?.title, "Article 0")
            XCTAssertEqual(bookmark.title, "Article 0")
            XCTAssertEqual(history.title, "Article 0")
            XCTAssertEqual(bookmark.author, "New author")
            XCTAssertEqual(history.author, "Personal author")
            XCTAssertEqual(bookmark.imageUrl?.absoluteString, "https://example.com/new.jpg")
            XCTAssertEqual(history.imageUrl, bookmark.imageUrl)
            XCTAssertEqual(custom.title, "Personal title")
            XCTAssertEqual(edited.title, "Article 4")
            XCTAssertEqual(feed.lastFetchedETag, "new")
        }
    }

#if DEBUG
    @MainActor
    func testInterruptedMirrorCommitReopensBeforeANewerFeedRevision() async throws {
        try await interruptMirrorCommit(replaceEntry: false)
    }

    @MainActor
    func testPlaybackPreferenceDoesNotStrandAnInterruptedMetadataUpdate() async throws {
        try await interruptMirrorCommit(replaceEntry: false, editPlayback: true)
    }

    @MainActor
    func testInterruptedMirrorCommitCannotAdvanceAReplacementSourceRow() async throws {
        try await interruptMirrorCommit(replaceEntry: true)
    }

    @MainActor
    private func interruptMirrorCommit(replaceEntry: Bool, editPlayback: Bool = false) async throws {
        try await withFeed(fileBacked: true) { config, source, feed, entry in
            let recovery = LocalFeedMirrorTransition.configuration(for: config)
            let destination = configuration(fileBacked: true)
            addTeardownBlock {
                _ = await RealmBackgroundActor.shared.removeCachedRealm(for: destination)
                _ = try? Realm.deleteFiles(for: destination)
            }
            ReaderContentLoader.bookmarkRealmConfiguration = destination
            ReaderContentLoader.historyRealmConfiguration = destination
            let mirrors = try await Realm(configuration: destination, actor: MainActor.shared)
            let bookmark = Bookmark()
            let history = HistoryRecord()
            try source.write { entry.title = "A" }
            try mirrors.write {
                for item in [bookmark, history] {
                    item.url = entry.url
                    item.updateCompoundKey()
                    item.title = "A"
                }
                mirrors.add(bookmark)
                mirrors.add(history)
            }
            func serve(_ revision: String) {
                let rss = """
                <rss version="2.0"><channel><title>News</title>
                <item><link>https://example.com/older</link><title>\(revision)</title>
                <author>By \(revision)</author></item></channel></rss>
                """
                RefreshIntegrityURLProtocol.response = (Data(rss.utf8),
                    ["ETag": revision, "Content-Type": "application/rss+xml"])
            }
            serve("B")
            do {
                try await FeedMirrorTestHooks.$afterMirrorCommit.withValue({ throw CancellationError() }) {
                    try await feed.freeze().fetch(realmConfiguration: config)
                }
                XCTFail("Expected interruption after the external mirror commit")
            } catch is CancellationError {}
            await source.asyncRefresh()
            await mirrors.asyncRefresh()
            XCTAssertEqual(entry.title, "A")
            XCTAssertNil(feed.lastFetchedETag)
            XCTAssertEqual(bookmark.title, "B")
            XCTAssertEqual(history.author, "By B")
            let journalID = bookmark.objectSchema.className + "." + bookmark.compoundKey
            let journal = try XCTUnwrap(mirrors.object(ofType: BigSyncPendingMutation.self, forPrimaryKey: journalID))
            XCTAssertEqual(journal.changedAt, bookmark.modifiedAt)
            let initialChange = journal.changedAt
            if editPlayback {
                try source.write {
                    entry.autoOpenMediaPlayer = true
                    try entry.refreshChangeMetadataThrowing(explicitlyModified: true,
                                                           at: entry.modifiedAt.addingTimeInterval(3))
                }
            }
            if replaceEntry {
                // Same primary key, URL, metadata, body and date. Only the
                // physical row can distinguish this cache replacement.
                let replacement = FeedEntry(value: entry)
                try source.write {
                    source.delete(entry)
                    source.add(replacement)
                }
            }
            try mirrors.write {
                history.author = "Personal author"
                try history.refreshChangeMetadataThrowing(explicitlyModified: true)
            }
            // Discard the worker's open handles. The only bridge from B to C
            // is the on-disk receipt, including its physical source revision.
            for store in [config, destination, recovery] {
                let released = await RealmBackgroundActor.shared.removeCachedRealm(for: store)
                XCTAssertTrue(released)
            }
            serve("C")
            try await feed.freeze().fetch(realmConfiguration: config)
            await source.asyncRefresh()
            await mirrors.asyncRefresh()
            XCTAssertEqual(source.objects(FeedEntry.self).first?.title, "C")
            if editPlayback { XCTAssertTrue(entry.autoOpenMediaPlayer) }
            let expected = replaceEntry ? "B" : "C"
            XCTAssertEqual(bookmark.title, expected)
            XCTAssertEqual(bookmark.author, "By " + expected)
            XCTAssertEqual(history.title, expected)
            XCTAssertEqual(journal.changedAt, bookmark.modifiedAt)
            if replaceEntry { XCTAssertEqual(journal.changedAt, initialChange) }
            XCTAssertEqual(history.author, "Personal author")
            XCTAssertEqual(feed.lastFetchedETag, "C")
            let reopened = try await Realm(configuration: recovery, actor: MainActor.shared)
            XCTAssertEqual(reopened.objects(LocalFeedMirrorTransition.self).count, 0)
        }
    }
#endif

    func testMirrorIdentitySurvivesInPlaceSchemaMigrationButRejectsAReplacedFile() throws {
        var config = configuration(fileBacked: true)
        config.deleteRealmIfMigrationNeeded = false
        config.migrationBlock = { _, _ in }
        defer { _ = try? Realm.deleteFiles(for: config) }
        func openAndIdentify(_ config: Realm.Configuration) throws -> Data {
            try autoreleasepool {
                let realm = try Realm(configuration: config)
                defer { realm.invalidate() }
                return try XCTUnwrap(LocalFeedMirrorTransition.physicalIdentity(for: [config]))
            }
        }
        let initial = try openAndIdentify(config)
        config.schemaVersion += 1
        XCTAssertEqual(try openAndIdentify(config), initial)
        // Move the closed test store aside and reopen the same path.
        let original = try XCTUnwrap(config.fileURL)
        let moved = original.appendingPathExtension("retired")
        try FileManager.default.moveItem(at: original, to: moved)
        var retired = config
        retired.fileURL = moved
        defer { _ = try? Realm.deleteFiles(for: retired) }
        XCTAssertNotEqual(try openAndIdentify(config), initial)
    }

    @MainActor
    func testAtomRefreshAdvancesFeedAndSeparateMirrorStoreTogether() async throws {
        try await withFeed { config, realm, feed, entry in
            let mirrorConfig = configuration()
            ReaderContentLoader.bookmarkRealmConfiguration = mirrorConfig
            ReaderContentLoader.historyRealmConfiguration = mirrorConfig
            let mirrors = try await Realm(configuration: mirrorConfig, actor: MainActor.shared)
            let bookmark = Bookmark()
            let history = HistoryRecord()
            try realm.write { entry.title = "Earlier" }
            try mirrors.write {
                for mirror in [bookmark, history] {
                    mirror.url = entry.url
                    mirror.updateCompoundKey()
                    mirror.title = entry.title
                }
                history.author = "My attribution"
                mirrors.add(bookmark)
                mirrors.add(history)
            }
            for revision in ["Next", "Final"] {
                let atom = """
                <feed xmlns="http://www.w3.org/2005/Atom"><title>News</title>
                <entry><id>urn:news:older</id><title>\(revision)</title>
                <link href="https://example.com/older"/><author><name>By \(revision)</name></author>
                </entry></feed>
                """
                RefreshIntegrityURLProtocol.response = (Data(atom.utf8), ["Content-Type": "application/atom+xml"])
                try await feed.freeze().fetch(realmConfiguration: config)
                await realm.asyncRefresh()
                await mirrors.asyncRefresh()
                XCTAssertEqual(entry.title, revision)
                XCTAssertEqual(bookmark.title, revision)
                XCTAssertEqual(history.title, revision)
                XCTAssertEqual(bookmark.author, "By \(revision)")
                XCTAssertEqual(history.author, "My attribution")
            }
        }
    }

    @MainActor
    func testPartialRSSAndAtomDoNotPruneOrInstallValidators() async throws {
        try await withFeed { config, realm, feed, cached in
            let rss = """
            <rss version="2.0"><channel><title>Feed</title>
            <item><title>Kept</title><link>https://example.com/kept</link></item>
            <item><title>Invalid</title></item></channel></rss>
            """
            let atom = """
            <feed xmlns="http://www.w3.org/2005/Atom"><title>Feed</title>
            <entry><id>urn:feed:kept</id><title>Kept</title><link href="https://example.com/kept"/></entry>
            <entry><id>urn:feed:invalid</id><title>Invalid</title></entry></feed>
            """
            for body in [rss, atom] {
                RefreshIntegrityURLProtocol.response = (
                    body: Data(body.utf8),
                    headers: ["ETag": "\"incomplete\"", "Content-Type": "application/xml"]
                )
                try await feed.freeze().fetch(realmConfiguration: config)
                await realm.asyncRefresh()
                XCTAssertFalse(cached.isDeleted)
                XCTAssertNil(feed.lastFetchedETag)
                XCTAssertNil(feed.lastRefreshedEntriesAt)
            }
            RefreshIntegrityURLProtocol.response = (
                body: Data(rss.utf8),
                headers: ["ETag": "\"range\"", "Content-Range": "bytes 0-20/99"]
            )
            do {
                try await feed.freeze().fetch(realmConfiguration: config)
                XCTFail("A range-bearing response cannot refresh a feed")
            } catch FeedError.downloadFailed { }
            await realm.asyncRefresh()
            XCTAssertFalse(cached.isDeleted)
            XCTAssertNil(feed.lastFetchedETag)
        }
    }

    private func configuration(fileBacked: Bool = false) -> Realm.Configuration {
        var config = DefaultRealmConfiguration.configuration
        if fileBacked {
            config.inMemoryIdentifier = nil
            config.fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).realm")
        } else {
            config.fileURL = nil
            config.inMemoryIdentifier = UUID().uuidString
        }
        config.objectTypes = (config.objectTypes ?? []) + [
            Bookmark.self, ContentFile.self, ContentPackageFile.self, HistoryRecord.self
        ]
        configureLakeOfFireMutationTrackingForTesting(&config)
        return config
    }
}

private final class RefreshIntegrityURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var storedResponse: (body: Data, headers: [String: String])?
    static var response: (body: Data, headers: [String: String])? {
        get { lock.withLock { storedResponse } }
        set { lock.withLock { storedResponse = newValue } }
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "example.com" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let reply = Self.response,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                             headerFields: request.httpMethod == "HEAD" ? nil : reply.headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if request.httpMethod != "HEAD" { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
