import XCTest
@preconcurrency import WebKit
import SwiftCloudDrive
import SwiftSoup
import ZIPFoundation
@testable import LakeOfFireContent
@testable import LakeOfFireFiles
@testable import LakeOfFireReader

private final class TestURLSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    private(set) var responses = [URLResponse]()
    private(set) var data = [Data]()
    private(set) var finishCount = 0
    private(set) var failures = [any Swift.Error]()
    var onResponse: (() -> Void)?
    var onData: (() -> Void)?
    var onTerminal: (() -> Void)?

    init(request: URLRequest) {
        self.request = request
    }

    func didReceive(_ response: URLResponse) {
        responses.append(response)
        onResponse?()
    }

    func didReceive(_ data: Data) {
        self.data.append(data)
        onData?()
    }

    func didFinish() {
        finishCount += 1
        onTerminal?()
    }

    func didFailWithError(_ error: any Swift.Error) {
        failures.append(error)
        onTerminal?()
    }
}

private final class LockedCancellationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

private func requestWithoutURL() -> URLRequest {
    var request = URLRequest(url: URL(string: "about:blank")!)
    request.url = nil
    return request
}

final class URLSchemeTaskCompletionOwnershipTests: XCTestCase {
    private func makeDeliveryFontAsset() -> SharedReaderFontAsset {
        SharedReaderFontAsset(
            systemFontNames: ["ReaderTest": "ReaderTest"],
            horizontalFamilyName: "ReaderTest",
            verticalFamilyName: "ReaderTest"
        )
    }

    @MainActor
    private func assertFontDeliveryStops(
        handler: any WKURLSchemeHandler,
        url: URL,
        afterResponse: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let webView = WKWebView()
        let task = TestURLSchemeTask(request: URLRequest(url: url))
        let stopped = expectation(description: "Stopped during font delivery")
        let stop = {
            handler.webView(webView, stop: task)
            stopped.fulfill()
        }
        if afterResponse {
            task.onResponse = stop
        } else {
            task.onData = stop
        }

        handler.webView(webView, start: task)
        await fulfillment(of: [stopped], timeout: 5)
        // Delivery runs synchronously on the main actor with no suspension
        // between its callbacks. Resuming here observes that delivery's end.
        XCTAssertEqual(task.responses.count, 1, file: file, line: line)
        XCTAssertEqual((task.responses.first as? HTTPURLResponse)?.statusCode, 200, file: file, line: line)
        XCTAssertEqual(task.data.count, afterResponse ? 0 : 1, file: file, line: line)
        if !afterResponse {
            XCTAssertFalse(task.data.first?.isEmpty ?? true, file: file, line: line)
        }
        XCTAssertEqual(task.finishCount, 0, file: file, line: line)
        XCTAssertTrue(task.failures.isEmpty, file: file, line: line)
        task.onResponse = nil
        task.onData = nil
    }

    @MainActor
    func testReaderFileHandlerStopsAfterResponseCallback() async throws {
        let handler = ReaderFileURLSchemeHandler()
        handler.sharedReaderFontAsset = makeDeliveryFontAsset()
        try await assertFontDeliveryStops(
            handler: handler,
            url: XCTUnwrap(URL(string: "reader-file://file/manabi-fonts.css?family=ReaderTest")),
            afterResponse: true
        )
    }

    @MainActor
    func testReaderFileHandlerStopsAfterDataCallback() async throws {
        let handler = ReaderFileURLSchemeHandler()
        handler.sharedReaderFontAsset = makeDeliveryFontAsset()
        try await assertFontDeliveryStops(
            handler: handler,
            url: XCTUnwrap(URL(string: "reader-file://file/manabi-fonts.css?family=ReaderTest")),
            afterResponse: false
        )
    }

    @MainActor
    func testEbookHandlerStopsAfterResponseCallback() async throws {
        let handler = EbookURLSchemeHandler()
        handler.sharedReaderFontAsset = makeDeliveryFontAsset()
        try await assertFontDeliveryStops(
            handler: handler,
            url: XCTUnwrap(URL(string: "ebook://ebook/load/manabi-fonts.css?family=ReaderTest")),
            afterResponse: true
        )
    }

