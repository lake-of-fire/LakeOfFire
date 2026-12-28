import Foundation
import XCTest
@preconcurrency import WebKit
@testable import LakeOfFireContent
@testable import LakeOfFireReader

/// Full-host boundary tests. These are not part of the isolated fingerprint
/// package: they execute the real WKURLSchemeHandler, decoder and lease store.
private final class ServingSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    let completed = XCTestExpectation(description: "scheme terminal callback")
    private(set) var responses = [URLResponse]()
    private(set) var bytes = Data()
    private(set) var failures = [Error]()
    private(set) var finishCount = 0

    init(_ request: URLRequest) { self.request = request }
    func didReceive(_ response: URLResponse) {
        XCTAssertTrue(Thread.isMainThread)
        responses.append(response)
    }
    func didReceive(_ data: Data) { bytes.append(data) }
    func didFinish() { finishCount += 1; completed.fulfill() }
    func didFailWithError(_ error: Error) { failures.append(error); completed.fulfill() }
}

final class EbookServingHandlerTests: XCTestCase {
    private let sourceURL = URL(string: "ebook://ebook/load/local/Books/shared.epub")!

    private func package(
        _ text: String = "Chapter",
        selected: String = "OPS/book.opf",
        opf: String = "<package><spine/></package>",
        resources: [(String, Data)] = []
    ) async throws -> ReaderEBookServingPackage {
        let files: [(String, String)] = [
            ("mimetype", "application/epub+zip"),
            ("META-INF/container.xml", "<container xmlns='urn:oasis:names:tc:opendocument:xmlns:container'><rootfiles><rootfile full-path='OPS/book.opf' media-type='application/oebps-package+xml'/><rootfile full-path='Other/book.opf' media-type='application/oebps-package+xml'/></rootfiles></container>"),
            ("OPS/book.opf", opf),
            ("Other/book.opf", "<package><spine/></package>"),
            ("OPS/chapter.xhtml", text),
        ]
        let entries = files.map { ($0.0, Data($0.1.utf8)) } + resources
        let bytes = EBookZIPPathFixture.archive(entries.map {
            .init(name: Data($0.0.utf8), bytes: $0.1)
        })
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let snapshot = try await ReaderEBookPackageSnapshot.capture(at: url)
        return try .init(sourceURL: sourceURL, snapshot: snapshot, packageDocumentPath: selected)
    }

    private func request(route: String = "entry", session: String?, subpath: String? = "OPS/chapter.xhtml") -> URLRequest {
        var components = URLComponents(string: "ebook://ebook/" + route)!
        components.queryItems = [URLQueryItem(name: "sourceURL", value: sourceURL.absoluteString)]
        if let session { components.queryItems?.append(.init(name: "packageSessionID", value: session)) }
        if let subpath { components.queryItems?.append(.init(name: "subpath", value: subpath)) }
        var request = URLRequest(url: components.url!)
        request.mainDocumentURL = sourceURL
        request.setValue(sourceURL.absoluteString, forHTTPHeaderField: "X-Ebook-Source-URL")
        if let session { request.setValue(session, forHTTPHeaderField: "X-Ebook-Package-Session") }
        return request
    }

    @MainActor
    private func handler(_ store: ReaderEBookServingSessionStore) -> EbookURLSchemeHandler {
        let handler = EbookURLSchemeHandler()
        handler.packageSessions = store
        // The physical file URL is intentionally unresolvable. Bound resources
        // must be supplied by their owned package rather than this manager.
        handler.readerFileManager = ReaderFileManager()
        return handler
    }

