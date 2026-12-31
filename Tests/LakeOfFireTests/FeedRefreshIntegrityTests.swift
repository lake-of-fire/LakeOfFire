import Foundation
import RealmSwift
import RealmSwiftGaps
import XCTest
@testable import LakeOfFireContent

final class FeedRefreshIntegrityTests: XCTestCase {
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
    func testInterruptedRefreshRecoveryRefreshesStaleMetadataAndPreservesCustomFields() async throws {
        try await withFeed { config, realm, feed, _ in
            let entryURL = try XCTUnwrap(URL(string: "https://example.com/news/article-1"))
            let imageA = try XCTUnwrap(URL(string: "https://example.com/news/a.png"))
            let imageB = try XCTUnwrap(URL(string: "https://example.com/news/b.png"))

            let cached = FeedEntry()
            cached.feedID = feed.id
            cached.url = entryURL
            cached.title = "Title A"
            cached.author = "Author A"
            cached.imageUrl = imageA
            cached.html = "Body A"
            cached.updateCompoundKey()

            let bookmark = Bookmark()
            bookmark.url = entryURL
            bookmark.title = "Title A"
            bookmark.author = "Author A"
            bookmark.imageUrl = imageA
            bookmark.html = "Body A"
            bookmark.explicitlyModifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
            bookmark.updateCompoundKey()

            let history = HistoryRecord()
            history.url = entryURL
            history.title = "Custom History Title"
            history.author = "Author A"
            history.imageUrl = imageA
            history.html = "Body A"
            history.lastVisitedAt = Date()
            history.updateCompoundKey()

            try realm.write {
                feed.lastRefreshedEntriesAt = Date()
                realm.add(cached)
                realm.add(bookmark)
                realm.add(history)
            }

            let rssB = """
            <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/">
            <channel><title>Feed</title>
            <item>
              <title>Title B</title>
              <link>\(entryURL.absoluteString)</link>
              <author>Author B</author>
              <media:content type="image/png" url="\(imageB.absoluteString)"/>
              <description>Body B</description>
            </item>
            </channel></rss>
            """
            RefreshIntegrityURLProtocol.response = (Data(rssB.utf8), ["Content-Type": "application/rss+xml"])

            var missingStore = config
            missingStore.fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("MissingMirror-\(UUID().uuidString).realm")
            missingStore.readOnly = true
            ReaderContentLoader.bookmarkRealmConfiguration = missingStore

            do {
                try await feed.freeze().fetch(realmConfiguration: config)
                XCTFail("Expected missing mirror Realm to fail first refresh")
            } catch {}

            await realm.asyncRefresh()
            XCTAssertNil(feed.lastRefreshedEntriesAt)
            XCTAssertEqual(cached.html, "Body B")
            XCTAssertEqual(cached.title, "Title A")
            XCTAssertEqual(bookmark.title, "Title A")
            XCTAssertEqual(history.author, "Author A")

            // Restore mirror store and replay unchanged response B in the same process.
            ReaderContentLoader.bookmarkRealmConfiguration = config
            try await feed.freeze().fetch(realmConfiguration: config)
            await realm.asyncRefresh()

            XCTAssertNotNil(feed.lastRefreshedEntriesAt)
            XCTAssertEqual(cached.title, "Title B")
            XCTAssertEqual(bookmark.title, "Title B")
            XCTAssertEqual(bookmark.author, "Author B")
            XCTAssertEqual(bookmark.imageUrl, imageB)
            XCTAssertEqual(bookmark.html, "Body B")
            XCTAssertEqual(history.title, "Custom History Title")
            XCTAssertEqual(history.author, "Author B")
            XCTAssertEqual(history.imageUrl, imageB)
            XCTAssertEqual(history.html, "Body B")
        }
    }

