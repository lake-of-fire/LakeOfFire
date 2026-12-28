import Foundation
import RealmSwift
import RealmSwiftGaps
import XCTest
@testable import LakeOfFireContent

final class FeedRSSPersistenceBatchTests: XCTestCase {
    @MainActor
    func testIncompleteRefreshPreservesCachedMembershipUntilCompleteBody() async throws {
        let configuration = makeRealmConfiguration()
        let previousLibrary = LibraryDataManager.realmConfiguration
        let previousBookmarks = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        let previousEntries = ReaderContentLoader.feedEntryRealmConfiguration
        let previousSession = makeFeedSessionOverrideForTesting
        let previousHandler = BatchFeedURLProtocol.requestHandler
        defer {
            LibraryDataManager.realmConfiguration = previousLibrary
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarks
            ReaderContentLoader.historyRealmConfiguration = previousHistory
            ReaderContentLoader.feedEntryRealmConfiguration = previousEntries
            makeFeedSessionOverrideForTesting = previousSession
            BatchFeedURLProtocol.requestHandler = previousHandler
        }
        LibraryDataManager.realmConfiguration = configuration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        await ReaderContentLoader.resetTransientCachesForTesting()
        addTeardownBlock {
            await ReaderContentLoader.resetTransientCachesForTesting()
            await { @RealmBackgroundActor in rssFeedPersistBatchGateForTesting = nil }()
        }

        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let feed = Feed()
        feed.rssUrl = URL(string: "https://example.com/news/latest.xml")!
        feed.deleteOrphans = true
        let cached = FeedEntry()
        cached.feedID = feed.id
        cached.url = URL(string: "https://example.com/cached")!
        cached.updateCompoundKey()
        try realm.write {
            realm.add(feed)
            realm.add(cached)
        }
        makeFeedSessionOverrideForTesting = {
            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [BatchFeedURLProtocol.self]
            return URLSession(configuration: session)
        }
        let goodRSS = "<item><link>story</link><title>Story</title></item>"
        let missingRSS = "<item><title>Missing URL</title></item>"
        let goodAtom = "<entry><id>urn:test:2</id><title>Second</title><link href='second'/></entry>"
        let missingAtom = "<entry><id>urn:test:3</id><title>Missing URL</title></entry>"
        func fetch(_ items: String, atom: Bool = false, status: Int = 200) async throws {
            let xml = atom
                ? "<feed xmlns='http://www.w3.org/2005/Atom'><title>News</title>\(items)</feed>"
                : "<rss version='2.0'><channel><title>News</title>\(items)</channel></rss>"
            BatchFeedURLProtocol.requestHandler = { request in
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
                XCTAssertNil(request.value(forHTTPHeaderField: "If-Modified-Since"))
                if request.httpMethod == "HEAD" { return (200, ["ETag": "\"head-only\""], Data()) }
                var headers = ["Content-Type": atom ? "application/atom+xml" : "application/rss+xml"]
                if items.contains("Missing URL") {
                    headers["ETag"] = "\"partial\""
                    headers["Last-Modified"] = "Wed, 01 Jan 2020 00:00:00 GMT"
                }
                return (status, headers, Data(xml.utf8))
            }
            try await feed.freeze().fetch(realmConfiguration: configuration)
            await realm.asyncRefresh()
        }
        do {
            try await fetch(goodRSS, status: 206)
            XCTFail("Partial HTTP responses cannot establish feed membership")
        } catch FeedError.downloadFailed { }
        for atom in [false, true] {
            do {
                try await fetch(atom ? missingAtom : missingRSS, atom: atom)
                XCTFail("All entries lack usable links")
            } catch FeedError.parserFailed { }
            await realm.asyncRefresh()
            XCTAssertNil(feed.lastFetchedRSSURL)
            XCTAssertFalse(cached.isDeleted)
        }
        try await fetch(goodRSS + missingRSS)
        XCTAssertNil(feed.lastFetchedETag)
        XCTAssertFalse(cached.isDeleted)
        let story = try XCTUnwrap(realm.objects(FeedEntry.self).first { $0.title == "Story" })
        XCTAssertEqual(story.url.absoluteString, "https://example.com/news/story")
        try await fetch(goodAtom + missingAtom, atom: true)
        XCTAssertNil(feed.lastFetchedETag)
        XCTAssertNil(feed.lastFetchedModifiedAt)
        XCTAssertNil(feed.lastFetchedRSSURL)
        XCTAssertFalse(cached.isDeleted)
        XCTAssertFalse(story.isDeleted)
        XCTAssertTrue(realm.objects(FeedEntry.self).contains { $0.title == "Second" })
        try await fetch(goodRSS)
        XCTAssertEqual(feed.lastFetchedRSSURL, feed.rssUrl)
        XCTAssertNil(feed.lastFetchedETag)
        XCTAssertTrue(cached.isDeleted)
        XCTAssertFalse(story.isDeleted)
    }