    @MainActor
    func testDirectSectionUsesDeclaredStylesheetMIMEForTheSelectedRenditionOnly() async throws {
        let opf = """
        <package xmlns="http://www.idpf.org/2007/opf" xmlns:foreign="urn:foreign">
          <manifest>
            <item href="Styles/outer" media-type="text/css"/>
            <item href="Nested/%E6%97%A5%E6%9C%AC%252F" media-type="text/css"/>
            <item href="image.svg" media-type="text/css"/>
            <item href="conflict" media-type="text/css"/>
            <item href="./conflict" media-type="application/octet-stream"/>
            <foreign:item href="foreign" media-type="text/css"/>
            <item href="//invalid.invalid/OPS/unowned" media-type="text/css"/>
          </manifest>
          <spine/>
        </package>
        """
        let outer = Data("@import url(../Nested/%E6%97%A5%E6%9C%AC%252F?rev=4);".utf8)
        let inner = Data([0xff, 0xfe]) + Data("p { color: blue }".utf16.flatMap { unit in
            [UInt8(truncatingIfNeeded: unit), UInt8(unit >> 8)]
        })
        let resources = [
            ("OPS/Styles/outer", outer), ("OPS/Nested/日本%2F", inner),
            ("OPS/image.svg", Data("<svg/>".utf8)), ("OPS/conflict", Data("body {}".utf8)),
            ("OPS/foreign", Data("body {}".utf8)), ("OPS/unowned", Data("body {}".utf8)),
        ]
        let store = ReaderEBookServingSessionStore()
        let firstPackage = try await package(opf: opf, resources: resources)
        let alternatePackage = try await package(selected: "Other/book.opf", opf: opf, resources: resources)
        let lease = try store.install(firstPackage)
        let alternate = try store.install(alternatePackage)
        let handler = handler(store), webView = WKWebView()

        func run(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
            let task = ServingSchemeTask(request)
            handler.webView(webView, start: task)
            await fulfillment(of: [task.completed], timeout: 10)
            XCTAssertEqual(task.finishCount, 1)
            XCTAssertTrue(task.failures.isEmpty)
            return (try XCTUnwrap(task.responses.first as? HTTPURLResponse), task.bytes)
        }

        func resource(_ href: String, lease: ReaderEBookServingLease) throws -> URLRequest {
            let base = ebookProcessedSectionBaseURL(
                sourceURL: sourceURL, sectionHref: "OPS/chapter.xhtml",
                generationID: lease.generationID, packageSessionID: lease.id
            )
            let baseURL = try XCTUnwrap(URL(string: base))
            let url = try XCTUnwrap(URL(string: href, relativeTo: baseURL)?.absoluteURL)
            var document = URLComponents(url: request(route: "processed-section", session: lease.id).url!,
                                         resolvingAgainstBaseURL: false)!
            document.queryItems?.append(.init(name: "direct", value: "1"))
            var asset = URLRequest(url: url)
            asset.mainDocumentURL = document.url
            return asset
        }

        let (outerResponse, outerBytes) = try await run(resource("Styles/outer?rev=7#theme", lease: lease))
        XCTAssertEqual(outerResponse.mimeType, "text/css")
        XCTAssertEqual(outerBytes, outer)
        let (innerResponse, innerBytes) = try await run(resource("Nested/%E6%97%A5%E6%9C%AC%252F?rev=4", lease: lease))
        XCTAssertEqual(innerResponse.value(forHTTPHeaderField: "Content-Type"), "text/css; charset=utf-16le")
        XCTAssertEqual(innerBytes, inner)
        let (rawResponse, rawBytes) = try await run(request(session: lease.id, subpath: "OPS/Styles/outer"))
        XCTAssertEqual(rawResponse.mimeType, "application/octet-stream")
        XCTAssertEqual(rawBytes, outer)
        let (otherResponse, _) = try await run(resource("Styles/outer", lease: alternate))
        XCTAssertEqual(otherResponse.mimeType, "application/octet-stream")
        for (name, expected) in [
            ("image.svg", "image/svg+xml"), ("conflict", "application/octet-stream"),
            ("foreign", "application/octet-stream"), ("unowned", "application/octet-stream"),
        ] {
            let (response, _) = try await run(resource(name, lease: lease))
            XCTAssertEqual(response.mimeType, expected, name)
        }
    }

    @MainActor
    func testEntryUsesOwnedSnapshotAfterOriginalRemoval() async throws {
        let package = try await package("Retained original")
        let store = ReaderEBookServingSessionStore(), lease = try store.install(package)
        let handler = handler(store), webView = WKWebView()
        let task = ServingSchemeTask(request(session: lease.id))
        handler.webView(webView, start: task)
        await fulfillment(of: [task.completed], timeout: 10)
        XCTAssertEqual(task.bytes, Data("Retained original".utf8))
        XCTAssertEqual(task.finishCount, 1)
        XCTAssertTrue(task.failures.isEmpty)
    }