    @MainActor
    func testEbookHandlerStopsAfterDataCallback() async throws {
        let handler = EbookURLSchemeHandler()
        handler.sharedReaderFontAsset = makeDeliveryFontAsset()
        try await assertFontDeliveryStops(
            handler: handler,
            url: XCTUnwrap(URL(string: "ebook://ebook/load/manabi-fonts.css?family=ReaderTest")),
            afterResponse: false
        )
    }

    @MainActor
    func testInternalHandlerStopsAfterResponseCallback() async throws {
        let handler = InternalURLSchemeHandler()
        handler.sharedReaderFontAsset = makeDeliveryFontAsset()
        try await assertFontDeliveryStops(
            handler: handler,
            url: XCTUnwrap(URL(string: "internal://local/manabi-fonts.css?family=ReaderTest")),
            afterResponse: true
        )
    }

    @MainActor
    func testInternalHandlerStopsAfterDataCallback() async throws {
        let handler = InternalURLSchemeHandler()
        handler.sharedReaderFontAsset = makeDeliveryFontAsset()
        try await assertFontDeliveryStops(
            handler: handler,
            url: XCTUnwrap(URL(string: "internal://local/manabi-fonts.css?family=ReaderTest")),
            afterResponse: false
        )
    }

    @MainActor
    func testInternalReaderLoaderRejectsMalformedOrAmbiguousSource() throws {
        let handler = InternalURLSchemeHandler()
        let webView = WKWebView()
        for string in [
            "internal://local/load/reader?reader-url=javascript%3Aalert%281%29",
            "internal://local/load/reader?reader-url=https%3A%2F%2Fexample.org&other=1",
            "internal://local/load/reader-extra?reader-url=https%3A%2F%2Fexample.org",
            "internal://user@local/snippet?key=some-key",
            "internal://local:8080/snippet?key=some-key",
        ] {
            let task = TestURLSchemeTask(request: URLRequest(url: try XCTUnwrap(URL(string: string))))
            handler.webView(webView, start: task)
            XCTAssertEqual(task.failures.count, 1, string)
            XCTAssertEqual(task.finishCount, 0, string)
            XCTAssertTrue(task.responses.isEmpty, string)
        }
    }

    @MainActor
    func testInternalReaderLoaderAcceptsValidatedSource() throws {
        let handler = InternalURLSchemeHandler()
        let webView = WKWebView()
        let url = try XCTUnwrap(URL(
            string: "internal://local/load/reader?reader-url=https%3A%2F%2Fexample.org%2Farticle"
        ))
        let task = TestURLSchemeTask(request: URLRequest(url: url))

        handler.webView(webView, start: task)

        XCTAssertTrue(task.failures.isEmpty)
        XCTAssertEqual(task.finishCount, 1)
        XCTAssertEqual(task.responses.count, 1)
        XCTAssertEqual(task.data.count, 1)
        let response = try XCTUnwrap(task.responses.first)
        let bytes = try XCTUnwrap(task.data.first)
        XCTAssertEqual(response.mimeType, "text/html")
        XCTAssertEqual(response.textEncodingName?.lowercased(), "utf-8")
        XCTAssertEqual(response.expectedContentLength, Int64(bytes.count))
        XCTAssertFalse(bytes.isEmpty)

        let html = try XCTUnwrap(String(data: bytes, encoding: .utf8))
        let document = try SwiftSoup.parse(html)
        let declarations = try document.select("meta[name=color-scheme]")
        XCTAssertEqual(declarations.count, 1)
        XCTAssertEqual(try document.select("head > meta[name=color-scheme]").first()?.attr("content"), "light dark")
        let body = try XCTUnwrap(document.body())
        XCTAssertTrue(body.children().isEmpty)
        XCTAssertEqual(try body.text(), "")
    }

