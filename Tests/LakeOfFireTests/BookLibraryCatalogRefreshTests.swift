import Foundation
import XCTest
@testable import LakeOfFireReader

/// Own every caller and continuation so a failed setup cannot strand teardown.
/// This drives BookLibraryViewModel, not a replacement ownership state machine.
@MainActor
final class BookLibraryCatalogRefreshHarness {
    typealias Value = ([Publication], String?)
    let viewModel = BookLibraryViewModel()
    private(set) var requestCount = 0
    private var pending: [Int: CheckedContinuation<Value, Never>] = [:]
    private var startSignals: [Int: XCTestExpectation] = [:]
    private var tasks: [Task<Void, Never>] = []
    private var finishSignals: [Int: [XCTestExpectation]] = [:]
    private var finished: Set<Int> = []
    private var closed = false

    init() {
        viewModel.publicationFetcher = { [weak self] _ in
            guard let self, !self.closed else { return ([], nil) }
            self.requestCount += 1
            let request = self.requestCount
            // A newly admitted cancelled request can finish immediately; older
            // requests already suspended below deliberately ignore cancellation.
            if Task.isCancelled {
                self.startSignals.removeValue(forKey: request)?.fulfill()
                return ([], nil)
            }
            return await withCheckedContinuation { continuation in
                self.pending[request] = continuation
                self.startSignals.removeValue(forKey: request)?.fulfill()
            }
        }
    }

    @discardableResult
    func start(cancelBeforeAdmission: Bool = false) -> Int {
        let id = tasks.count
        let task = Task { @MainActor in
            if cancelBeforeAdmission { XCTAssertTrue(Task.isCancelled) }
            await self.viewModel.fetchAllData()
            self.finished.insert(id)
            self.finishSignals.removeValue(forKey: id)?.forEach { $0.fulfill() }
        }
        tasks.append(task)
        // This synchronous main-actor section ends before the task can enter.
        if cancelBeforeAdmission { task.cancel() }
        return id
    }

    func cancel(_ id: Int) { tasks[id].cancel() }
    func hasFinished(_ id: Int) -> Bool { finished.contains(id) }

    func waitForRequest(_ request: Int, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        if requestCount >= request { return true }
        let signal = XCTestExpectation(description: "request \(request) started")
        startSignals[request] = signal
        let result = await XCTWaiter.fulfillment(of: [signal], timeout: 2)
        XCTAssertEqual(result, .completed, "request did not start", file: file, line: line)
        return result == .completed
    }

    func waitForCompletion(_ id: Int, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        if !finished.contains(id) {
            let signal = XCTestExpectation(description: "refresh caller \(id) completed")
            finishSignals[id, default: []].append(signal)
            let result = await XCTWaiter.fulfillment(of: [signal], timeout: 2)
            finishSignals[id]?.removeAll { $0 === signal }
            XCTAssertEqual(result, .completed, "refresh caller did not finish", file: file, line: line)
            guard result == .completed else { return false }
        }
        await tasks[id].value
        return true
    }

    func resolve(_ request: Int, publications: [Publication], error: String? = nil,
                 file: StaticString = #filePath, line: UInt = #line) {
        guard let continuation = pending.removeValue(forKey: request) else {
            return XCTFail("request \(request) has no pending continuation", file: file, line: line)
        }
        continuation.resume(returning: (publications, error))
    }

    func cleanup() async {
        // Closing admission first also handles a task entering after setup timed out.
        closed = true
        tasks.forEach { $0.cancel() }
        let continuations = Array(pending.values)
        pending.removeAll()
        continuations.forEach { $0.resume(returning: ([], nil)) }
        for id in tasks.indices { _ = await waitForCompletion(id) }
    }
}