    @MainActor
    func testEntriesDescriptorPublishesTheActuallySelectedRendition() async throws {
        let package = try await package("Rendition", selected: "Other/book.opf")
        let store = ReaderEBookServingSessionStore(), lease = try store.install(package)
        let handler = handler(store), webView = WKWebView()
        let task = ServingSchemeTask(request(route: "entries", session: lease.id, subpath: nil))
        handler.webView(webView, start: task)
        await fulfillment(of: [task.completed], timeout: 10)
        let descriptor = try XCTUnwrap(JSONSerialization.jsonObject(with: task.bytes) as? [String: Any])
        XCTAssertEqual(descriptor["packageDocumentPath"] as? String, "Other/book.opf")
        XCTAssertEqual(task.finishCount, 1)
        XCTAssertTrue(task.failures.isEmpty)
    }

    @MainActor
    func testProcessedSectionCarriesItsOriginalSnapshotThroughCacheAndProcessor() async throws {
        let package = try await package("Original processing input")
        let store = ReaderEBookServingSessionStore(), lease = try store.install(package)
        let handler = handler(store), webView = WKWebView()
        let cacheRead = expectation(description: "cache reader retains bound source")
        let processed = expectation(description: "processor retains bound source")
        handler.ebookProcessedTextCacheReader = { _, _, _ in
            let source = try XCTUnwrap(EbookPackageProcessingContext.source)
            XCTAssertTrue(source.lease === lease)
            try await source.validate()
            cacheRead.fulfill()
            return nil
        }
        handler.ebookTextProcessor = { _, _, text, _, _, _, _, _, _ in
            let source = try XCTUnwrap(EbookPackageProcessingContext.source)
            XCTAssertTrue(source.lease === lease)
            XCTAssertEqual(text, "Original processing input")
            try await source.validate()
            processed.fulfill()
            return EbookProcessedSectionPayload(
                documentHTML: Data("<html><body>processed</body></html>".utf8),
                segmentSidecar: Data()
            )
        }
        let task = ServingSchemeTask(request(route: "processed-section", session: lease.id))
        handler.webView(webView, start: task)
        await fulfillment(of: [cacheRead, processed, task.completed], timeout: 10)
        XCTAssertEqual(task.finishCount, 1)
        XCTAssertTrue(task.failures.isEmpty)
        withExtendedLifetime((handler, store, webView)) {}
    }

    @MainActor
    func testSamePhysicalURLInTwoReadersKeepsDistinctRevisions() async throws {
        let first = try await package("First"), second = try await package("Second")
        let a = ReaderEBookServingSessionStore(), b = ReaderEBookServingSessionStore()
        let leaseA = try a.install(first), leaseB = try b.install(second)
        let handlerA = handler(a), handlerB = handler(b)
        let webA = WKWebView(), webB = WKWebView()
        let taskA = ServingSchemeTask(request(session: leaseA.id))
        let taskB = ServingSchemeTask(request(session: leaseB.id))
        handlerA.webView(webA, start: taskA)
        handlerB.webView(webB, start: taskB)
        await fulfillment(of: [taskA.completed, taskB.completed], timeout: 10)
        XCTAssertEqual(taskA.bytes, Data("First".utf8))
        XCTAssertEqual(taskB.bytes, Data("Second".utf8))
        XCTAssertTrue(taskA.failures.isEmpty && taskB.failures.isEmpty)
    }

    @MainActor
    func testWithdrawalBeforeTerminalPublicationRejectsTheCapturedRequest() async throws {
        let package = try await package("Must not publish")
        let store = ReaderEBookServingSessionStore(), lease = try store.install(package)
        let handler = handler(store), webView = WKWebView()
        // Production WebKit retains its registered handler. This direct-call
        // fixture must retain it until the detached serving work settles too.
        defer { withExtendedLifetime(handler) {} }
        let task = ServingSchemeTask(request(session: lease.id))
        handler.webView(webView, start: task)
        // start captures synchronously. Terminal callbacks run on MainActor;
        // revoke before this actor yields, without sleeping for a guessed race.
        store.withdraw(lease)
        await fulfillment(of: [task.completed], timeout: 10)
        XCTAssertEqual(task.failures.count, 1)
        XCTAssertEqual(task.finishCount, 0)
        XCTAssertTrue(task.responses.isEmpty && task.bytes.isEmpty)
    }

    @MainActor
    func testBoundReaderRejectsMissingForeignAndWithdrawnCapabilitiesWithoutFallback() async throws {
        let package = try await package("No fallback")
        let store = ReaderEBookServingSessionStore(), foreign = ReaderEBookServingSessionStore()
        let lease = try store.install(package), other = try foreign.install(package)
        let handler = handler(store), webView = WKWebView()
        store.withdraw(lease)
        for id in [nil, other.id, lease.id] as [String?] {
            let task = ServingSchemeTask(request(session: id))
            handler.webView(webView, start: task)
            XCTAssertEqual(task.failures.count, 1)
            XCTAssertEqual(task.finishCount, 0)
            XCTAssertTrue(task.responses.isEmpty && task.bytes.isEmpty)
        }
    }