    @MainActor
    func testInternalDirectSnippetKeepsEmptyBootstrapResponse() throws {
        let handler = InternalURLSchemeHandler()
        let webView = WKWebView()
        let url = try XCTUnwrap(ReaderContentLoader.snippetURL(key: "empty-bootstrap"))
        let task = TestURLSchemeTask(request: URLRequest(url: url))

        handler.webView(webView, start: task)

        XCTAssertTrue(task.failures.isEmpty)
        XCTAssertEqual(task.finishCount, 1)
        XCTAssertEqual(task.responses.count, 1)
        let response = try XCTUnwrap(task.responses.first)
        XCTAssertEqual(response.mimeType, "text/html")
        XCTAssertEqual(response.expectedContentLength, 0)
        XCTAssertNil(response.textEncodingName)
        XCTAssertEqual(task.data, [Data()])
    }

    @MainActor
    func testInternalReaderLoaderHostIsCaseInsensitive() throws {
        let handler = InternalURLSchemeHandler()
        let webView = WKWebView()
        let url = try XCTUnwrap(URL(
            string: "internal://LOCAL/load/reader?reader-url=https%3A%2F%2Fexample.org%2Farticle"
        ))
        let task = TestURLSchemeTask(request: URLRequest(url: url))

        handler.webView(webView, start: task)

        XCTAssertTrue(task.failures.isEmpty)
        XCTAssertEqual(task.finishCount, 1)
        XCTAssertEqual(task.responses.first?.mimeType, "text/html")
    }

    @MainActor
    func testInternalDocumentHandlerOnlyServesKnownBootstrapRoutes() throws {
        let handler = InternalURLSchemeHandler()
        let webView = WKWebView()
        let snippet = TestURLSchemeTask(request: URLRequest(url: try XCTUnwrap(
            URL(string: "internal://local/snippet?key=valid-key")
        )))
        handler.webView(webView, start: snippet)
        XCTAssertEqual(snippet.finishCount, 1)
        XCTAssertTrue(snippet.failures.isEmpty)
        XCTAssertEqual(snippet.responses.first?.mimeType, "text/html")

        for value in [
            "internal://LOCAL/load/other",
            "internal://local/load/reader-other?reader-url=https%3A%2F%2Fexample.org",
            "internal://local/snippet-other?key=valid-key",
            "internal://local/snippet?key=valid-key&other=1",
            "internal://local/unknown",
        ] {
            let task = TestURLSchemeTask(request: URLRequest(url: try XCTUnwrap(URL(string: value))))
            handler.webView(webView, start: task)
            XCTAssertEqual(task.failures.count, 1, value)
            XCTAssertEqual(task.finishCount, 0, value)
            XCTAssertTrue(task.responses.isEmpty, value)
        }
    }

    func testCancellationRejectsLaterCompletion() {
        let ownership = URLSchemeTaskCompletionOwnership()
        let task = NSObject()

        ownership.begin(task)
        XCTAssertTrue(ownership.isActive(task))

        XCTAssertTrue(ownership.cancel(task))
        XCTAssertFalse(ownership.isActive(task))
        XCTAssertFalse(ownership.claimCompletion(task))
    }

    func testOnlyOneTerminalClaimSucceeds() {
        let ownership = URLSchemeTaskCompletionOwnership()
        let task = NSObject()

        ownership.begin(task)

        XCTAssertTrue(ownership.claimCompletion(task))
        XCTAssertFalse(ownership.isActive(task))
        XCTAssertFalse(ownership.claimCompletion(task))
        XCTAssertFalse(ownership.cancel(task))
    }

    func testEqualHashObjectsRetainIndependentOwnership() {
        final class CollidingTask: NSObject {
            override var hash: Int { 1 }
        }

        let ownership = URLSchemeTaskCompletionOwnership()
        let first = CollidingTask()
        let second = CollidingTask()
        XCTAssertEqual(first.hash, second.hash)

        ownership.begin(first)
        ownership.begin(second)

        XCTAssertTrue(ownership.cancel(first))
        XCTAssertFalse(ownership.claimCompletion(first))
        XCTAssertTrue(ownership.claimCompletion(second))
    }