@MainActor
final class BookLibraryCatalogRefreshTests: XCTestCase {
    func testFetchAllDataDoesNotReturnBeforeCurrentFetchCompletes() async {
        let fixture = BookLibraryCatalogRefreshHarness()
        let task = fixture.start()
        guard await fixture.waitForRequest(1) else { await fixture.cleanup(); return }
        XCTAssertFalse(fixture.hasFinished(task),
                       "refreshable completion must represent completed data refresh")
        fixture.resolve(1, publications: [Publication(title: "current")])
        guard await fixture.waitForCompletion(task) else { await fixture.cleanup(); return }
        XCTAssertEqual(fixture.viewModel.editorsPicks.map(\.title), ["current"])
        await fixture.cleanup()
    }

    private func checkOverlap(olderError: String?, newerError: String?) async {
        let fixture = BookLibraryCatalogRefreshHarness()
        let older = fixture.start()
        guard await fixture.waitForRequest(1) else { await fixture.cleanup(); return }
        let newer = fixture.start()
        guard await fixture.waitForRequest(2) else { await fixture.cleanup(); return }
        fixture.resolve(2, publications: newerError == nil ? [Publication(title: "newer")] : [],
                        error: newerError)
        guard await fixture.waitForCompletion(newer) else { await fixture.cleanup(); return }
        let expectedTitles = newerError == nil ? ["newer"] : []
        XCTAssertEqual(fixture.viewModel.editorsPicks.map(\.title), expectedTitles)
        XCTAssertEqual(fixture.viewModel.errorMessage != nil, newerError != nil)

        // The older provider ignores cancellation. Wait for the actual old caller
        // to finish after releasing it, rather than hoping N yields were enough.
        fixture.resolve(1, publications: olderError == nil ? [Publication(title: "older")] : [],
                        error: olderError)
        guard await fixture.waitForCompletion(older) else { await fixture.cleanup(); return }
        XCTAssertEqual(fixture.viewModel.editorsPicks.map(\.title), expectedTitles)
        XCTAssertEqual(fixture.viewModel.errorMessage != nil, newerError != nil)
        await fixture.cleanup()
    }

    func testOlderSuccessCannotOverwriteNewerSuccess() async {
        await checkOverlap(olderError: nil, newerError: nil)
    }

    func testOlderErrorCannotReplaceNewerSuccess() async {
        await checkOverlap(olderError: "older failed", newerError: nil)
    }

    func testOlderSuccessCannotReplaceNewerError() async {
        await checkOverlap(olderError: nil, newerError: "newer failed")
    }

    func testSynchronousRetryPublishesResult() async {
        let fixture = BookLibraryCatalogRefreshHarness()
        let retry = fixture.viewModel.fetchEditorsPicks()
        guard await fixture.waitForRequest(1) else {
            retry.cancel()
            await fixture.cleanup()
            await retry.value
            return
        }
        fixture.resolve(1, publications: [Publication(title: "retry")])
        await retry.value
        XCTAssertEqual(fixture.viewModel.editorsPicks.map(\.title), ["retry"])
        XCTAssertNil(fixture.viewModel.errorMessage)
        await fixture.cleanup()
    }

    func testRetryResultSurvivesOlderViewRefreshFailure() async {
        let fixture = BookLibraryCatalogRefreshHarness()
        let older = fixture.start()
        guard await fixture.waitForRequest(1) else {
            await fixture.cleanup()
            return
        }
        let retry = fixture.viewModel.fetchEditorsPicks()
        guard await fixture.waitForRequest(2) else {
            retry.cancel()
            await fixture.cleanup()
            await retry.value
            return
        }
        fixture.resolve(2, publications: [Publication(title: "retry")])
        await retry.value
        fixture.resolve(1, publications: [], error: "old request failed")
        guard await fixture.waitForCompletion(older) else {
            await fixture.cleanup()
            return
        }
        XCTAssertEqual(fixture.viewModel.editorsPicks.map(\.title), ["retry"])
        XCTAssertNil(fixture.viewModel.errorMessage)
        await fixture.cleanup()
    }

}