    @MainActor
    func testConflictingSourceHeaderCannotOverrideTheRequestOwner() async throws {
        let package = try await package("No retarget")
        let store = ReaderEBookServingSessionStore(), lease = try store.install(package)
        let handler = handler(store), webView = WKWebView()
        var source = request(session: lease.id)
        source.setValue("ebook://ebook/load/local/Books/other.epub", forHTTPHeaderField: "X-Ebook-Source-URL")
        let task = ServingSchemeTask(source)
        handler.webView(webView, start: task)
        XCTAssertEqual(task.failures.count, 1)
        XCTAssertTrue(task.responses.isEmpty && task.bytes.isEmpty)
    }

    @MainActor
    func testProcessedSectionInjectsReaderScriptsOnlyForDirectLoads() async throws {
        let package = try await package("<html><head><title>Ch</title></head><body><p>本文</p></body></html>")
        let store = ReaderEBookServingSessionStore(), lease = try store.install(package)
        let handler = handler(store), webView = WKWebView()
        handler.ebookTextProcessor = { _, _, text, _, _, _, _, _, _ in
            EbookProcessedSectionPayload(documentHTML: Data(text.utf8), segmentSidecar: Data())
        }
        let priorReader = EbookViewerAssetCache.shared.externalViewerAsset(forWebPath: EbookURLSchemeHandler.readerEbookScriptWebPath)
        let priorVertical = EbookViewerAssetCache.shared.externalViewerAsset(forWebPath: EbookURLSchemeHandler.readerVerticalWritingScriptWebPath)
        EbookURLSchemeHandler.registerSharedViewerAssetData(
            Data("window.__readerScript = 1;".utf8),
            forWebPath: EbookURLSchemeHandler.readerEbookScriptWebPath,
            mimeType: "application/javascript"
        )
        EbookURLSchemeHandler.registerSharedViewerAssetData(
            Data("window.__verticalScript = 2;".utf8),
            forWebPath: EbookURLSchemeHandler.readerVerticalWritingScriptWebPath,
            mimeType: "application/javascript"
        )
        defer {
            EbookViewerAssetCache.shared.setExternalViewerAsset(priorReader, forWebPath: EbookURLSchemeHandler.readerEbookScriptWebPath)
            EbookViewerAssetCache.shared.setExternalViewerAsset(priorVertical, forWebPath: EbookURLSchemeHandler.readerVerticalWritingScriptWebPath)
        }

        var directComponents = URLComponents(url: request(route: "processed-section", session: lease.id).url!, resolvingAgainstBaseURL: false)!
        directComponents.queryItems?.append(.init(name: "direct", value: "1"))
        var directRequest = URLRequest(url: directComponents.url!)
        directRequest.mainDocumentURL = sourceURL
        directRequest.setValue(sourceURL.absoluteString, forHTTPHeaderField: "X-Ebook-Source-URL")
        directRequest.setValue(lease.id, forHTTPHeaderField: "X-Ebook-Package-Session")
        let directTask = ServingSchemeTask(directRequest)
        handler.webView(webView, start: directTask)
        await fulfillment(of: [directTask.completed], timeout: 10)
        XCTAssertTrue(directTask.failures.isEmpty)
        let directHTML = try XCTUnwrap(String(data: directTask.bytes, encoding: .utf8))
        XCTAssertTrue(directHTML.contains(#"id="mnb-ebook-reader-script""#))
        XCTAssertTrue(directHTML.contains(#"id="mnb-ebook-vertical-writing-script""#))

        let searchTask = ServingSchemeTask(request(route: "processed-section", session: lease.id))
        handler.webView(webView, start: searchTask)
        await fulfillment(of: [searchTask.completed], timeout: 10)
        XCTAssertTrue(searchTask.failures.isEmpty)
        let searchHTML = try XCTUnwrap(String(data: searchTask.bytes, encoding: .utf8))
        XCTAssertFalse(searchHTML.contains(#"id="mnb-ebook-reader-script""#))
        XCTAssertFalse(searchHTML.contains(#"id="mnb-ebook-vertical-writing-script""#))
    }
}