    func testCancellationInvokesAttachedWorkCancellationExactlyOnce() {
        let ownership = URLSchemeTaskCompletionOwnership()
        let task = NSObject()
        let cancellationCount = LockedCancellationCounter()

        ownership.begin(task)
        XCTAssertTrue(ownership.attachCancellation(task) {
            cancellationCount.increment()
        })

        XCTAssertTrue(ownership.cancel(task))
        XCTAssertEqual(cancellationCount.value, 1)
        XCTAssertFalse(ownership.cancel(task))
        XCTAssertEqual(cancellationCount.value, 1)
    }

    func testLateWorkAttachmentCancelsImmediatelyAfterTaskStops() {
        let ownership = URLSchemeTaskCompletionOwnership()
        let task = NSObject()
        let cancellationCount = LockedCancellationCounter()

        ownership.begin(task)
        XCTAssertTrue(ownership.cancel(task))
        XCTAssertFalse(ownership.attachCancellation(task) {
            cancellationCount.increment()
        })
        XCTAssertEqual(cancellationCount.value, 1)
    }

    func testSuccessfulCompletionReleasesWorkWithoutCancellingIt() {
        let ownership = URLSchemeTaskCompletionOwnership()
        let task = NSObject()
        let cancellationCount = LockedCancellationCounter()

        ownership.begin(task)
        XCTAssertTrue(ownership.attachCancellation(task) {
            cancellationCount.increment()
        })

        XCTAssertTrue(ownership.claimCompletion(task))
        XCTAssertEqual(cancellationCount.value, 0)
        XCTAssertFalse(ownership.cancel(task))
        XCTAssertEqual(cancellationCount.value, 0)
    }

    @MainActor
    func testReaderFileHandlerTerminatesMalformedRequest() {
        let handler = ReaderFileURLSchemeHandler()
        let task = TestURLSchemeTask(request: requestWithoutURL())
        let webView = WKWebView()

        handler.webView(webView, start: task)
        handler.webView(webView, stop: task)

        XCTAssertEqual(task.failures.count, 1)
        XCTAssertEqual(task.finishCount, 0)
        XCTAssertTrue(task.responses.isEmpty)
    }

    @MainActor
    func testReaderFileHandlerRespondsWithPackageEntryMIMEAndEncoding() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("reader-package-response-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let drive = try await CloudDrive(storage: .localDirectory(rootURL: root))
        let archiveURL = drive.rootDirectory.appendingPathComponent("book.epub")
        guard let archive = Archive(url: archiveURL, accessMode: .create) else {
            XCTFail("Expected package archive to be created")
            return
        }
        let entries: [(String, Data, String, String?)] = [
            ("cover.jpg", Data([0xFF, 0xD8, 0xFF]), "image/jpeg", nil),
            ("diagram.svg", Data("<svg/>".utf8), "image/svg+xml", "utf-8"),
            ("opaque.unknown-manabi-format", Data([0x01, 0x02]), "application/octet-stream", nil),
        ]
        for (path, data, _, _) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }

        let manager = ReaderFileManager()
        manager.localDrive = drive
        let handler = ReaderFileURLSchemeHandler()
        await { @ReaderFileURLSchemeActor in
            handler.readerFileManager = manager
        }()
        let webView = WKWebView()