@MainActor
final class BookLibraryCatalogCancellationTests: XCTestCase {
    func testAlreadyCancelledCallerDoesNotStartARequest() async {
        let fixture = BookLibraryCatalogRefreshHarness()
        let cancelled = fixture.start(cancelBeforeAdmission: true)
        guard await fixture.waitForCompletion(cancelled) else { await fixture.cleanup(); return }
        XCTAssertEqual(fixture.requestCount, 0)
        await fixture.cleanup()
    }

    func testAlreadyCancelledCallerPreservesHealthyInFlightRefresh() async {
        let fixture = BookLibraryCatalogRefreshHarness()
        let healthy = fixture.start()
        guard await fixture.waitForRequest(1) else { await fixture.cleanup(); return }
        let cancelled = fixture.start(cancelBeforeAdmission: true)
        guard await fixture.waitForCompletion(cancelled) else { await fixture.cleanup(); return }
        XCTAssertEqual(fixture.requestCount, 1,
                       "an already-cancelled caller must not start a replacement")
        fixture.resolve(1, publications: [Publication(title: "healthy")])
        guard await fixture.waitForCompletion(healthy) else { await fixture.cleanup(); return }
        XCTAssertEqual(fixture.viewModel.editorsPicks.map(\.title), ["healthy"])
        XCTAssertNil(fixture.viewModel.errorMessage)
        await fixture.cleanup()
    }

    func testCancellationAfterAdmissionStillPreventsPublication() async {
        let fixture = BookLibraryCatalogRefreshHarness()
        let admitted = fixture.start()
        guard await fixture.waitForRequest(1) else { await fixture.cleanup(); return }
        fixture.cancel(admitted)
        fixture.resolve(1, publications: [Publication(title: "cancelled")], error: "late error")
        guard await fixture.waitForCompletion(admitted) else { await fixture.cleanup(); return }
        XCTAssertTrue(fixture.viewModel.editorsPicks.isEmpty)
        XCTAssertNil(fixture.viewModel.errorMessage)
        await fixture.cleanup()
    }
}

@MainActor
final class BookLibraryCatalogQueuedAdmissionTests: XCTestCase {
    func testOnlyLatestQueuedRetryStartsProvider() async throws {
        let viewModel = BookLibraryViewModel()
        var requests = 0
        viewModel.publicationFetcher = { _ in
            requests += 1
            return ([Publication(title: "current")], nil)
        }
        // All three are queued in one main-actor turn, before any provider can run.
        let first = try XCTUnwrap(viewModel.fetchEditorsPicks())
        let second = try XCTUnwrap(viewModel.fetchEditorsPicks())
        let current = try XCTUnwrap(viewModel.fetchEditorsPicks())
        await first.value
        await second.value
        await current.value
        XCTAssertEqual(requests, 1, "Superseded queued work must not start network requests")
        XCTAssertEqual(viewModel.editorsPicks.map(\.title), ["current"])
    }

    func testCancelledQueuedRetryDoesNotStartProvider() async throws {
        let viewModel = BookLibraryViewModel()
        var requests = 0
        viewModel.publicationFetcher = { _ in
            requests += 1
            return ([Publication(title: "cancelled")], "cancelled")
        }
        let task = try XCTUnwrap(viewModel.fetchEditorsPicks())
        task.cancel()
        await task.value
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(viewModel.editorsPicks.isEmpty)
        XCTAssertNil(viewModel.errorMessage)
    }

    func testReleasedOwnerDoesNotStartQueuedProvider() async throws {
        var viewModel: BookLibraryViewModel? = BookLibraryViewModel()
        weak var owner = viewModel
        var requests = 0
        viewModel?.publicationFetcher = { _ in
            requests += 1
            return ([], nil)
        }
        let task = try XCTUnwrap(viewModel?.fetchEditorsPicks())
        viewModel = nil
        XCTAssertNil(owner)
        await task.value
        XCTAssertEqual(requests, 0)
    }

    func testCompletedRetryDoesNotPreventLaterRetry() async throws {
        let viewModel = BookLibraryViewModel()
        var requests = 0
        viewModel.publicationFetcher = { _ in
            requests += 1
            return ([Publication(title: "request-\(requests)")], nil)
        }
        let first = try XCTUnwrap(viewModel.fetchEditorsPicks())
        await first.value
        let second = try XCTUnwrap(viewModel.fetchEditorsPicks())
        await second.value
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(viewModel.editorsPicks.map(\.title), ["request-2"])
    }
}