    @MainActor
    func testPostCrashUnsettledRefreshRefreshesUnmodifiedMirrorsAndPreservesExplicitEdits() async throws {
        try await withFeed { config, realm, feed, _ in
            let entryURL = try XCTUnwrap(URL(string: "https://example.com/news/article-post-crash"))
            let imageA = try XCTUnwrap(URL(string: "https://example.com/news/crash-a.png"))
            let imageB = try XCTUnwrap(URL(string: "https://example.com/news/crash-b.png"))
            let customImage = try XCTUnwrap(URL(string: "https://example.com/news/custom.png"))

            let cached = FeedEntry()
            cached.feedID = feed.id
            cached.url = entryURL
            cached.title = "Title A"
            cached.author = "Author A"
            cached.imageUrl = imageA
            cached.html = "Body A"
            cached.updateCompoundKey()

            let unmodifiedBookmark = Bookmark()
            unmodifiedBookmark.url = entryURL
            unmodifiedBookmark.title = "Title A"
            unmodifiedBookmark.author = "Author A"
            unmodifiedBookmark.imageUrl = imageA
            unmodifiedBookmark.html = "Body A"
            unmodifiedBookmark.explicitlyModifiedAt = nil
            unmodifiedBookmark.updateCompoundKey()

            let editedHistory = HistoryRecord()
            editedHistory.url = entryURL
            editedHistory.title = "User Edited Title"
            editedHistory.author = "User Edited Author"
            editedHistory.imageUrl = customImage
            editedHistory.html = "Body A"
            editedHistory.explicitlyModifiedAt = Date()
            editedHistory.lastVisitedAt = Date()
            editedHistory.updateCompoundKey()

            try realm.write {
                feed.lastRefreshedEntriesAt = Date()
                realm.add(cached)
                realm.add(unmodifiedBookmark)
                realm.add(editedHistory)
            }

            let rssB = """
            <rss version="2.0" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/">
            <channel><title>Feed</title>
            <item>
              <title>Title B</title>
              <link>\(entryURL.absoluteString)</link>
              <author>Author B</author>
              <media:content type="image/png" url="\(imageB.absoluteString)"/>
              <description>Body B</description>
            </item>
            </channel></rss>
            """
            RefreshIntegrityURLProtocol.response = (Data(rssB.utf8), ["Content-Type": "application/rss+xml"])

            var missingStore = config
            missingStore.fileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("MissingCrashMirror-\(UUID().uuidString).realm")
            missingStore.readOnly = true
            ReaderContentLoader.bookmarkRealmConfiguration = missingStore

            do {
                try await feed.freeze().fetch(realmConfiguration: config)
                XCTFail("Expected missing mirror Realm to fail first refresh")
            } catch {}

            // Simulate process restart wiping all in-memory pending baselines.
            ReaderContentLoader.bookmarkRealmConfiguration = config
            await ReaderContentLoader.resetTransientCachesForTesting()

            await realm.asyncRefresh()
            XCTAssertNil(feed.lastRefreshedEntriesAt)
            XCTAssertEqual(cached.html, "Body B")
            XCTAssertEqual(cached.title, "Title A")

            try await feed.freeze().fetch(realmConfiguration: config)
            await realm.asyncRefresh()

            XCTAssertNotNil(feed.lastRefreshedEntriesAt)
            XCTAssertEqual(cached.title, "Title B")
            XCTAssertEqual(unmodifiedBookmark.title, "Title B")
            XCTAssertEqual(unmodifiedBookmark.author, "Author B")
            XCTAssertEqual(unmodifiedBookmark.imageUrl, imageB)
            XCTAssertEqual(unmodifiedBookmark.html, "Body B")
            XCTAssertEqual(editedHistory.title, "User Edited Title")
            XCTAssertEqual(editedHistory.author, "User Edited Author")
            XCTAssertEqual(editedHistory.imageUrl, customImage)
            XCTAssertEqual(editedHistory.html, "Body B")
        }
    }

    @MainActor
    private func withFeed(
        _ run: @MainActor (Realm.Configuration, Realm, Feed, FeedEntry) async throws -> Void
    ) async throws {
        let config = configuration()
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

    private func configuration() -> Realm.Configuration {
        var config = DefaultRealmConfiguration.configuration
        config.fileURL = nil
        config.inMemoryIdentifier = UUID().uuidString
        config.objectTypes = (config.objectTypes ?? []) + [
            Feed.self, FeedEntry.self, FeedEntryCollection.self, Bookmark.self, ContentFile.self,
            ContentPackageFile.self, HistoryRecord.self
        ]
        configureLakeOfFireMutationTrackingForTesting(&config)
        return config
    }
}

private final class RefreshIntegrityURLProtocol: URLProtocol {
    nonisolated(unsafe) static var response: (body: Data, headers: [String: String])?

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