        for (path, data, expectedMIME, expectedEncoding) in entries {
            var components = URLComponents(string: "reader-file://file/load/local/book.epub")!
            components.queryItems = [URLQueryItem(name: "subpath", value: path)]
            let task = TestURLSchemeTask(request: URLRequest(url: try XCTUnwrap(components.url)))
            let terminal = expectation(description: "Package response for \(path)")
            task.onTerminal = { terminal.fulfill() }

            handler.webView(webView, start: task)
            await fulfillment(of: [terminal], timeout: 5)

            XCTAssertTrue(task.failures.isEmpty, path)
            XCTAssertEqual(task.finishCount, 1, path)
            XCTAssertEqual(task.responses.first?.mimeType, expectedMIME, path)
            XCTAssertEqual(task.responses.first?.textEncodingName, expectedEncoding, path)
            XCTAssertEqual(task.data.first, data, path)
        }
    }

    @MainActor
    func testEbookHandlerDoesNotServeViewerShellForMissingBundledAsset() async throws {
        let handler = EbookURLSchemeHandler()
        handler.readerFileManager = ReaderFileManager()
        let webView = WKWebView()

        func load(_ path: String) async throws -> (response: HTTPURLResponse, data: [Data]) {
            let url = try XCTUnwrap(URL(string: "ebook://ebook\(path)"))
            let task = TestURLSchemeTask(request: URLRequest(url: url))
            let terminal = expectation(description: "Ebook response for \(path)")
            task.onTerminal = { terminal.fulfill() }

            handler.webView(webView, start: task)
            await fulfillment(of: [terminal], timeout: 5)

            XCTAssertTrue(task.failures.isEmpty, path)
            XCTAssertEqual(task.finishCount, 1, path)
            XCTAssertEqual(task.responses.count, 1, path)
            let response = try XCTUnwrap(task.responses.first as? HTTPURLResponse, path)
            XCTAssertEqual(response.url, url, path)
            return (response, task.data)
        }

        let missing = try await load("/load/viewer-assets/foliate-js/missing-manabi-test-module.js?v=\(EbookURLSchemeHandler.viewerAssetSessionToken)")
        XCTAssertEqual(missing.response.statusCode, 404)
        XCTAssertEqual(missing.response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertTrue(missing.data.isEmpty)

        let bundled = try await load("/load/viewer-assets/foliate-js/progress.js")
        XCTAssertEqual(bundled.response.statusCode, 200)
        XCTAssertNotEqual(bundled.response.mimeType, "text/html")
        let module = try XCTUnwrap(bundled.data.first)
        XCTAssertTrue(String(decoding: module, as: UTF8.self).contains("export class SectionProgress"))

        let book = try await load("/load/local/Books/example.epub")
        XCTAssertEqual(book.response.statusCode, 200)
        XCTAssertEqual(book.response.mimeType, "text/html")
        let shell = try XCTUnwrap(book.data.first)
        XCTAssertTrue(String(decoding: shell, as: UTF8.self).contains("/load/viewer-assets/foliate-js/ebook-viewer.bundle.js"))
    }

    @MainActor
    func testEbookHandlerStopsMissingViewerAssetAfterResponse() async throws {
        let handler = EbookURLSchemeHandler()
        handler.readerFileManager = ReaderFileManager()
        let webView = WKWebView()
        let url = try XCTUnwrap(URL(
            string: "ebook://ebook/load/viewer-assets/foliate-js/missing-manabi-test-module.js"
        ))
        let task = TestURLSchemeTask(request: URLRequest(url: url))
        let received = expectation(description: "Missing viewer asset response")
        task.onResponse = { [weak task] in
            guard let task else { return }
            handler.webView(webView, stop: task)
            received.fulfill()
        }

        handler.webView(webView, start: task)
        await fulfillment(of: [received], timeout: 5)

        XCTAssertEqual(task.responses.count, 1)
        XCTAssertEqual((task.responses.first as? HTTPURLResponse)?.statusCode, 404)
        XCTAssertTrue(task.data.isEmpty)
        XCTAssertEqual(task.finishCount, 0)
        XCTAssertTrue(task.failures.isEmpty)
    }

    @MainActor
    func testEbookHandlerTerminatesMalformedRequest() {
        let handler = EbookURLSchemeHandler()
        let task = TestURLSchemeTask(request: requestWithoutURL())
        let webView = WKWebView()

        handler.webView(webView, start: task)
        handler.webView(webView, stop: task)

        XCTAssertEqual(task.failures.count, 1)
        XCTAssertEqual(task.finishCount, 0)
        XCTAssertTrue(task.responses.isEmpty)
    }
}