@MainActor
final class BookLibraryCatalogNavigationTests: XCTestCase {
    func testFollowsFirstGroupedAllBooksLinkInCatalogOrder() async {
        let (publications, error) = await fetch("grouped-index")
        XCTAssertEqual(publications.map(\.title), ["Grouped book"])
        XCTAssertEqual(publications.first?.downloadURL?.absoluteString, "https://book-catalog.example/catalog/book.epub")
        XCTAssertNil(error)
    }

    func testTopLevelAllBooksLinkWinsOverGroupedLink() async {
        let (publications, error) = await fetch("mixed-index")
        XCTAssertEqual(publications.map(\.title), ["Top-level book"])
        XCTAssertNil(error)
    }

    func testUnrelatedGroupedNavigationDoesNotSelectAPublication() async {
        let (publications, error) = await fetch("unmatched-index")
        XCTAssertTrue(publications.isEmpty)
        XCTAssertEqual(error, "No publications or navigable links found")
    }

    func testGroupedAllBooksLinkCannotReopenTheSameDocument() async {
        let finished = XCTestExpectation(description: "Grouped catalog cycle was resolved")
        let fetchTask = Task {
            let (publications, error) = await fetch("cyclic-index")
            finished.fulfill()
            return (publications.isEmpty, error)
        }
        let result = await XCTWaiter.fulfillment(of: [finished], timeout: 5)
        XCTAssertEqual(result, .completed)
        if result != .completed {
            fetchTask.cancel()
            _ = await fetchTask.value
            return
        }
        let (isEmpty, error) = await fetchTask.value
        XCTAssertTrue(isEmpty)
        XCTAssertEqual(error, "The catalog links back to a document that was already opened.")
    }

    private func fetch(_ path: String) async -> ([Publication], String?) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BookLibraryCatalogURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://book-catalog.example/catalog/\(path)")!
        return await BookLibraryViewModel.fetchPublications(from: url, session: session)
    }
}

private final class BookLibraryCatalogURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "book-catalog.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let collections: String
        switch url.lastPathComponent {
        case "grouped-index":
            collections = """
            "groups":[
                {"metadata":{"title":"Browse"},"navigation":[{"title":"Featured","href":"top-books"}]},
                {"metadata":{"title":"Books"},"navigation":[{"title":"All Books (full catalog)","href":"group-books"}]},
                {"metadata":{"title":"Other"},"navigation":[{"title":"All Books (other)","href":"top-books"}]}
            ]
            """
        case "mixed-index":
            collections = """
            "navigation":[{"title":"All Books","href":"top-books"}],
            "groups":[{"metadata":{"title":"Books"},"navigation":[{"title":"All Books","href":"group-books"}]}]
            """
        case "unmatched-index":
            collections = """
            "groups":[{"metadata":{"title":"Browse"},"navigation":[{"title":"Featured","href":"group-books"}]}]
            """
        case "cyclic-index":
            collections = """
            "groups":[{"metadata":{"title":"Books"},"navigation":[{"title":"All Books","href":"#books"}]}]
            """
        case "group-books", "top-books":
            let title = url.lastPathComponent == "group-books" ? "Grouped book" : "Top-level book"
            collections = """
            "publications":[{"metadata":{"title":"\(title)"},
             "links":[{"rel":"acquisition","type":"application/epub+zip","href":"book.epub"}]}]
            """
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.resourceUnavailable))
            return
        }
        let json = """
        {"metadata":{"title":"Catalog"},
         "links":[{"rel":"self","type":"application/opds+json","href":"\(url.lastPathComponent)"}],
         \(collections)}
        """
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/opds+json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}