    @MainActor
    func testInterruptedRSSBatchesKeepOrphansUntilRetryCompletes() async throws {
        let configuration = makeRealmConfiguration()
        let previousLibrary = LibraryDataManager.realmConfiguration
        let previousBookmarks = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        let previousEntries = ReaderContentLoader.feedEntryRealmConfiguration
        let previousSession = makeFeedSessionOverrideForTesting
        let previousHandler = BatchFeedURLProtocol.requestHandler
        defer {
            LibraryDataManager.realmConfiguration = previousLibrary
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarks
            ReaderContentLoader.historyRealmConfiguration = previousHistory
            ReaderContentLoader.feedEntryRealmConfiguration = previousEntries
            makeFeedSessionOverrideForTesting = previousSession
            BatchFeedURLProtocol.requestHandler = previousHandler
        }
        LibraryDataManager.realmConfiguration = configuration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        await ReaderContentLoader.resetTransientCachesForTesting()
        addTeardownBlock {
            await ReaderContentLoader.resetTransientCachesForTesting()
            await { @RealmBackgroundActor in rssFeedPersistBatchGateForTesting = nil }()
        }

        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let rssURL = URL(string: "https://example.com/batch.rss")!
        let feed = Feed()
        feed.rssUrl = rssURL
        feed.deleteOrphans = true
        feed.lastFetchedRSSURL = rssURL
        feed.lastFetchedETag = "\"old\""
        let orphan = FeedEntry()
        orphan.feedID = feed.id
        orphan.url = URL(string: "https://example.com/old-entry")!
        orphan.title = "Cached entry"
        orphan.html = "Cached body"
        orphan.updateCompoundKey()
        let legacy = FeedEntry()
        legacy.feedID = feed.id
        legacy.url = URL(string: "https://example.com/article-90")!
        legacy.compoundKey = ReaderPersistentIdentity.legacy(legacy.url.absoluteString)
        legacy.title = "Before migration"
        try realm.write {
            realm.add(feed)
            realm.add(orphan)
            realm.add(legacy)
        }

        let items = (0..<130).map { index in
            "<item><link>https://example.com/article-\(index)</link><title>Article \(index)</title><description>Body \(index)</description></item>"
        }.joined()
        let body = Data("<rss version='2.0'><channel><title>Batch</title>\(items)</channel></rss>".utf8)
        BatchFeedURLProtocol.requestHandler = { _ in
            (200, ["Content-Type": "application/rss+xml", "ETag": "\"new\""], body)
        }
        makeFeedSessionOverrideForTesting = {
            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [BatchFeedURLProtocol.self]
            return URLSession(configuration: session)
        }

        let gate = RSSPersistenceBatchPause()
        await { @RealmBackgroundActor in
            rssFeedPersistBatchGateForTesting = { _ in await gate.pause() }
        }()
        let interruptedFetch = Task { try await feed.freeze().fetch(realmConfiguration: configuration) }
        guard await gate.waitUntilPaused() else {
            interruptedFetch.cancel()
            await gate.release()
            _ = await interruptedFetch.result
            return XCTFail("First RSS commit did not reach the batch boundary")
        }

        try await realm.asyncWrite { feed.isDeleted = true }
        await gate.release()
        do {
            try await interruptedFetch.value
            XCTFail("A tombstoned feed must stop before another batch or orphan cleanup")
        } catch is CancellationError {
            // Expected: the first committed batch is retryable and no orphan was removed.
        }
        await realm.asyncRefresh()
        XCTAssertEqual(realm.objects(FeedEntry.self).filter { $0.feedID == feed.id && !$0.isDeleted }.count, 129)
        XCTAssertFalse(orphan.isDeleted)
        XCTAssertNil(feed.lastFetchedRSSURL)
        XCTAssertNil(feed.lastFetchedETag)

        let pending = FeedEntry()
        pending.feedID = feed.id
        pending.url = URL(string: "https://example.com/article-1")!
        pending.updateCompoundKey()
        let pendingKey = pending.compoundKey
        try await realm.asyncWrite {
            feed.isDeleted = false
            realm.add(pending)
        }
        let retryGate = RSSPersistenceBatchPause()
        await { @RealmBackgroundActor in rssFeedPersistBatchGateForTesting = { _ in await retryGate.pause() } }()
        let retry = Task { try await feed.freeze().fetch(realmConfiguration: configuration) }
        guard await retryGate.waitUntilPaused() else {
            retry.cancel()
            await retryGate.release()
            _ = await retry.result
            return XCTFail("Retry did not reach the batch boundary")
        }
        try await realm.asyncWrite { realm.delete(pending) }
        await retryGate.release()
        try await retry.value
        await realm.asyncRefresh()
        XCTAssertNil(realm.object(ofType: FeedEntry.self, forPrimaryKey: pendingKey))
        XCTAssertEqual(realm.objects(FeedEntry.self).filter { $0.feedID == feed.id && !$0.isDeleted }.count, 129)
        XCTAssertTrue(orphan.isDeleted)
        XCTAssertFalse(legacy.isDeleted)
        XCTAssertEqual(legacy.title, "Article 90")
        XCTAssertNil(realm.object(ofType: FeedEntry.self, forPrimaryKey: ReaderPersistentIdentity.url(legacy.url)))
        XCTAssertEqual(feed.lastFetchedETag, "\"new\"")
    }

    @MainActor
    func testFilterEntriesToPersistAvoidsDuplicatesOnArrayDiffAndIgnoresLegacyFlag() async throws {
        let configuration = makeRealmConfiguration()
        let entryURL = URL(string: "https://example.com/filter-entry")!
        let audioA = URL(string: "https://example.com/audio-a.m4a")!
        let audioB = URL(string: "https://example.com/audio-b.m4a")!
        let feedID = UUID()

        try await { @RealmBackgroundActor in
            let realm = try await RealmBackgroundActor.shared.cachedRealm(for: configuration)
            let existing = FeedEntry()
            existing.feedID = feedID
            existing.url = entryURL
            existing.title = "Original title"
            existing.voiceAudioURL = audioA
            existing.voiceAudioURLs.append(audioA)
            existing.retainedLegacyReaderModeOfferHidden = true
            existing.explicitlyModifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
            existing.updateCompoundKey()
            try await realm.asyncWrite {
                realm.add(existing)
            }

            let key = existing.compoundKey
            func incoming(audio: [URL], transcript: URL? = nil) -> FeedEntry {
                let entry = FeedEntry()
                entry.feedID = feedID
                entry.url = entryURL
                entry.title = "Original title"
                entry.voiceAudioURL = audioA
                entry.voiceAudioURLs.append(objectsIn: audio)
                entry.audioSubtitlesURL = transcript
                entry.updateCompoundKey()
                return entry
            }

            // Run the same identity resolution, reader-state preservation and
            // diff as an actual refresh. Only changed rows are added to Realm.
            let unchanged = incoming(audio: [audioA])
            let listChange = incoming(audio: [audioA, audioB])
            let transcript = try XCTUnwrap(URL(string: "https://example.com/transcript.vtt"))
            let transcriptChange = incoming(audio: [audioA, audioB], transcript: transcript)
            for entry in [unchanged, listChange, transcriptChange] {
                let batch = FeedEntryRefreshBatch(entries: [entry], feedID: feedID, deleteOrphans: false, in: realm)
                try await realm.asyncWrite {
                    let payloads = try batch.persist(in: realm, containsFullContent: false)
                    XCTAssertEqual(payloads.count, 1)
                }
                let stored = try XCTUnwrap(realm.object(ofType: FeedEntry.self, forPrimaryKey: key))
                XCTAssertEqual(realm.objects(FeedEntry.self).count, 1)
                XCTAssertTrue(stored.retainedLegacyReaderModeOfferHidden)
                XCTAssertEqual(stored.explicitlyModifiedAt, Date(timeIntervalSince1970: 1_700_000_000))
                XCTAssertEqual(Array(stored.voiceAudioURLs), entry === unchanged ? [audioA] : [audioA, audioB])
                XCTAssertEqual(stored.audioSubtitlesURL, entry === transcriptChange ? transcript : nil)
            }
            XCTAssertNil(unchanged.realm, "Legacy reader flags alone must not trigger an upsert")
        }()
    }