final class BookLibraryPublicationYearTests: XCTestCase {
    @MainActor
    func testCatalogKeepsCivilYearAndParsedInstantInFeedOrder() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BookPublicationDateURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let titles = ["Date only", "West offset", "East offset", "Missing date", "Invalid date"]
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let instants: [Date?] = [
            utc.date(from: DateComponents(year: 2024, month: 1, day: 1)),
            utc.date(from: DateComponents(year: 2025, month: 1, day: 1, hour: 7, minute: 30)),
            utc.date(from: DateComponents(year: 2024, month: 12, day: 31, hour: 16, minute: 30)),
            nil,
            nil,
        ]

        for document in ["catalog.json", "catalog.atom"] {
            let url = URL(string: "https://opds-publication-year.example/\(document)")!
            let (publications, error) = await BookLibraryViewModel.fetchPublications(from: url, session: session)
            XCTAssertNil(error, document)
            XCTAssertEqual(publications.map(\.title), titles, document)
            XCTAssertEqual(publications.map(\.publicationDate), instants, document)
            XCTAssertEqual(publications.map(\.publicationCivilYear), [2024, 2024, 2025, nil, nil], document)
            XCTAssertEqual(publications.map(\.publicationYearText), ["2024", "2024", "2025", nil, nil], document)
        }
    }

    func testExistingPublicationInitializersKeepTheirDatePresentation() {
        let date = Date(timeIntervalSince1970: 1_735_716_600)
        let publication = Publication(title: "Legacy", publicationDate: date)
        let expected = Calendar.current.dateComponents([.year], from: date).year.map { String($0) }

        XCTAssertNil(publication.publicationCivilYear)
        XCTAssertEqual(publication.publicationYearText, expected)
        XCTAssertNil(Publication(title: "Undated").publicationYearText)
    }
}

private final class BookPublicationDateURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "opds-publication-year.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let isAtom = url.pathExtension == "atom"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                      headerFields: ["Content-Type": isAtom ? "application/atom+xml" : "application/opds+json"])!
        let data = Data((isAtom ? Self.atomCatalog : Self.jsonCatalog).utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static let jsonCatalog = #"""
    {
      "metadata": {"title": "Catalog"},
      "links": [{"rel": "self", "href": "catalog.json"}],
      "publications": [
        {"metadata": {"title": "Date only", "published": "2024-01-01"},
         "links": [{"rel": "http://opds-spec.org/acquisition", "href": "date.epub"}]},
        {"metadata": {"title": "West offset", "published": "2024-12-31T23:30:00-08:00"},
         "links": [{"rel": "http://opds-spec.org/acquisition", "href": "west.epub"}]},
        {"metadata": {"title": "East offset", "published": "2025-01-01T00:30:00+08:00"},
         "links": [{"rel": "http://opds-spec.org/acquisition", "href": "east.epub"}]},
        {"metadata": {"title": "Missing date"},
         "links": [{"rel": "http://opds-spec.org/acquisition", "href": "missing.epub"}]},
        {"metadata": {"title": "Invalid date", "published": "not-a-date"},
         "links": [{"rel": "http://opds-spec.org/acquisition", "href": "invalid.epub"}]}
      ]
    }
    """#

    private static let atomCatalog = #"""
    <feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/terms/">
      <title>Catalog</title>
      <entry><title>Date only</title><dc:issued>2024-01-01</dc:issued>
        <link rel="http://opds-spec.org/acquisition" href="date.epub"/></entry>
      <entry><title>West offset</title><published>2024-12-31T23:30:00-08:00</published>
        <link rel="http://opds-spec.org/acquisition" href="west.epub"/></entry>
      <entry><title>East offset</title><published>2025-01-01T00:30:00+08:00</published>
        <link rel="http://opds-spec.org/acquisition" href="east.epub"/></entry>
      <entry><title>Missing date</title><link rel="http://opds-spec.org/acquisition" href="missing.epub"/></entry>
      <entry><title>Invalid date</title><published>not-a-date</published>
        <link rel="http://opds-spec.org/acquisition" href="invalid.epub"/></entry>
    </feed>
    """#
}