    @MainActor
    func testAtomFetchRejectsSoftDeletedFeedAndPreservesLegacyOfferHiddenFlag() async throws {
        let configuration = makeRealmConfiguration()
        let previousLibrary = LibraryDataManager.realmConfiguration
        let previousBookmarks = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        let previousEntries = ReaderContentLoader.feedEntryRealmConfiguration
        let previousSession = makeFeedSessionOverrideForTesting
        let previousHandler = BatchFeedURLProtocol.requestHandler
        defer {
            LibraryDataManager.realmConfiguration = previousLibrary
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmarks
            ReaderContentLoader.historyRealmConfiguration = previousHistory
            ReaderContentLoader.feedEntryRealmConfiguration = previousEntries
            makeFeedSessionOverrideForTesting = previousSession
            BatchFeedURLProtocol.requestHandler = previousHandler
        }
        LibraryDataManager.realmConfiguration = configuration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        await ReaderContentLoader.resetTransientCachesForTesting()
        addTeardownBlock {
            await ReaderContentLoader.resetTransientCachesForTesting()
        }

        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let atomURL = URL(string: "https://example.com/feed.atom")!
        let articleURL = URL(string: "https://example.com/atom-article-1")!
        let feed = Feed()
        feed.rssUrl = atomURL
        feed.title = "Atom Feed"
        let existingEntry = FeedEntry()
        existingEntry.feedID = feed.id
        existingEntry.url = articleURL
        existingEntry.title = "Old Atom Title"
        existingEntry.retainedLegacyReaderModeOfferHidden = true
        existingEntry.updateCompoundKey()
        try realm.write {
            realm.add(feed)
            realm.add(existingEntry)
        }

        let atomXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Atom Feed</title>
          <entry>
            <id>urn:uuid:atom-1</id>
            <title>New Atom Title</title>
            <link rel="alternate" type="text/html" href="https://example.com/atom-article-1"/>
            <updated>2026-12-01T00:00:00Z</updated>
          </entry>
        </feed>
        """.utf8)
        BatchFeedURLProtocol.requestHandler = { _ in
            (200, ["Content-Type": "application/atom+xml"], atomXML)
        }
        makeFeedSessionOverrideForTesting = {
            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [BatchFeedURLProtocol.self]
            return URLSession(configuration: session)
        }

        // Live Atom update preserves retainedLegacyReaderModeOfferHidden.
        try await feed.freeze().fetch(realmConfiguration: configuration)
        await realm.asyncRefresh()
        let updatedEntry = try XCTUnwrap(realm.object(ofType: FeedEntry.self, forPrimaryKey: existingEntry.compoundKey))
        XCTAssertEqual(updatedEntry.title, "New Atom Title")
        XCTAssertTrue(updatedEntry.retainedLegacyReaderModeOfferHidden)

        // Soft-deleting the feed fences subsequent Atom fetches.
        try await realm.asyncWrite { feed.isDeleted = true }
        let updatedXML = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <feed xmlns="http://www.w3.org/2005/Atom">
          <title>Atom Feed</title>
          <entry>
            <id>urn:uuid:atom-2</id>
            <title>Should Not Persist</title>
            <link rel="alternate" type="text/html" href="https://example.com/atom-article-2"/>
            <updated>2026-12-02T00:00:00Z</updated>
          </entry>
        </feed>
        """.utf8)
        BatchFeedURLProtocol.requestHandler = { _ in
            (200, ["Content-Type": "application/atom+xml"], updatedXML)
        }
        do {
            try await feed.freeze().fetch(realmConfiguration: configuration)
            XCTFail("A soft-deleted feed must cancel Atom persistence")
        } catch is CancellationError {
            // Expected.
        }
        await realm.asyncRefresh()
        XCTAssertEqual(realm.objects(FeedEntry.self).where { $0.feedID == feed.id && !$0.isDeleted }.count, 1)
    }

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

    private func makeRealmConfiguration() -> Realm.Configuration {
        let realmURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("realm")
        var configuration = DefaultRealmConfiguration.configuration
        configuration.inMemoryIdentifier = nil
        configuration.fileURL = realmURL
        configuration.objectTypes = (configuration.objectTypes ?? []) + [
            Feed.self, FeedEntry.self, FeedEntryCollection.self, Bookmark.self, ContentFile.self,
            ContentPackageFile.self, HistoryRecord.self,
        ]
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        addTeardownBlock {
            await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
            for ext in ["realm", "realm.lock", "realm.management", "realm.note"] {
                try? FileManager.default.removeItem(
                    at: realmURL.deletingPathExtension().appendingPathExtension(ext)
                )
            }
        }
        return configuration
    }
}

private actor RSSPersistenceBatchPause {
    private var paused = false
    private var released = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        paused = true
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                releaseWaiter = continuation
            }
        }
    }

    func waitUntilPaused() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(15)
        while !paused, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return paused
    }

    func release() {
        released = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}

private final class BatchFeedURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requestHandler: ((URLRequest) -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { requestHandler != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let request = request
        guard let handler = Self.requestHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let (status, headers, data) = handler(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
