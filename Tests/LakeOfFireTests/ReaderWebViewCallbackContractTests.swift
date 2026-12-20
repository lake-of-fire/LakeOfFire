import XCTest
import SwiftSoup
import JavaScriptCore
@preconcurrency import WebKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import SwiftUI
import Combine
import RealmSwift
@testable import RealmSwiftGaps
@testable import SwiftUIWebView
@testable import LakeOfFireContent
import LakeOfFireFiles
@testable import LakeOfFireReader

private actor ReaderCallbackGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        guard !isOpen else { return }
        isOpen = true
        let waiters = waiters
        self.waiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private enum ReaderCallbackTestError: Error {
    case commitFailed
}

@MainActor
private final class ReaderCallbackViewModel: ReaderViewModel {
    var beforeCommitReturns: (() async throws -> Void)?
    var committedCount = 0
    var finishedContents: [ObjectIdentifier] = []

    override func onNavigationCommitted(content: any ReaderContentProtocol, newState: WebViewState) async throws {
        committedCount += 1
        try await beforeCommitReturns?()
    }

    override func onNavigationFinished(content: any ReaderContentProtocol, newState: WebViewState,
                                      documentIsCurrent: @escaping @MainActor () -> Bool = { true },
                                      completion: ((WebViewState) -> Void)? = nil) {
        finishedContents.append(ObjectIdentifier(content))
        completion?(newState)
    }
}

@MainActor
private final class ReaderCallbackMediaViewModel: ReaderMediaPlayerViewModel {
    var committedContents: [ObjectIdentifier] = []

    override func onNavigationCommitted(
        content: any ReaderContentProtocol, newState: WebViewState, startsNewDocument: Bool = true
    ) async throws {
        committedContents.append(ObjectIdentifier(content))
    }
}

@MainActor
private final class ReaderSettingsDispatchProbe {
    var settingsCount = 0
    var titles: [String] = []
}

@MainActor
private final class ReaderSavedTitlePropagationProbe {
    var task: Task<Void, Never>?
}

@MainActor
private func makeReaderCallbackLibraryConfiguration() -> Realm.Configuration {
    var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
    configuration.objectTypes = [LibraryConfiguration.self, FeedCategory.self, UserScript.self]
    configureLakeOfFireMutationTrackingForTesting(&configuration)
    return configuration
}

@MainActor
private func makeReaderWebViewHandlerFixture() -> (
    handler: ReaderWebViewHandler,
    taskManager: NavigationTaskManager,
    readerContent: ReaderContent,
    readerModeViewModel: ReaderModeViewModel
) {
    let taskManager = NavigationTaskManager()
    let readerContent = ReaderContent()
    let readerModeViewModel = ReaderModeViewModel()
    let handler = ReaderWebViewHandler(
        navigationTaskManager: taskManager,
        readerContent: readerContent,
        readerViewModel: ReaderViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []),
        readerModeViewModel: readerModeViewModel,
        readerMediaPlayerViewModel: ReaderMediaPlayerViewModel(),
        scriptCaller: WebViewScriptCaller(),
        navigator: WebViewNavigator()
    )
    return (handler, taskManager, readerContent, readerModeViewModel)
}


@MainActor
private final class TrackingCacheFrameProbe: NSObject, WKURLSchemeHandler, WKScriptMessageHandler {
    var capture: ((WKFrameInfo) -> Void)?
    var replyCount = 0

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let child = url.scheme == "ebook" && url.path == "/book" ? "<iframe src='/chapter'></iframe>" : ""
        let data = Data("""
            <!doctype html><body>\(child)
            <script>
            window.replies = {};
            window.manabiResolveTrackingSizeCache = (id, value) => { replies[id] = value; };
            window.webkit.messageHandlers.capture.postMessage('ready');
            </script>
            """.utf8)
        task.didReceive(URLResponse(url: url, mimeType: "text/html", expectedContentLength: data.count, textEncodingName: "utf-8"))
        task.didReceive(data)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        capture?(message.frameInfo)
    }
}

@MainActor
private final class ReaderGeneratedReadinessFixture: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler {
    let loaded: XCTestExpectation
    let pending: XCTestExpectation
    let ready: XCTestExpectation
    let receive: @Sendable (WebViewMessage) async -> Void
    let currentBinding: @MainActor () -> WebViewScriptCaller.JavaScriptBindingToken?
    let nativeIsReady: @MainActor () -> Bool
    private var reportedPending = false
    private var reportedReady = false
    private var messageTasks: [Task<Void, Never>] = []

    init(
        loaded: XCTestExpectation,
        pending: XCTestExpectation,
        ready: XCTestExpectation,
        receive: @escaping @Sendable (WebViewMessage) async -> Void,
        currentBinding: @escaping @MainActor () -> WebViewScriptCaller.JavaScriptBindingToken?,
        nativeIsReady: @escaping @MainActor () -> Bool
    ) {
        self.loaded = loaded
        self.pending = pending
        self.ready = ready
        self.receive = receive
        self.currentBinding = currentBinding
        self.nativeIsReady = nativeIsReady
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url!
        // Exercise the real local-scheme injection with a deterministic system
        // font stylesheet. No bundled font file or network access is needed.
        guard url.path == "/manabi-fonts.css" else {
            urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
            return
        }
        let payload = Data("html { font-family: serif; }".utf8)
        urlSchemeTask.didReceive(URLResponse(
            url: url, mimeType: "text/css", expectedContentLength: payload.count, textEncodingName: "utf-8"
        ))
        urlSchemeTask.didReceive(payload)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded.fulfill()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        let receipt = WebViewMessage(
            frameInfo: message.frameInfo, uuid: UUID(), name: message.name, body: body,
            javaScriptBindingToken: currentBinding()
        )
        messageTasks.append(Task { @MainActor in
            await receive(receipt)
            if body["hasRenderReadyMarker"] as? Bool == true,
               body["fontPending"] as? Bool == true,
               !reportedPending {
                reportedPending = true
                pending.fulfill()
            }
            if body["hasReaderRenderReady"] as? Bool == true,
               nativeIsReady(), !reportedReady {
                reportedReady = true
                ready.fulfill()
            }
        })
    }

    func drainMessages() async {
        while !messageTasks.isEmpty {
            let tasks = messageTasks
            messageTasks.removeAll()
            for task in tasks { await task.value }
        }
    }

    func stop() {
        messageTasks.forEach { $0.cancel() }
        messageTasks.removeAll()
    }
}

@MainActor
final class ReaderWebViewCallbackContractTests: XCTestCase {
    private func withMountedSession(
        _ session: ReaderMountedSession,
        run: @MainActor (ReaderMountedPlatformView) async throws -> Void
    ) async throws {
        let root = ReaderMountedSessionView(session: session)
        #if os(iOS)
        let controller = UIHostingController(rootView: root)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        #else
        let controller = NSHostingController(rootView: root)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.orderFront(nil)
        defer { window.close(); window.contentViewController = nil }
        #endif
        try await run(controller.view)
    }

    func testNativeOverlayReceivesWebKitHistoryCommitsThroughPDF() async throws {
        let session = ReaderMountedSession()
        try await withMountedSession(session) { root in
            try await waitForMountedCondition {
                guard let view = session.navigator.webView else { return false }
                return view === self.descendantWebView(in: root)
                    && view.window != nil && view.superview != nil && view.navigationDelegate != nil
            }
            let webView = try XCTUnwrap(session.navigator.webView)
            let base = try XCTUnwrap(URL(string: "readerhistory://local/"))
            var observedCommitCount = session.committed.count
            @MainActor func waitForCommit(_ path: String) async throws {
                do {
                    try await waitForMountedCondition {
                        session.committed.count > observedCommitCount
                            && session.committed.last?.path == path && webView.url?.path == path && !webView.isLoading
                    }
                    observedCommitCount = session.committed.count
                } catch let error as URLError where error.code == .timedOut {
                    XCTFail(
                        "Timed out waiting for \(path) to commit. "
                            + "Current URL: \(webView.url?.absoluteString ?? "nil"), "
                            + "loading: \(webView.isLoading), commits: \(session.committed.map(\.path))"
                    )
                    throw error
                }
            }
            session.navigator.load(URLRequest(url: base.appendingPathComponent("first")))
            try await waitForCommit("/first")
            _ = try await webView.evaluateJavaScript("document.getElementById('pdf').click()")
            try await waitForCommit("/book.pdf")
            XCTAssertEqual(webView.backForwardList.backItem?.url.path, "/first")
            session.navigator.load(URLRequest(url: base.appendingPathComponent("next")))
            try await waitForCommit("/next")
            XCTAssertNotNil(webView.goBack())
            try await waitForCommit("/book.pdf")
            XCTAssertNotNil(webView.goBack())
            try await waitForCommit("/first")
            XCTAssertNotNil(webView.goForward())
            try await waitForCommit("/book.pdf")
            XCTAssertNotNil(webView.goForward())
            try await waitForCommit("/next")
            XCTAssertEqual(session.committed.map(\.path),
                           ["/first", "/book.pdf", "/next", "/book.pdf", "/first", "/book.pdf", "/next"])
            XCTAssertEqual(session.pdfDocumentIDs.count, 3)
            // Add a second history item at the identical URL, now serving
            // HTML. Revisit both items through the intervening /next page.
            session.history.servesPDF = false
            session.navigator.load(URLRequest(url: base.appendingPathComponent("book.pdf")))
            try await waitForCommit("/book.pdf")
            let htmlItem = try XCTUnwrap(webView.backForwardList.currentItem)
            XCTAssertNotNil(webView.goBack())
            try await waitForCommit("/next")
            session.history.servesPDF = true
            XCTAssertNotNil(webView.goBack())
            try await waitForCommit("/book.pdf")
            let pdfItem = try XCTUnwrap(webView.backForwardList.currentItem)
            XCTAssertFalse(pdfItem === htmlItem)
            XCTAssertNotNil(webView.goForward())
            try await waitForCommit("/next")
            session.history.servesPDF = false
            XCTAssertNotNil(webView.goForward())
            try await waitForCommit("/book.pdf")
            XCTAssertTrue(webView.backForwardList.currentItem === htmlItem)
            XCTAssertEqual(session.pdfDocumentIDs.count, 4)

            // Exercise a cache hit deterministically even on WebKit versions
            // that reload this custom scheme on every traversal.
            var documents = WebViewMainFrameDocuments()
            for (item, mime) in [(pdfItem, "application/pdf"), (htmlItem, "text/html")] {
                let navigation = NSObject()
                documents.allow(URLRequest(url: item.url), type: .other)
                documents.start(navigation)
                documents.respond(URLResponse(url: item.url, mimeType: mime,
                                              expectedContentLength: 10, textEncodingName: nil))
                _ = documents.commit(navigation, url: item.url, item: item)
            }
            for (item, expected) in [(htmlItem, "text/html"), (pdfItem, "application/pdf")] {
                let navigation = NSObject()
                documents.allow(URLRequest(url: item.url), type: .backForward)
                documents.start(navigation)
                guard case let .committed(_, _, request, _, mime, _) =
                    documents.commit(navigation, url: item.url, item: item)
                else { return XCTFail("Missing cached history commit") }
                XCTAssertEqual(request?.url, item.url)
                XCTAssertEqual(mime, expected)
            }
            session.navigator.load(URLRequest(url: base.appendingPathComponent("login.pdf")))
            try await waitForCommit("/login.pdf")
        }
    }

    func testMountedReaderChangesWebViewAndCallbackStoreTogether() async throws {
        let session = ReaderMountedSession()
        try await withMountedSession(session) { root in
            weak var previousWebView: WKWebView?
            for token in ["first", "second"] {
                let store = WKWebsiteDataStore.nonPersistent()
                let cookie = try XCTUnwrap(HTTPCookie(properties: [
                    .domain: "example.com", .path: "/", .name: "reader-session", .value: token,
                ]))
                await withCheckedContinuation { continuation in
                    store.httpCookieStore.setCookie(cookie) { continuation.resume() }
                }
                session.store = store
                try await waitForMountedCondition {
                    guard let view = self.descendantWebView(in: root) else { return false }
                    return view.configuration.websiteDataStore === store && view !== previousWebView
                }
                let webView = try XCTUnwrap(descendantWebView(in: root))
                previousWebView = webView
                session.objectWillChange.send()
                await Task.yield()
                XCTAssertTrue(descendantWebView(in: root) === webView)
                webView.loadHTMLString(
                    "<html><body id='ready'><a id='pdf' href='https://example.com/book.pdf'>PDF</a></body></html>",
                    baseURL: URL(string: "https://example.com/")
                )
                try await waitForMountedJavaScript("document.body.id === 'ready'", in: webView)
                let cookies = try await webView.evaluateJavaScript("document.cookie") as? String
                XCTAssertEqual(cookies, "reader-session=\(token)")
                let previousCount = session.callbackStores.count
                _ = try await webView.evaluateJavaScript("document.getElementById('pdf').click()")
                try await waitForMountedCondition { session.callbackStores.count > previousCount }
                XCTAssertTrue(session.callbackStores.last === store)
                XCTAssertNotEqual(webView.url?.path, "/book.pdf")
            }
            XCTAssertEqual(session.callbackStores.count, 2)
            XCTAssertFalse(session.callbackStores[0] === session.callbackStores[1])
        }
    }

    private func waitForMountedCondition(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForMountedJavaScript(_ script: String, in webView: WKWebView) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while (try? await webView.evaluateJavaScript(script)) as? Bool != true {
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func descendantWebView(in view: ReaderMountedPlatformView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for child in view.subviews {
            if let webView = descendantWebView(in: child) { return webView }
        }
        return nil
    }

    func testBlockedPDFCannotReachNativeNavigationHandlers() throws {
        for host in ["www.google-analytics.com", "SUB.OMAZE.COM"] {
            let pdf = try XCTUnwrap(URL(string: "https://\(host)/document.pdf"))
            XCTAssertFalse(ReaderNavigationInterception.allowsHandler(for: pdf))
            XCTAssertFalse(ReaderNavigationInterception.allowsRemoteRedirect(to: pdf))
        }
        for destination in ["file:///tmp/local.pdf", "ebook://ebook/load/local.pdf", "/missing-host"] {
            let url = try XCTUnwrap(URL(string: destination))
            XCTAssertFalse(ReaderNavigationInterception.allowsRemoteRedirect(to: url))
        }
        let allowed = try XCTUnwrap(URL(string: "https://example.org/www.google-analytics.com/document.pdf"))
        XCTAssertTrue(ReaderNavigationInterception.allowsHandler(for: allowed))
        XCTAssertTrue(ReaderNavigationInterception.allowsRemoteRedirect(to: allowed))
    }

    func testEbookLoadingBelongsToOneDocumentAcrossChapterChangesAndRetries() {
        let model = ReaderViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
        model.state.pageURL = URL(string: "ebook://ebook/load/first.epub")!
        model.setEbookViewerIsLoading(true)
        model.setEbookViewerLoadedProbeSummary("open")
        XCTAssertTrue(model.ebookViewerIsLoading)
        XCTAssertFalse(model.ebookViewerHasClearedLoading)

        model.setEbookViewerIsLoading(false)
        XCTAssertFalse(model.ebookViewerIsLoading)
        XCTAssertTrue(model.ebookViewerHasClearedLoading)
        model.setEbookViewerIsLoading(true)
        XCTAssertTrue(model.ebookViewerIsLoading)
        XCTAssertTrue(model.ebookViewerHasClearedLoading)

        model.state.pageURL = URL(string: "ebook://ebook/load/second.epub")!
        XCTAssertNil(model.ebookViewerLoadedProbeSummary)
        XCTAssertFalse(model.ebookViewerIsLoading)
        XCTAssertFalse(model.ebookViewerHasClearedLoading)

        model.setEbookViewerIsLoading(false)
        XCTAssertTrue(model.ebookViewerHasClearedLoading, "Failure before a viewer start must release the cover")
        model.setEbookViewerLoadedProbeSummary(nil)
        XCTAssertFalse(model.ebookViewerHasClearedLoading)
        model.setEbookViewerIsLoading(true)
        model.clearEbookNativeOverlayState(source: "contentURLChanged")
        XCTAssertFalse(model.ebookViewerIsLoading)
        XCTAssertFalse(model.ebookViewerHasClearedLoading)
    }

    func testEbookPageUndoBelongsToTheCurrentDocumentAndAvailableReadPage() {
        let model = ReaderViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
        model.setEbookNativeMarkReadState(
            available: true, isRead: true, canUnmark: true, isBusy: false, reason: "page"
        )
        XCTAssertTrue(model.ebookNativeMarkReadCanUnmark)
        model.setEbookNativeMarkReadState(
            available: false, isRead: true, canUnmark: true, isBusy: false, reason: "invalidation:renderer.relocate"
        )
        XCTAssertFalse(model.ebookNativeMarkReadCanUnmark)
        XCTAssertTrue(model.ebookNativeMarkReadHasBeenAvailable)
        model.setEbookNativeMarkReadState(
            available: false, isRead: false, isBusy: false, reason: "sync-empty:invalidation:renderer.relocate"
        )
        XCTAssertFalse(model.ebookNativeMarkReadHasBeenAvailable)
        model.setEbookNativeMarkReadState(
            available: true, isRead: true, canUnmark: true, isBusy: true,
            reason: "page", requestAction: "unmark", requestOutcome: "pending", receiptSequence: 8
        )
        XCTAssertFalse(model.setEbookNativeMarkReadState(
            available: true, isRead: true, isBusy: false, reason: "late",
            requestAction: "mark", requestOutcome: "committed", receiptSequence: 7
        ))
        XCTAssertEqual(model.ebookNativeMarkReadRequestAction, "unmark")
        XCTAssertEqual(model.ebookNativeMarkReadRequestOutcome, "pending")
        model.state.pageURL = URL(string: "ebook://ebook/load/successor.epub")!
        XCTAssertFalse(model.ebookNativeMarkReadAvailable)
        XCTAssertFalse(model.ebookNativeMarkReadCanUnmark)
        XCTAssertFalse(model.ebookNativeMarkReadHasBeenAvailable)
        XCTAssertFalse(model.ebookNativeMarkReadIsBusy)
        XCTAssertEqual(model.ebookNativeMarkReadRequestAction, "none")
        XCTAssertEqual(model.ebookNativeMarkReadRequestOutcome, "none")
    }

    func testTrackingSizeCacheRejectsUntrustedFramesStaleBindingsAndNonFiniteMeasurements() async throws {
        let mainReady = expectation(description: "Trusted book main frame")
        let childReady = expectation(description: "Trusted book subframe")
        let untrustedReady = expectation(description: "Untrusted main frame")
        var main: WKFrameInfo?
        var child: WKFrameInfo?
        var untrusted: WKFrameInfo?
        let trustedProbe = TrackingCacheFrameProbe()
        trustedProbe.capture = { frame in
            if frame.isMainFrame, main == nil {
                main = frame
                mainReady.fulfill()
            } else if !frame.isMainFrame, child == nil {
                child = frame
                childReady.fulfill()
            }
        }
        let untrustedProbe = TrackingCacheFrameProbe()
        untrustedProbe.capture = { frame in
            guard frame.isMainFrame, untrusted == nil else { return }
            untrusted = frame
            untrustedReady.fulfill()
        }
        func loadFixture(scheme: String, probe: TrackingCacheFrameProbe) -> WKWebView {
            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = .nonPersistent()
            configuration.setURLSchemeHandler(probe, forURLScheme: scheme)
            configuration.userContentController.add(probe, name: "capture")
            let view = WKWebView(frame: .zero, configuration: configuration)
            view.load(URLRequest(url: URL(string: "\(scheme)://fixture/book")!))
            return view
        }
        let trustedView = loadFixture(scheme: "ebook", probe: trustedProbe)
        let untrustedView = loadFixture(scheme: "cache-fixture", probe: untrustedProbe)
        defer {
            for view in [trustedView, untrustedView] {
                view.stopLoading()
                view.configuration.userContentController.removeScriptMessageHandler(forName: "capture")
            }
        }
        await fulfillment(of: [mainReady, childReady, untrustedReady], timeout: 10)
        let trustedFrame = try XCTUnwrap(main)
        let childFrame = try XCTUnwrap(child)
        let untrustedFrame = try XCTUnwrap(untrusted)

        let fixture = makeReaderWebViewHandlerFixture()
        let caller = fixture.handler.scriptCaller
        let handlers = ReaderMessageHandlers(
            forceReaderModeWhenAvailable: false, scriptCaller: caller,
            readerViewModel: fixture.handler.readerViewModel, readerModeViewModel: fixture.readerModeViewModel,
            readerContent: fixture.readerContent, navigator: fixture.handler.navigator,
            hideNavigationDueToScroll: .constant(false), showOriginalWillBeginHandler: nil,
            navigationVisibilityWillChangeHandler: nil, colorScheme: .light
        )
        defer { withExtendedLifetime(handlers) {} }
        let receive = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["trackingSizeCache"])
        func installBinding() {
            caller.installBinding(
                ownedBy: UUID(),
                asyncCaller: { js, arguments, frame, _ in
                    trustedProbe.replyCount += 1
                    let result = try await trustedView.callAsyncJavaScript(
                        "return " + js, arguments: arguments ?? [:], in: frame, contentWorld: .page
                    )
                    return .init(result)
                },
                unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
            )
        }
        installBinding()
        let stale = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        installBinding()
        let current = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        XCTAssertNotEqual(stale, current)

        let key = "book:test-\(UUID().uuidString)|href:chapter.xhtml"
        func deliver(_ body: [String: Any], frame: WKFrameInfo, binding: WebViewScriptCaller.JavaScriptBindingToken?) async {
            var body = body
            body["key"] = key
            await receive(WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "trackingSizeCache", body: body, javaScriptBindingToken: binding
            ))
        }
        let rejected: [(WKFrameInfo, WebViewScriptCaller.JavaScriptBindingToken?)] = [
            (untrustedFrame, current), (childFrame, current), (trustedFrame, nil), (trustedFrame, stale),
        ]
        for (frame, binding) in rejected {
            await deliver([
                "command": "set", "entries": [["id": "rejected", "inlineSize": 100.0, "blockSize": 20.0]],
            ], frame: frame, binding: binding)
            await deliver(["command": "get", "requestId": "rejected"], frame: frame, binding: binding)
        }
        XCTAssertEqual(trustedProbe.replyCount, 0)
        await deliver(["command": "get", "requestId": "empty"], frame: trustedFrame, binding: current)
        let empty = try await trustedView.evaluateJavaScript("replies.empty === null") as? Bool
        XCTAssertEqual(empty, true)

        await deliver([
            "command": "set",
            "entries": [
                ["id": "nan-inline", "inlineSize": Double.nan, "blockSize": 10.0],
                ["id": "inf-block", "inlineSize": 10.0, "blockSize": Double.infinity],
                ["id": "inf-start", "inlineSize": 10.0, "blockSize": 20.0, "blockStart": -Double.infinity],
                ["id": "valid", "inlineSize": 320.0, "blockSize": 48.0, "blockStart": 12.0],
            ],
        ], frame: trustedFrame, binding: current)
        await deliver(["command": "get", "requestId": "valid"], frame: trustedFrame, binding: current)
        let values = try await trustedView.evaluateJavaScript("""
            replies.valid.map(({ id, inlineSize, blockSize, blockStart }) =>
                [id, inlineSize, blockSize, blockStart].join(':'))
            """) as? [String]
        XCTAssertEqual(values, ["valid:320:48:12"])
        XCTAssertEqual(trustedProbe.replyCount, 2)
    }

    func testGeneratedReadableDocumentFontSettlementPublishesNativeReadiness() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let mode = fixture.readerModeViewModel
        let reader = fixture.readerContent
        let navigator = fixture.handler.navigator
        let url = URL(string: "internal://local/snippet?key=generated-font-readiness")!
        let (realm, row) = try cachedHistoryRecord(url: url)
        let readableHTML = "<html><body><div id='reader-content'><p>Readable fallback source 日本語.</p></div></body></html>"
        try realm.write {
            row.title = "Readable fallback"
            row.html = readableHTML
            row.rssContainsFullContent = true
            row.isReaderModeByDefault = true
            row.isReaderModeAvailable = false
            row.isReaderModeOfferHidden = false
        }
        reader.pageURL = url
        reader.content = row
        reader.isRenderingReaderHTML = true
        mode.navigator = navigator
        mode.readerLocalHTMLLoader = { _ in readableHTML }
        mode.readerPublicationDateLoader = { _ in nil }
        var generatedHTML: Data?
        mode.processHTMLBytes = { bytes, _ in
            await MainActor.run { generatedHTML = Data(bytes) }
            return bytes
        }
        defer {
            mode.readerLocalHTMLLoader = nil
            mode.readerPublicationDateLoader = nil
            mode.processHTMLBytes = nil
            withExtendedLifetime(realm) {}
        }

        mode.showReaderView(readerContent: reader, scriptCaller: fixture.handler.scriptCaller)
        await mode.waitForReaderModeRender(for: url)
        let html = try XCTUnwrap(generatedHTML, "The actual renderer must dispatch readable source")
        let parsed = try SwiftSoup.parse(String(decoding: html, as: UTF8.self))
        XCTAssertEqual(try parsed.getElementById("reader-content")?.text(), "Readable fallback source 日本語.")
        XCTAssertTrue(try parsed.select("[data-mnb-native-sidecar-content-fingerprint]").isEmpty)
        XCTAssertEqual(try parsed.select("html").first()?.attr("data-mnb-reader-render-ready"), "1")
        XCTAssertEqual(try parsed.select("html").first()?.attr("data-mnb-font-pending"), "1")
        XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)

        var state = WebViewState.empty
        state.pageURL = url
        fixture.handler.readerViewModel.state = state
        let loaded = expectation(description: "generated reader document loads")
        let pending = expectation(description: "generated reader remains font pending")
        let ready = expectation(description: "actual doc-state receiver accepts current readiness")
        let messageHandlers = ReaderMessageHandlers(
            forceReaderModeWhenAvailable: false,
            scriptCaller: fixture.handler.scriptCaller,
            readerViewModel: fixture.handler.readerViewModel,
            readerModeViewModel: mode,
            readerContent: reader,
            navigator: navigator,
            hideNavigationDueToScroll: .constant(false),
            showOriginalWillBeginHandler: nil,
            navigationVisibilityWillChangeHandler: nil,
            colorScheme: .light
        )
        // The production receiver captures its owner weakly; retain that owner
        // until all actual WebKit messages have finished delivery.
        defer { withExtendedLifetime(messageHandlers) {} }
        let receive = try XCTUnwrap(messageHandlers.webViewMessageHandlers.handlers["readerDocState"])
        let nativeFixture = ReaderGeneratedReadinessFixture(
            loaded: loaded, pending: pending, ready: ready,
            receive: receive,
            currentBinding: { fixture.handler.scriptCaller.currentJavaScriptBindingToken },
            nativeIsReady: { fixture.handler.readerViewModel.state.hasReaderRenderReady }
        )
        let controller = WKUserContentController()
        controller.add(nativeFixture, name: "readerDocState")
        var script = ReaderDocStateUserScript().userScript
        controller.addUserScript(script.webKitUserScript)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(nativeFixture, forURLScheme: "internal")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 932), configuration: configuration)
        webView.navigationDelegate = nativeFixture
#if os(iOS)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive },
            "This native WebKit control requires the app-hosted test plan")
        weak var previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        host.view.frame = webView.frame
        host.view.addSubview(webView)
        window.rootViewController = host
        window.frame = webView.frame
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
#endif
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            controller.removeScriptMessageHandler(forName: "readerDocState")
            nativeFixture.stop()
#if os(iOS)
            webView.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
#endif
        }
        webView.load(html, mimeType: "text/html", characterEncodingName: "UTF-8", baseURL: url)
        await fulfillment(of: [loaded, pending], timeout: 10)
        await nativeFixture.drainMessages()
        XCTAssertFalse(fixture.handler.readerViewModel.state.hasReaderRenderReady)
        XCTAssertTrue(mode.isReaderModeLoadPending(for: url))
        let bindingOwner = UUID()
        fixture.handler.scriptCaller.installBinding(
            ownedBy: bindingOwner,
            asyncCaller: { source, arguments, frame, world in
                let result = try await webView.callAsyncJavaScript(
                    source,
                    arguments: arguments?.mapValues { $0 as Any } ?? [:],
                    in: frame,
                    contentWorld: world ?? .page
                )
                return .init(result)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        defer { _ = fixture.handler.scriptCaller.clearBinding(ownedBy: bindingOwner) }
        // Run the real injector. Its asynchronous font completion clears the
        // gate; the production mutation observer and receiver settle native state.
        await mode.injectSharedFontIfNeeded(
            scriptCaller: fixture.handler.scriptCaller, pageURL: url
        )
        await fulfillment(of: [ready], timeout: 5)
        await nativeFixture.drainMessages()
        XCTAssertTrue(fixture.handler.readerViewModel.state.hasReaderRenderReady)
        XCTAssertFalse(mode.isReaderModeLoadPending(for: url))
        XCTAssertFalse(mode.isReaderModeLoading)
        XCTAssertFalse(reader.isRenderingReaderHTML)
        let injectionMode = try await webView.evaluateJavaScript("globalThis.manabiReaderFontInjectionMode")
        XCTAssertEqual(injectionMode as? String, "local-scheme")
        let pendingAttribute = try await webView.evaluateJavaScript("document.documentElement.hasAttribute('data-mnb-font-pending')")
        XCTAssertEqual(pendingAttribute as? Bool, false)
        withExtendedLifetime((fixture, nativeFixture, webView)) {}
    }

    func testSavedHTTPSReaderWaitsForSelectedFontBeforeRevealing() async throws {
        try await exerciseSavedHTTPSReaderFirstPaint(.selectedFont)
    }

    func testSavedHTTPSReaderRevealsAtDeadlineAndStaysVisibleWhenFontArrives() async throws {
        try await exerciseSavedHTTPSReaderFirstPaint(.stalledProvider)
    }

    func testSavedHTTPSReaderDeadlineSettlesRetiredRootWithoutChangingSuccessor() async throws {
        try await exerciseSavedHTTPSReaderFirstPaint(.retiredRoot)
    }

    func testSavedHTTPSReaderNavigationFinishWaitsForDeadlineWhenFontProviderReturnsNoCSS() async throws {
        try await exerciseSavedHTTPSReaderFirstPaint(.missingStylesheet)
    }

    private enum SavedHTTPSReaderFirstPaintCase: Equatable {
        case selectedFont, stalledProvider, retiredRoot, missingStylesheet
    }

    private func exerciseSavedHTTPSReaderFirstPaint(_ testCase: SavedHTTPSReaderFirstPaintCase) async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let handler = fixture.handler
        let mode = fixture.readerModeViewModel
        let reader = fixture.readerContent
        let url = try XCTUnwrap(URL(string: "https://example.invalid/saved-reader-font"))
        let html = """
            <html style="--mnb-content-font: system-ui"><body style="--mnb-content-font: system-ui">
            <div id="reader-content"><p style="font-family: var(--mnb-content-font)">日本語の文章。</p></div>
            </body></html>
            """
        let (realm, row) = try cachedHistoryRecord(url: url)
        try realm.write {
            row.title = "Saved Reader font"
            row.html = html
            row.isReaderModeByDefault = true
            row.rssContainsFullContent = true
        }
        reader.pageURL = url
        reader.content = row
        reader.isRenderingReaderHTML = true
        mode.navigator = handler.navigator
        mode.readabilityContent = html
        mode.readerPublicationDateLoader = { _ in nil }
        mode.sharedReaderFontAsset = SharedReaderFontAsset(
            systemFontNames: ["YuKyokasho": "YuKyo-Medium", "YuKyokasho Yoko": "YuKyo_Yoko-Medium"],
            horizontalFamilyName: "YuKyokasho",
            verticalFamilyName: "YuKyokasho Yoko",
            enablesRuntimeResourceDelivery: true
        )
        let css = Data("@font-face { font-family: 'YuKyokasho'; src: local('YuKyo-Medium'); }".utf8)
            .base64EncodedString()
        let providerGate = ReaderCallbackGate()
        let providerStarted = testCase == .missingStylesheet
            ? XCTestExpectation(description: "Optional provider returns no stylesheet")
            : expectation(description: "Shared font provider entered")
        mode.sharedFontCSSBase64Provider = {
            if testCase == .missingStylesheet { return nil }
            providerStarted.fulfill()
            if testCase == .stalledProvider { await providerGate.wait() }
            return css
        }
        var generatedHTML: Data?
        mode.processHTMLBytes = { bytes, _ in
            await MainActor.run { generatedHTML = Data(bytes) }
            return bytes
        }
        defer {
            mode.readerPublicationDateLoader = nil
            mode.processHTMLBytes = nil
            mode.sharedFontCSSBase64Provider = nil
            withExtendedLifetime(realm) {}
        }
        mode.showReaderView(readerContent: reader, scriptCaller: handler.scriptCaller)
        await mode.waitForReaderModeRender(for: url)
        let generated = try XCTUnwrap(generatedHTML)
        XCTAssertEqual(handler.navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)

        var state = WebViewState.empty
        state.pageURL = url
        handler.readerViewModel.state = state
        let loaded = expectation(description: "Generated HTTPS Reader loaded")
        let pending = expectation(description: "Native Reader receives font-pending state")
        let ready = testCase == .retiredRoot
            ? XCTestExpectation(description: "Retired document does not settle the Reader")
            : expectation(description: "Native Reader receives ready state")
        let messageHandlers = ReaderMessageHandlers(
            forceReaderModeWhenAvailable: false,
            scriptCaller: handler.scriptCaller,
            readerViewModel: handler.readerViewModel,
            readerModeViewModel: mode,
            readerContent: reader,
            navigator: handler.navigator,
            hideNavigationDueToScroll: .constant(false),
            showOriginalWillBeginHandler: nil,
            navigationVisibilityWillChangeHandler: nil,
            colorScheme: .light
        )
        defer { withExtendedLifetime(messageHandlers) {} }
        let receive = try XCTUnwrap(messageHandlers.webViewMessageHandlers.handlers["readerDocState"])
        let nativeFixture = ReaderGeneratedReadinessFixture(
            loaded: loaded, pending: pending, ready: ready,
            receive: receive,
            currentBinding: { handler.scriptCaller.currentJavaScriptBindingToken },
            nativeIsReady: { handler.readerViewModel.state.hasReaderRenderReady }
        )
        let controller = WKUserContentController()
        controller.add(nativeFixture, name: "readerDocState")
        controller.addUserScript(WKUserScript(source: """
            document.fonts.load = async (descriptor, text) => {
                window.firstPaintFontProbe = {
                    descriptor,
                    text,
                    stylesheetLoaded: !!document.getElementById('mnb-custom-fonts-inline')?.sheet,
                    opacity: getComputedStyle(document.body).opacity,
                    fontStack: getComputedStyle(document.querySelector('#reader-content p')).fontFamily
                }
                return [{ status: 'loaded' }]
            }
            """, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if testCase == .retiredRoot {
            controller.addUserScript(WKUserScript(source: """
                (() => {
                    const link = document.createElement('link')
                    link.id = 'mnb-custom-fonts-inline'
                    link.rel = 'stylesheet'
                    ;(document.head || document.documentElement).appendChild(link)
                    const add = link.addEventListener.bind(link)
                    const remove = link.removeEventListener.bind(link)
                    window.oldFontLinkListeners = new Map()
                    link.addEventListener = (type, listener, options) => {
                        window.oldFontLinkListeners.set(type, listener)
                        add(type, listener, options)
                    }
                    link.removeEventListener = (type, listener, options) => {
                        if (window.oldFontLinkListeners.get(type) === listener) window.oldFontLinkListeners.delete(type)
                        remove(type, listener, options)
                    }
                })()
                """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        var script = ReaderDocStateUserScript().userScript
        controller.addUserScript(script.webKitUserScript)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 932), configuration: configuration)
        webView.navigationDelegate = nativeFixture
        let owner = UUID()
#if os(iOS)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        weak var previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        host.view.frame = webView.frame
        host.view.addSubview(webView)
        window.rootViewController = host
        window.frame = webView.frame
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()
#endif
        defer {
            _ = handler.scriptCaller.clearBinding(ownedBy: owner)
            webView.stopLoading()
            webView.navigationDelegate = nil
            controller.removeScriptMessageHandler(forName: "readerDocState")
            nativeFixture.stop()
#if os(iOS)
            webView.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
#endif
        }
        webView.load(generated, mimeType: "text/html", characterEncodingName: "UTF-8", baseURL: url)
        await fulfillment(of: [loaded, pending], timeout: 10)
        let initialOpacity = try await evaluateJavaScriptWithWebKitRetry(
            in: webView, script: "getComputedStyle(document.body).opacity"
        )
        XCTAssertEqual(initialOpacity as? String, "0")
        XCTAssertFalse(handler.readerViewModel.state.hasReaderRenderReady)
        handler.scriptCaller.installBinding(
            ownedBy: owner,
            asyncCaller: { source, arguments, frame, world in
                let result = try await webView.callAsyncJavaScript(
                    source, arguments: arguments?.mapValues { $0 as Any } ?? [:],
                    in: frame, contentWorld: world ?? .page
                )
                return .init(result)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        if testCase == .missingStylesheet {
            XCTAssertTrue(mode.expectsSyntheticReaderLoaderCommit(for: url))
            try await mode.onNavigationCommitted(
                readerContent: reader, newState: state,
                scriptCaller: handler.scriptCaller, navigator: handler.navigator
            )
            XCTAssertFalse(mode.expectsSyntheticReaderLoaderCommit(for: url))
            await mode.onNavigationFinished(newState: state, scriptCaller: handler.scriptCaller)
            XCTAssertTrue(mode.isReaderModeLoadPending(for: url))
            XCTAssertTrue(mode.isReaderModeLoading)
            XCTAssertTrue(reader.isRenderingReaderHTML)

            await fulfillment(of: [ready], timeout: 5)
            await nativeFixture.drainMessages()
            XCTAssertTrue(handler.readerViewModel.state.hasReaderRenderReady)
            XCTAssertFalse(mode.isReaderModeLoadPending(for: url))
            XCTAssertFalse(mode.isReaderModeLoading)
            XCTAssertFalse(reader.isRenderingReaderHTML)
            return
        }
        let injection = Task { @MainActor in
            await mode.injectSharedFontIfNeeded(scriptCaller: handler.scriptCaller, pageURL: url)
        }
        if testCase == .retiredRoot {
            await fulfillment(of: [providerStarted], timeout: 5)
            await injection.value
            let result = try await webView.callAsyncJavaScript("""
                const oldRoot = document.documentElement
                const waitInstalled = window.oldFontLinkListeners.has('load')
                    && window.oldFontLinkListeners.has('error')
                const successor = document.createElement('html')
                successor.dataset.mnbFontFirstPaint = 'pending'
                successor.dataset.mnbFontPending = '1'
                successor.dataset.mnbFontReady = '0'
                const notified = new Promise(resolve => {
                    const timeout = setTimeout(() => resolve(false), 2500)
                    oldRoot.addEventListener('manabi-reader-font-first-paint-settled', () => {
                        clearTimeout(timeout)
                        resolve(true)
                    }, { once: true })
                })
                document.replaceChild(successor, oldRoot)
                const oldRootNotified = await notified
                await new Promise(resolve => setTimeout(resolve, 0))
                return {
                    waitInstalled,
                    oldRootNotified,
                    listenersRemoved: window.oldFontLinkListeners.size === 0,
                    oldFlagsIntact: oldRoot.dataset.mnbFontFirstPaint === 'pending'
                        && oldRoot.dataset.mnbFontPending === '1' && oldRoot.dataset.mnbFontReady === '0',
                    successorFlagsIntact: successor.dataset.mnbFontFirstPaint === 'pending'
                        && successor.dataset.mnbFontPending === '1' && successor.dataset.mnbFontReady === '0'
                }
                """, arguments: [:], in: nil, contentWorld: .page)
            let finalState = try XCTUnwrap(result as? [String: Bool])
            XCTAssertEqual(finalState, [
                "waitInstalled": true, "oldRootNotified": true, "listenersRemoved": true,
                "oldFlagsIntact": true, "successorFlagsIntact": true,
            ])
            return
        }
        await fulfillment(of: [providerStarted, ready], timeout: 5)
        await providerGate.release()
        await injection.value
        await nativeFixture.drainMessages()

        if testCase == .selectedFont {
            let result = try await webView.evaluateJavaScript("window.firstPaintFontProbe")
            let probe = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(probe["descriptor"] as? String, "1em 'YuKyokasho'")
            XCTAssertEqual(probe["text"] as? String, "日本語")
            XCTAssertEqual(probe["stylesheetLoaded"] as? Bool, true)
            XCTAssertEqual(probe["opacity"] as? String, "0")
            XCTAssertTrue((probe["fontStack"] as? String)?.contains("YuKyokasho") == true)
        }
        XCTAssertTrue(handler.readerViewModel.state.hasReaderRenderReady)
        XCTAssertFalse(mode.isReaderModeLoadPending(for: url))
        XCTAssertFalse(reader.isRenderingReaderHTML)
        mode.sharedFontCSSBase64 = css
        await mode.injectSharedFontIfNeeded(scriptCaller: handler.scriptCaller, pageURL: url)
        let result = try await webView.evaluateJavaScript("""
            ({
                visible: Number(getComputedStyle(document.body).opacity) > 0,
                pending: document.documentElement.hasAttribute('data-mnb-font-pending'),
                installed: !!document.getElementById('mnb-custom-fonts-inline')
            })
            """)
        let finalState = try XCTUnwrap(result as? [String: Bool])
        XCTAssertEqual(finalState, ["visible": true, "pending": false, "installed": true])
    }

    private func evaluateJavaScriptWithWebKitRetry(
        in webView: WKWebView, script: String, maxAttempts: Int = 3
    ) async throws -> Any? {
        var lastError: Error?
        for attempt in 0..<maxAttempts {
            do {
                return try await webView.evaluateJavaScript(script)
            } catch {
                lastError = error
                let description = String(describing: error)
                let localized = (error as NSError).localizedDescription
                guard (description.contains("InvalidTransition") || localized.contains("InvalidTransition")),
                      attempt + 1 < maxAttempts else {
                    throw error
                }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        throw lastError ?? NSError(domain: "ReaderWebKitRetry", code: 1)
    }

    private func cachedHistoryRecord(url: URL) throws -> (Realm, HistoryRecord) {
        var configuration = Realm.Configuration(
            inMemoryIdentifier: UUID().uuidString, objectTypes: [HistoryRecord.self]
        )
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let realm = try Realm(configuration: configuration, queue: nil)
        let record = HistoryRecord()
        record.compoundKey = UUID().uuidString
        record.url = url
        try realm.write { realm.add(record) }
        return (realm, record)
    }

    func testRecordedRestoreOpensOnlyForItsAcceptedRequestWithoutAutoplay() async throws {
        for action in ["restore", "cancel", "replace"] {
            let navigator = WebViewNavigator()
            let media = ReaderMediaPlayerViewModel()
            let url = URL(string: "https://example.invalid/recorded-restore")!
            let record = HistoryRecord()
            record.url = url
            record.updateCompoundKey()
            record.autoOpenMediaPlayer = false
            record.voiceAudioURLs.append(URL(string: "https://example.invalid/media.mp3")!)
            var state = WebViewState.empty
            state.pageURL = url
            let attempt = UUID()
            navigator.load(URLRequest(url: url))
            media.requestRecordedAudioRestore(
                attempt: attempt, url: url, request: try XCTUnwrap(navigator.latestRequestReceipt)
            )
            if action == "cancel" { media.cancelRecordedAudioRestore(attempt: attempt) }
            if action == "replace" { navigator.load(URLRequest(url: url)) }
            media.beginCommittedPlaybackLoad(at: url, navigator: navigator)
            try await media.onNavigationCommitted(content: record, newState: state)
            XCTAssertEqual(media.isMediaPlayerPresented, action == "restore", action)
            XCTAssertNil(media.autoplayRequestToken)
            XCTAssertFalse(media.isPlaying)
            media.closePlaybackPresentation()
            try await media.onNavigationCommitted(content: record, newState: state, startsNewDocument: false)
            XCTAssertFalse(media.isMediaPlayerPresented)
            media.beginCommittedPlaybackLoad(at: url, navigator: navigator)
            try await media.onNavigationCommitted(content: record, newState: state)
            XCTAssertFalse(media.isMediaPlayerPresented)
        }
    }

    func testDelayedRestoreAudioRequiresUninterruptedDocumentAndSelection() async throws {
        for action in ["continue", "dismiss", "select", "replace"] {
            let navigator = WebViewNavigator()
            let media = ReaderMediaPlayerViewModel()
            let url = try XCTUnwrap(URL(string: "https://example.invalid/delayed"))
            let record = HistoryRecord()
            record.url = url
            record.updateCompoundKey()
            record.autoOpenMediaPlayer = false
            var state = WebViewState.empty
            state.pageURL = url
            var allowsPresentation = true
            navigator.load(URLRequest(url: url))
            media.requestRecordedAudioRestore(
                attempt: UUID(), url: url, request: try XCTUnwrap(navigator.latestRequestReceipt),
                allowsPresentation: { allowsPresentation }
            )
            media.beginCommittedPlaybackLoad(at: url, navigator: navigator)
            try await media.onNavigationCommitted(content: record, newState: state)
            XCTAssertFalse(media.isMediaPlayerPresented)
            record.voiceAudioURL = URL(string: "https://example.invalid/late.OGG?download=1")!
            try await media.onNavigationCommitted(content: record, newState: state, startsNewDocument: false)
            XCTAssertTrue(media.audioURLs.isEmpty)
            XCTAssertFalse(media.isMediaPlayerPresented)
            if action == "dismiss" { media.closePlaybackPresentation() }
            if action == "select" { allowsPresentation = false }
            if action == "replace" { media.beginCommittedPlaybackLoad(at: url, navigator: navigator) }

            let fallbackURL = try XCTUnwrap(URL(string: "https://example.invalid/late.mp3"))
            record.voiceAudioURLs.append(fallbackURL)
            try await media.onNavigationCommitted(content: record, newState: state, startsNewDocument: false)
            XCTAssertEqual(media.audioURLs, [fallbackURL])
            XCTAssertEqual(media.isMediaPlayerPresented, action == "continue", action)
            XCTAssertFalse(media.shouldShowMinimizedPlaybackControls)
            XCTAssertNil(media.autoplayRequestToken)
            XCTAssertFalse(media.isPlaying)
        }
    }

    func testStaleCommittedLoaderReceiptPreservesSameURLRetry() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let source = try XCTUnwrap(URL(string: "reader-file://file/load/local/retry.html"))
        let record = HistoryRecord()
        record.url = source
        record.title = "Retry"
        record.html = "<html><body>Retry</body></html>"
        record.updateCompoundKey()
        fixture.readerContent.preloadResolvedContent(record, for: source)
        try await fixture.readerContent.load(url: source)
        let selectionID = fixture.readerContent.currentSelectionID
        fixture.handler.navigator.load(URLRequest(url: source))
        let retryIdentity = try XCTUnwrap(fixture.handler.navigator.issuedNavigationIdentity)
        let retryIntent = fixture.handler.navigator.navigationIntent
        var stale = WebViewState.empty
        var loaderComponents = URLComponents()
        loaderComponents.scheme = "internal"
        loaderComponents.host = "local"
        loaderComponents.path = "/load/reader"
        loaderComponents.queryItems = [URLQueryItem(name: "reader-url", value: source.absoluteString)]
        stale.pageURL = try XCTUnwrap(loaderComponents.url)
        stale.committedNavigationProgressID = UUID()

        fixture.handler.onNavigationCommitted(state: stale)

        XCTAssertEqual(fixture.handler.navigator.issuedNavigationIdentity, retryIdentity)
        XCTAssertTrue(fixture.handler.navigator.isCurrent(retryIntent))
        XCTAssertEqual(fixture.readerContent.currentSelectionID, selectionID)
        XCTAssertNil(fixture.taskManager.onNavigationCommittedTask)
    }

    func testSavedArticleTitleRepairUsesOnlySourceHeadingEvidence() throws {
        let suffix = String(repeating: "長", count: 40)
        let html = """
            <html><head><title>Publisher site title</title></head><body>
            <h1>Section elsewhere on publisher site</h1>
            <h1 id="reader-title">ノーベル<ruby>化学賞<rp>(</rp><rt>かがくしょう</rt><rp>)</rp></ruby>\(suffix)</h1>
            <article>Article text.</article>
            </body></html>
            """
        let evidence = try XCTUnwrap(readerArticleTitleEvidence(from: html))
        let legacy = String(("ノーベル化学賞(かがくしょう)" + suffix).prefix(36)) + "…"
        let recovered = String(("ノーベル化学賞" + suffix).prefix(36)) + "…"

        XCTAssertEqual(evidence.heading, recovered)
        XCTAssertEqual(evidence.legacyFlattenedTitle, legacy)
        XCTAssertEqual(evidence.replacement(for: " \n\t"), recovered)
        XCTAssertEqual(evidence.replacement(for: legacy), recovered)
        XCTAssertNil(evidence.replacement(for: recovered))
        XCTAssertNil(evidence.replacement(for: "ノーベル化学賞かがくしょう"))
        XCTAssertNil(evidence.replacement(for: "Publisher site title"))
        XCTAssertNil(evidence.replacement(for: "自分で編集した題名"))

        let plain = try XCTUnwrap(readerArticleTitleEvidence(from: "<h1>化学賞が決まった</h1>"))
        XCTAssertEqual(plain.replacement(for: ""), "化学賞が決まった")
        XCTAssertNil(plain.replacement(for: "化学賞かがくしょうが決まった"))
        let fallbackParenthesis = try XCTUnwrap(readerArticleTitleEvidence(
            from: "<h1><ruby>化学賞<rp>(</rp><rp>)</rp></ruby>が決まった</h1>"
        ))
        XCTAssertEqual(fallbackParenthesis.replacement(for: ""), "化学賞が決まった")
        XCTAssertNil(fallbackParenthesis.replacement(for: "化学賞()が決まった"))
        XCTAssertNil(readerArticleTitleEvidence(
            from: "<head><title>Only publisher metadata</title></head><body><article>Article text.</article></body>"
        ))
    }

    func testSavedArticleTitleRepairStartsAfterReaderDocumentDispatch() async throws {
        try await assertSavedArticleTitleRepairAfterDispatch(invalidateOrigin: false)
    }

    func testSavedArticleTitlePropagationRejectsSourceInvalidatedAtDispatch() async throws {
        try await assertSavedArticleTitleRepairAfterDispatch(invalidateOrigin: true)
    }

    func testSavedArticleTitleRepairUsesExtractedHeadingForFreshLocalHTML() async throws {
        let publisherHTML = """
            <html><head><title>Publisher site title</title></head><body>
            <header><h1>Publisher Home</h1></header>
            <article><p>日本語の本文。</p></article>
            </body></html>
            """
        try await assertSavedArticleTitleRepairAfterDispatch(invalidateOrigin: false, freshLocalHTML: publisherHTML)
    }

    private func assertSavedArticleTitleRepairAfterDispatch(
        invalidateOrigin: Bool,
        freshLocalHTML: String? = nil
    ) async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let mode = fixture.readerModeViewModel
        let reader = fixture.readerContent
        let navigator = fixture.handler.navigator
        let url = URL(string: "https://example.com/article/\(UUID().uuidString)")!
        let originalTitle = freshLocalHTML == nil ? "化学賞かがくしょうが決まった" : ""
        let expectedTitle = "化学賞が決まった"
        let sourceHTML = """
            <html><head><title>Publisher site title</title></head><body class="readability-mode">
            <div id="reader-header"><h1 id="reader-title"><ruby>化学賞<rt>かがくしょう</rt></ruby>が決まった</h1></div>
            <div id="reader-content"><p>Readable fallback source 日本語.</p></div>
            </body></html>
            """
        let configuration: Realm.Configuration = {
            var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
            configuration.objectTypes = [HistoryRecord.self, Bookmark.self, ContentFile.self, FeedEntry.self]
            configureLakeOfFireMutationTrackingForTesting(&configuration)
            return configuration
        }()
        let realm = try Realm(configuration: configuration, queue: nil)
        let row = HistoryRecord()
        row.url = url
        row.title = originalTitle
        row.html = freshLocalHTML ?? sourceHTML
        row.isReaderModeByDefault = true
        row.isReaderModeAvailable = false
        row.isReaderModeOfferHidden = false
        row.rssContainsFullContent = true
        row.updateCompoundKey()
        let related = Bookmark()
        related.url = url
        related.title = originalTitle
        related.isReaderModeByDefault = false
        related.updateCompoundKey()
        try realm.write {
            realm.add(row)
            realm.add(related)
        }

        let priorBookmark = ReaderContentLoader.bookmarkRealmConfiguration
        let priorHistory = ReaderContentLoader.historyRealmConfiguration
        let priorFeed = ReaderContentLoader.feedEntryRealmConfiguration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration

        reader.pageURL = url
        reader.content = row
        reader.isRenderingReaderHTML = true
        mode.navigator = navigator
        mode.readerPublicationDateLoader = { _ in nil }
        let extracted: XCTestExpectation?
        if let freshLocalHTML {
            let processorCalled = expectation(description: "Swift Readability receives fresh publisher HTML")
            extracted = processorCalled
            mode.readerLocalHTMLLoader = { _ in freshLocalHTML }
            mode.swiftReadabilityProcessor = { html, contentURL, _, _ in
                XCTAssertEqual(html, freshLocalHTML)
                XCTAssertEqual(contentURL, url)
                processorCalled.fulfill()
                return sourceHTML
            }
        } else {
            extracted = nil
            mode.readabilityContent = sourceHTML
        }
        let dispatched = expectation(description: "Reader HTML navigation issued")
        let discovery = invalidateOrigin ? nil : expectation(description: "delayed storage discovery entered")
        let propagation = ReaderSavedTitlePropagationProbe()
        mode.readerDocumentDispatchedForTesting = {
            XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)
            XCTAssertEqual(row.title, originalTitle, "The primary still has its stored title at dispatch")
            if invalidateOrigin {
                do {
                    try realm.write { realm.delete(row) }
                } catch {
                    XCTFail("Could not retire the original fixture row: \(error)")
                }
            }
            dispatched.fulfill()
        }
        mode.readerModePropagationTaskScheduledForTesting = {
            propagation.task = $0
        }
        let gate = ReaderCallbackGate()
        await { @RealmBackgroundActor in
            ReaderContentLoader.loadAllDiscoveryGateForTesting = {
                discovery?.fulfill()
                await gate.wait()
            }
        }()
        addTeardownBlock {
            await gate.release()
            await mode.waitForReaderModeRender(for: url)
            let task = await MainActor.run { propagation.task }
            await task?.value
            await { @RealmBackgroundActor in
                ReaderContentLoader.loadAllDiscoveryGateForTesting = nil
            }()
            _ = await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
            await MainActor.run {
                mode.readerDocumentDispatchedForTesting = nil
                mode.readerModePropagationTaskScheduledForTesting = nil
                mode.readerLocalHTMLLoader = nil
                mode.swiftReadabilityProcessor = nil
                ReaderContentLoader.bookmarkRealmConfiguration = priorBookmark
                ReaderContentLoader.historyRealmConfiguration = priorHistory
                ReaderContentLoader.feedEntryRealmConfiguration = priorFeed
            }
        }

        mode.showReaderView(readerContent: reader, scriptCaller: fixture.handler.scriptCaller)
        let orderedEvents = [extracted, dispatched, discovery].compactMap { $0 }
        await fulfillment(of: orderedEvents, timeout: 5, enforceOrder: true)
        await gate.release()
        await mode.waitForReaderModeRender(for: url)
        if invalidateOrigin {
            XCTAssertTrue(row.isInvalidated)
            XCTAssertNil(propagation.task, "A dispatch callback retiring the source must stop propagation")
            await propagation.task?.value
            await realm.asyncRefresh()
            XCTAssertEqual(related.title, originalTitle)
            XCTAssertFalse(related.isReaderModeByDefault)
            return
        }
        let task = try XCTUnwrap(propagation.task, "Dispatch must schedule the deferred Realm update")
        await task.value
        await realm.asyncRefresh()
        XCTAssertEqual(row.title, expectedTitle)
        XCTAssertEqual(related.title, expectedTitle)
        XCTAssertTrue(related.isReaderModeByDefault)
    }

    func testCommitRejectsCachedRowInvalidatedDuringLoadPublication() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let reader = ReaderCallbackViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
        let media = ReaderCallbackMediaViewModel(readAloudController: ReaderReadAloudController())
        fixture.handler.readerViewModel = reader
        fixture.handler.readerMediaPlayerViewModel = media
        let url = URL(string: "https://example.invalid/invalidated-publication")!
        let (realm, record) = try cachedHistoryRecord(url: url)
        fixture.readerContent.pageURL = url
        fixture.readerContent.preloadResolvedContent(record, for: url)
        fixture.readerContent.isRenderingReaderHTML = true
        fixture.readerModeViewModel.beginReaderModeLoad(for: url)
        fixture.readerModeViewModel.expectSyntheticReaderLoaderCommit(for: url)
        let publication = fixture.readerContent.$content.sink { content in
            guard content === record, !record.isInvalidated else { return }
            do { try realm.write { realm.delete(record) } }
            catch { XCTFail("Could not invalidate the published row: \(error)") }
        }
        defer { publication.cancel() }
        var state = WebViewState.empty
        state.pageURL = url

        try await fixture.handler.handleNavigationCommitted(state: state)

        XCTAssertTrue(record.isInvalidated)
        XCTAssertEqual(reader.committedCount, 0)
        XCTAssertTrue(media.committedContents.isEmpty)
        XCTAssertFalse(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertFalse(fixture.readerModeViewModel.isReaderModeLoading)
    }

    func testInitialRestoreKeepsRecordedAudioAndDoesNotReopenADismissedPlayer() async throws {
        let media = ReaderMediaPlayerViewModel(readAloudController: ReaderReadAloudController())
        let url = try XCTUnwrap(URL(string: "https://example.invalid/restored-audio"))
        let audioURL = try XCTUnwrap(URL(string: "https://example.invalid/restored-audio.m4a"))
        let content = HistoryRecord()
        content.url = url
        content.compoundKey = "restored-audio"
        content.autoOpenMediaPlayer = true
        var state = WebViewState.empty
        state.pageURL = url

        let navigator = WebViewNavigator()
        navigator.load(URLRequest(url: url))
        content.voiceAudioURLs.append(audioURL)
        media.requestRecordedAudioRestore(
            attempt: UUID(), url: url, request: try XCTUnwrap(navigator.latestRequestReceipt)
        )
        media.beginCommittedPlaybackLoad(at: url, navigator: navigator)
        try await media.onNavigationCommitted(content: content, newState: state)
        XCTAssertTrue(media.isMediaPlayerPresented)
        XCTAssertFalse(media.isPlaying)
        media.closePlaybackPresentation()
        content.voiceAudioURLs.removeAll()
        try await media.onNavigationCommitted(content: content, newState: state, startsNewDocument: false)
        XCTAssertEqual(media.audioURLs, [audioURL])
        XCTAssertFalse(media.isMediaPlayerPresented)

        // An ordinary later commit does not inherit the restore marker.
        try await media.onNavigationCommitted(content: content, newState: state)
        XCTAssertTrue(media.audioURLs.isEmpty)
    }

    func testCommitRevalidatesCachedSelectionAfterReaderCallback() async throws {
        for change in ["invalidated", "removed", "replacement", "lateFailureReplacement", "binding", "cancelled", "live"] {
            let fixture = makeReaderWebViewHandlerFixture()
            let reader = ReaderCallbackViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
            let media = ReaderCallbackMediaViewModel(readAloudController: ReaderReadAloudController())
            fixture.handler.readerViewModel = reader
            fixture.handler.readerMediaPlayerViewModel = media
            let url = URL(string: "https://example.invalid/suspended-commit")!
            let (realm, record) = try cachedHistoryRecord(url: url)
            fixture.readerContent.content = record
            fixture.readerContent.pageURL = url
            fixture.readerContent.isRenderingReaderHTML = true
            fixture.readerModeViewModel.beginReaderModeLoad(for: url)
            fixture.readerModeViewModel.expectSyntheticReaderLoaderCommit(for: url)
            fixture.readerModeViewModel.sharedFontCSSBase64Provider = { nil }
            let html = "<main>Current reader</main>"
            fixture.readerModeViewModel.readabilityContent = html
            let entered = expectation(description: "Reader commit suspended: \(change)")
            let gate = ReaderCallbackGate()
            reader.beforeCommitReturns = {
                entered.fulfill()
                await gate.wait()
                if change == "lateFailureReplacement" { throw ReaderCallbackTestError.commitFailed }
            }
            var state = WebViewState.empty
            state.pageURL = url
            let callback = Task { @MainActor in
                try await fixture.handler.handleNavigationCommitted(state: state)
            }
            await fulfillment(of: [entered], timeout: 5)
            if change == "invalidated" {
                try realm.write { realm.delete(record) }
            } else if change == "removed" {
                fixture.readerContent.content = nil
            } else if ["replacement", "lateFailureReplacement"].contains(change) {
                // Equal URL and primary key do not transfer physical selection ownership.
                let replacement = HistoryRecord()
                replacement.url = url
                replacement.compoundKey = record.compoundKey
                fixture.readerContent.content = replacement
            } else if change == "binding" {
                fixture.handler.scriptCaller.installBinding(
                    ownedBy: UUID(), asyncCaller: { _, _, _, _ in .init(nil) },
                    unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
                )
            } else if change == "cancelled" {
                callback.cancel()
            }
            await gate.release()
            do {
                try await callback.value
                XCTAssertEqual(change, "live")
            } catch is CancellationError {
                XCTAssertNotEqual(change, "live")
            }

            // The selected row is still live when media reads its metadata,
            // before the suspended history callback can replace or delete it.
            XCTAssertEqual(media.committedContents, [ObjectIdentifier(record)], change)
            let missingCurrentContent = ["invalidated", "removed"].contains(change)
            XCTAssertEqual(fixture.readerContent.isRenderingReaderHTML, !missingCurrentContent, change)
            XCTAssertEqual(fixture.readerModeViewModel.isReaderModeLoading, !missingCurrentContent, change)
            XCTAssertEqual(fixture.readerModeViewModel.readabilityContent, missingCurrentContent ? nil : html, change)
        }
    }

    func testFinishRevalidatesCachedRowAfterModeCallback() async throws {
        for change in ["invalidated", "replacement", "binding", "cancelled", "live"] {
            let fixture = makeReaderWebViewHandlerFixture()
            let reader = ReaderCallbackViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
            fixture.handler.readerViewModel = reader
            let url = URL(string: "https://example.invalid/suspended-finish")!
            let (realm, record) = try cachedHistoryRecord(url: url)
            fixture.readerContent.content = record
            fixture.readerContent.pageURL = url
            fixture.readerContent.isRenderingReaderHTML = true
            fixture.readerModeViewModel.beginReaderModeLoad(for: url)
            let html = "<main>Pending reader</main>"
            fixture.readerModeViewModel.readabilityContent = html
            let entered = expectation(description: "Mode finish suspended: \(change)")
            let gate = ReaderCallbackGate()
            fixture.readerModeViewModel.sharedFontCSSBase64Provider = {
                entered.fulfill()
                await gate.wait()
                return nil
            }
            var state = WebViewState.empty
            state.pageURL = url
            let callback = Task { @MainActor in
                await fixture.handler.handleNavigationFinished(state: state)
            }
            await fulfillment(of: [entered], timeout: 5)
            if change == "invalidated" {
                try realm.write { realm.delete(record) }
            } else if change == "replacement" {
                let replacement = HistoryRecord()
                replacement.url = url
                replacement.compoundKey = record.compoundKey
                fixture.readerContent.content = replacement
            } else if change == "binding" {
                fixture.handler.scriptCaller.installBinding(
                    ownedBy: UUID(), asyncCaller: { _, _, _, _ in .init(nil) },
                    unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
                )
            } else if change == "cancelled" {
                callback.cancel()
            }
            await gate.release()
            await callback.value

            XCTAssertEqual(reader.finishedContents, change == "live" ? [ObjectIdentifier(record)] : [], change)
            XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML, change)
            XCTAssertEqual(fixture.readerModeViewModel.isReaderModeLoading,
                           !["invalidated", "live"].contains(change), change)
            XCTAssertEqual(fixture.readerModeViewModel.readabilityContent, html, change)
        }
    }

    func testProductionFinishSettingsRevalidateAfterSuspendedJavaScript() async throws {
        for change in ["invalidated", "replacement", "binding", "page", "live"] {
            let url = URL(string: "https://example.invalid/production-finish-settings")!
            let (realm, record) = try cachedHistoryRecord(url: url)
            try realm.write {
                record.title = "Original reader title"
                record.rssContainsFullContent = true
            }
            let content = ReaderContent()
            content.content = record
            content.pageURL = url
            var model: ReaderViewModel? = ReaderViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
            weak var pendingModel = model
            var state = WebViewState.empty
            state.pageURL = url
            model?.state = state
            let caller = try XCTUnwrap(model?.scriptCaller)
            let dispatches = ReaderSettingsDispatchProbe()
            let entered = expectation(description: "Production settings suspended: \(change)")
            let gate = ReaderCallbackGate()
            caller.installBinding(
                ownedBy: UUID(),
                asyncCaller: { _, arguments, _, _ in
                    if let title = arguments?["title"] as? String {
                        dispatches.titles.append(title)
                    } else {
                        dispatches.settingsCount += 1
                        entered.fulfill()
                        await gate.wait()
                    }
                    return .init(nil)
                },
                unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
            )
            let selectionIsCurrent = content.makeSelectionCommitFence(requiring: content.currentSelectionID)
            model?.onNavigationFinished(content: record, newState: state, documentIsCurrent: {
                selectionIsCurrent() && content.content === record && content.pageURL.matchesReaderURL(url)
            })
            await fulfillment(of: [entered], timeout: 5)
            if change == "invalidated" {
                try realm.write { realm.delete(record) }
            } else if change == "replacement" {
                let replacement = HistoryRecord()
                replacement.url = url
                replacement.compoundKey = record.compoundKey
                content.content = replacement
            } else if change == "binding" {
                caller.installBinding(
                    ownedBy: UUID(),
                    asyncCaller: { _, _, _, _ in
                        XCTFail("Retired settings must not send title work to a replacement binding")
                        return .init(nil)
                    },
                    unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
                )
            } else if change == "page" {
                var successorState = state
                successorState.pageURL = URL(string: "https://example.invalid/successor")!
                model?.state = successorState
            }
            // The production settings task retains its model while suspended.
            // Releasing the external owner lets deallocation prove that the
            // actual unstructured task has completed before assertions.
            model = nil
            XCTAssertNotNil(pendingModel)
            await gate.release()
            let deadline = Date().addingTimeInterval(5)
            while pendingModel != nil, Date() < deadline {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertNil(pendingModel, "Production settings task did not finish: \(change)")
            XCTAssertEqual(dispatches.settingsCount, 1, change)
            XCTAssertEqual(dispatches.titles, change == "live" ? ["Original reader title"] : [], change)
        }
    }

    func testProductionSettingsSchedulingCannotAdoptRetiredDocument() async throws {
        for entryPoint in ["finish", "settings"] {
            for change in ["invalidated", "binding", "page"] {
                let url = URL(string: "https://example.invalid/queued-settings")!
                let (realm, record) = try cachedHistoryRecord(url: url)
                let model = ReaderViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
                var state = WebViewState.empty
                state.pageURL = url
                model.state = state
                let unexpected = expectation(description: "Retired \(entryPoint) must stay inert: \(change)")
                unexpected.isInverted = true
                let caller = model.scriptCaller
                caller.installBinding(
                    ownedBy: UUID(), asyncCaller: { _, _, _, _ in
                        unexpected.fulfill()
                        return .init(nil)
                    },
                    unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
                )
                if entryPoint == "finish" {
                    model.onNavigationFinished(content: record, newState: state, completion: { _ in
                        unexpected.fulfill()
                    })
                } else {
                    model.refreshSettingsInWebView(content: record, newState: state)
                }
                // Still on the same MainActor turn: both production tasks are
                // queued, so this retires their captured owner before admission.
                if change == "invalidated" {
                    try realm.write { realm.delete(record) }
                } else if change == "binding" {
                    caller.installBinding(
                        ownedBy: UUID(), asyncCaller: { _, _, _, _ in
                            unexpected.fulfill()
                            return .init(nil)
                        },
                        unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
                    )
                } else {
                    var successorState = state
                    successorState.pageURL = URL(string: "https://example.invalid/successor")!
                    model.state = successorState
                }
                await fulfillment(of: [unexpected], timeout: 0.05)
            }
        }
    }

    func testCancelledCommitCannotReleaseNewerReaderRender() async {
        let fixture = makeReaderWebViewHandlerFixture()
        fixture.readerContent.isRenderingReaderHTML = true
        let task = Task { @MainActor in
            try await fixture.handler.handleNavigationCommitted(state: .empty)
        }

        task.cancel()

        do {
            try await task.value
            XCTFail("A canceled commit must stop before mutating reader state")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertTrue(
            fixture.readerContent.isRenderingReaderHTML,
            "An obsolete commit must not release the current render overlay"
        )
    }

    func testTerminalNavigationFailureReleasesOwnedReaderRender() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let url = URL(string: "https://example.com/failed")!
        fixture.readerContent.pageURL = url
        fixture.readerContent.isRenderingReaderHTML = true
        fixture.readerModeViewModel.beginReaderModeLoad(for: url)
        var state = WebViewState.empty
        state.pageURL = url

        fixture.handler.onNavigationFailed(
            state: state,
            disposition: .terminal
        )
        try await fixture.taskManager.onNavigationFailedTask?.value

        XCTAssertFalse(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertFalse(fixture.readerModeViewModel.isReaderModeLoading)
        XCTAssertFalse(fixture.readerModeViewModel.isReaderModeLoadPending(for: url))
    }

    func testProvisionalNavigationFailurePreservesCommittedReaderRender()
    async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let url = URL(string: "https://example.com/committed")!
        fixture.readerContent.pageURL = url
        fixture.readerContent.isRenderingReaderHTML = true
        fixture.readerModeViewModel.beginReaderModeLoad(for: url)
        var state = WebViewState.empty
        state.pageURL = url

        fixture.handler.onNavigationFailed(
            state: state,
            disposition: .preservedCommittedDocument
        )
        try await fixture.taskManager.onNavigationFailedTask?.value

        XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertTrue(fixture.readerModeViewModel.isReaderModeLoading)
        XCTAssertTrue(fixture.readerModeViewModel.isReaderModeLoadPending(for: url))
    }

    func testWebContentProcessTerminationReleasesOwnedReaderRender() {
        let fixture = makeReaderWebViewHandlerFixture()
        let url = URL(string: "https://example.com/terminated")!
        fixture.readerContent.pageURL = url
        fixture.readerContent.isRenderingReaderHTML = true
        fixture.readerModeViewModel.beginReaderModeLoad(for: url)
        var state = WebViewState.empty
        state.pageURL = url

        fixture.handler.onDocumentContextInvalidated(
            state: state,
            reason: .webContentProcessTerminated
        )

        XCTAssertFalse(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertFalse(fixture.readerModeViewModel.isReaderModeLoading)
        XCTAssertFalse(fixture.readerModeViewModel.isReaderModeLoadPending(for: url))
    }

    func testIPadReaderModeDoesNotUseSplitViewLeadingSafeAreaAsWebKitInset() {
        let resolved = ReaderWebViewObscuredInsetResolver.resolve(
            obscuredInsets: EdgeInsets(top: 0, leading: 450, bottom: 0, trailing: 0),
            additionalInsets: EdgeInsets(top: 0, leading: 450, bottom: 0, trailing: 0),
            usesEBookChromeInsets: false,
            preservesLeadingSafeAreaInset: false
        )

        XCTAssertEqual(resolved.leading, 0)
    }

    func testPhoneReaderModeRetainsPhysicalLeadingSafeAreaInset() {
        let resolved = ReaderWebViewObscuredInsetResolver.resolve(
            obscuredInsets: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0),
            additionalInsets: EdgeInsets(top: 0, leading: 44, bottom: 0, trailing: 0),
            usesEBookChromeInsets: false,
            preservesLeadingSafeAreaInset: true
        )

        XCTAssertEqual(resolved.leading, 44)
    }

    func testIPadEBookDoesNotUseSplitViewLeadingSafeAreaAsWebKitInset() {
        let resolved = ReaderWebViewObscuredInsetResolver.resolve(
            obscuredInsets: EdgeInsets(top: 0, leading: 450, bottom: 0, trailing: 0),
            additionalInsets: EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0),
            usesEBookChromeInsets: true,
            preservesLeadingSafeAreaInset: false
        )

        XCTAssertEqual(resolved.leading, 0)
    }

    func testCommitFailureSuppressesFinishAndPendingURLChange() async {
        let manager = NavigationTaskManager()
        var finishCount = 0
        var urlCount = 0

        manager.startOnNavigationCommitted {
            throw ReaderCallbackTestError.commitFailed
        }
        manager.startOnURLChanged {
            urlCount += 1
        }
        manager.startOnNavigationFinished {
            finishCount += 1
        }

        do {
            try await manager.onNavigationFinishedTask?.value
            XCTFail("A failed commit must fail the matching finish task")
        } catch ReaderCallbackTestError.commitFailed {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(finishCount, 0)
        XCTAssertEqual(urlCount, 0)
        XCTAssertNil(manager.onURLChangedTask)
    }

    func testNavigationFinishRetainsTransientHandlerUntilObserverRuns() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let gate = ReaderCallbackGate()
        let commitStarted = expectation(description: "semantic commit is suspended")
        addTeardownBlock { @MainActor in
            await gate.release()
            let commit = fixture.taskManager.onNavigationCommittedTask
            let finish = fixture.taskManager.onNavigationFinishedTask
            fixture.taskManager.cancelNavigationWork()
            _ = try? await commit?.value
            _ = try? await finish?.value
        }
        var observedFinishes = 0
        var transientHandler: ReaderWebViewHandler? = ReaderWebViewHandler(
            navigationTaskManager: fixture.taskManager,
            onNavigationFinished: { _ in observedFinishes += 1 },
            readerContent: fixture.readerContent,
            readerViewModel: fixture.handler.readerViewModel,
            readerModeViewModel: fixture.readerModeViewModel,
            readerMediaPlayerViewModel: fixture.handler.readerMediaPlayerViewModel,
            scriptCaller: fixture.handler.scriptCaller,
            navigator: fixture.handler.navigator
        )
        fixture.taskManager.startOnNavigationCommitted {
            commitStarted.fulfill()
            await gate.wait()
        }
        await fulfillment(of: [commitStarted], timeout: 5)
        transientHandler?.onNavigationFinished(state: .empty)
        let finish = try XCTUnwrap(fixture.taskManager.onNavigationFinishedTask)
        // SwiftUI can replace its callback relay's handler while semantic
        // commit work is suspended. The queued finish still owns its observer.
        transientHandler = nil
        await gate.release()
        try await finish.value
        XCTAssertEqual(observedFinishes, 1)
    }

    func testFinishWaitsForCommitAndRunsExactlyOnce() async throws {
        let manager = NavigationTaskManager()
        let commitGate = ReaderCallbackGate()
        var finishCount = 0

        manager.startOnNavigationCommitted {
            await commitGate.wait()
        }
        manager.startOnNavigationFinished {
            finishCount += 1
        }
        manager.startOnNavigationFinished {
            finishCount += 100
        }

        await Task.yield()
        XCTAssertEqual(finishCount, 0)
        await commitGate.release()
        try await manager.onNavigationFinishedTask?.value
        XCTAssertEqual(finishCount, 1)

        manager.startOnNavigationFinished {
            finishCount += 1000
        }
        await Task.yield()
        XCTAssertEqual(finishCount, 1)
    }

    func testURLChangeBeforeDidFinishQueuesBehindDocumentFinish() async throws {
        let manager = NavigationTaskManager()
        var order: [String] = []

        manager.startOnNavigationCommitted {
            order.append("commit")
        }
        try await manager.onNavigationCommittedTask?.value
        manager.startOnURLChanged {
            order.append("url")
        }

        await Task.yield()
        XCTAssertEqual(order, ["commit"])
        XCTAssertNil(manager.onURLChangedTask)

        manager.startOnNavigationFinished {
            order.append("finish")
        }
        try await manager.onNavigationFinishedTask?.value
        try await manager.onURLChangedTask?.value
        XCTAssertEqual(order, ["commit", "finish", "url"])
    }

    func testURLChangeDuringSemanticFinishKeepsOnlyLatestMutation() async throws {
        let manager = NavigationTaskManager()
        let finishGate = ReaderCallbackGate()
        let finishStarted = expectation(description: "semantic finish started")
        var order: [String] = []

        manager.startOnNavigationCommitted {
            order.append("commit")
        }
        try await manager.onNavigationCommittedTask?.value
        manager.startOnNavigationFinished {
            order.append("finish-start")
            finishStarted.fulfill()
            await finishGate.wait()
            order.append("finish-end")
        }

        await fulfillment(of: [finishStarted], timeout: 1)
        manager.startOnURLChanged {
            order.append("stale-url")
        }
        manager.startOnURLChanged {
            order.append("latest-url")
        }
        await Task.yield()
        XCTAssertEqual(order, ["commit", "finish-start"])

        await finishGate.release()
        try await manager.onNavigationFinishedTask?.value
        try await manager.onURLChangedTask?.value
        XCTAssertEqual(
            order,
            ["commit", "finish-start", "finish-end", "latest-url"]
        )
    }

    func testURLChangeBeforeFirstCommitIsIgnored() async {
        let manager = NavigationTaskManager()
        var urlCount = 0

        manager.startOnURLChanged {
            urlCount += 1
        }
        await Task.yield()

        XCTAssertEqual(urlCount, 0)
        XCTAssertNil(manager.onURLChangedTask)
    }

    func testSettledDocumentURLChangeRunsWithoutAnotherDidFinish() async throws {
        let manager = NavigationTaskManager()
        var order: [String] = []

        manager.startOnNavigationCommitted {
            order.append("commit")
        }
        manager.startOnNavigationFinished {
            order.append("finish")
        }
        try await manager.onNavigationFinishedTask?.value

        manager.startOnURLChanged {
            order.append("url")
        }
        try await manager.onURLChangedTask?.value
        XCTAssertEqual(order, ["commit", "finish", "url"])
    }

    func testNewCommitCancelsFinishWaitingOnPreviousCommit() async {
        let manager = NavigationTaskManager()
        let firstCommitStarted = expectation(description: "first commit started")
        let firstCommitCancelled = expectation(description: "first commit cancelled")
        let staleFinishCalled = expectation(description: "stale finish must not run")
        staleFinishCalled.isInverted = true
        let replacementCommitCalled = expectation(description: "replacement commit called")

        manager.startOnNavigationCommitted {
            firstCommitStarted.fulfill()
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch is CancellationError {
                firstCommitCancelled.fulfill()
                throw CancellationError()
            }
        }
        manager.startOnNavigationFinished {
            staleFinishCalled.fulfill()
        }

        await fulfillment(of: [firstCommitStarted], timeout: 1)
        manager.startOnNavigationCommitted {
            replacementCommitCalled.fulfill()
        }
        await fulfillment(
            of: [firstCommitCancelled, replacementCommitCalled],
            timeout: 1
        )
        await fulfillment(of: [staleFinishCalled], timeout: 0.05)
    }

    func testTerminalCancellationStopsRunningURLCallbackAndClearsTasks() async throws {
        let manager = NavigationTaskManager()
        let urlStarted = expectation(description: "URL callback started")
        let urlCancelled = expectation(description: "URL callback cancelled")

        manager.startOnNavigationCommitted {}
        manager.startOnNavigationFinished {}
        try await manager.onNavigationFinishedTask?.value

        manager.startOnURLChanged {
            urlStarted.fulfill()
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch is CancellationError {
                urlCancelled.fulfill()
                throw CancellationError()
            }
        }

        await fulfillment(of: [urlStarted], timeout: 1)
        manager.cancelNavigationWork()
        await fulfillment(of: [urlCancelled], timeout: 1)

        XCTAssertNil(manager.onNavigationCommittedTask)
        XCTAssertNil(manager.onNavigationFinishedTask)
        XCTAssertNil(manager.onNavigationFailedTask)
        XCTAssertNil(manager.onURLChangedTask)

        var lateURLCount = 0
        manager.startOnURLChanged {
            lateURLCount += 1
        }
        await Task.yield()
        XCTAssertEqual(lateURLCount, 0)
        XCTAssertNil(manager.onURLChangedTask)
    }

    func testNavigationFailureCancelsPendingDocumentWorkBeforeFailureCallback() async {
        let manager = NavigationTaskManager()
        let committedStarted = expectation(description: "committed callback started")
        let committedCancelled = expectation(description: "committed callback cancelled")
        let pendingURLCalled = expectation(description: "pending URL callback must not run")
        pendingURLCalled.isInverted = true
        let failureCalled = expectation(description: "failure callback called")

        manager.startOnNavigationCommitted {
            committedStarted.fulfill()
            do {
                try await Task.sleep(nanoseconds: 30_000_000_000)
            } catch is CancellationError {
                committedCancelled.fulfill()
                throw CancellationError()
            }
        }
        manager.startOnURLChanged {
            pendingURLCalled.fulfill()
        }

        await fulfillment(of: [committedStarted], timeout: 1)
        manager.startOnNavigationFailed {
            failureCalled.fulfill()
        }
        await fulfillment(
            of: [committedCancelled, failureCalled],
            timeout: 1
        )
        await fulfillment(of: [pendingURLCalled], timeout: 0.05)
    }

    private func savedSnippetHistory(url: URL) throws -> (Realm, HistoryRecord) {
        let (realm, row) = try cachedHistoryRecord(url: url)
        try realm.write {
            row.title = "Saved snippet title"
            row.html = "<html><body><p>The harbor bell rang twice.</p></body></html>"
            row.isReaderModeByDefault = true
            row.isReaderModeAvailable = false
            row.isTitlePrefixOfContent = false
            row.rssContainsFullContent = true
        }
        return (realm, row)
    }

    func testStoredSnippetLoaderUsesPublicationDateOnceBeforeDispatch() async throws {
        for publicationDate in [nil, "20 November 2026"] as [String?] {
            let fixture = makeReaderWebViewHandlerFixture()
            let mode = fixture.readerModeViewModel
            let reader = fixture.readerContent
            let navigator = fixture.handler.navigator
            let url = URL(string: "internal://local/snippet?key=restore-single-preparation")!
            let loaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: url))
            let (realm, row) = try savedSnippetHistory(url: url)
            reader.pageURL = loaderURL
            reader.content = row
            var dateLookups: [URL] = []
            mode.readerPublicationDateLoader = { url in
                dateLookups.append(url)
                return publicationDate
            }
            var generatedHTML: Data?
            mode.processHTMLBytes = { bytes, _ in
                await MainActor.run { generatedHTML = Data(bytes) }
                return bytes
            }
            defer {
                mode.readerPublicationDateLoader = nil
                mode.processHTMLBytes = nil
                withExtendedLifetime(realm) {}
            }

            var state = WebViewState.empty
            state.pageURL = loaderURL
            try await mode.onNavigationCommitted(
                readerContent: reader, newState: state,
                scriptCaller: fixture.handler.scriptCaller, navigator: navigator
            )
            await mode.waitForReaderModeRender(for: url)

            XCTAssertEqual(dateLookups, [url])
            XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)
            let html = try XCTUnwrap(generatedHTML)
            let document = try SwiftSoup.parse(String(decoding: html, as: UTF8.self))
            XCTAssertEqual(try document.getElementById("reader-content")?.text(), "The harbor bell rang twice.")
            XCTAssertEqual(try document.getElementById("reader-title")?.text(), "Saved snippet title")
            XCTAssertEqual(try document.getElementById("reader-publication-date")?.text(), publicationDate)
        }
    }

    func testStoredSnippetLoaderRebuildsAfterSameRowTitleOrSuppressionChange() async throws {
        for changesTitle in [true, false] {
            let fixture = makeReaderWebViewHandlerFixture()
            let mode = fixture.readerModeViewModel
            let reader = fixture.readerContent
            let navigator = fixture.handler.navigator
            let url = URL(string: "internal://local/snippet?key=restore-stale-preparation")!
            let loaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: url))
            let (realm, row) = try savedSnippetHistory(url: url)
            reader.pageURL = loaderURL
            reader.content = row
            let updatedTitle = changesTitle ? "Updated snippet title" : row.title
            let hidesTitle = !changesTitle
            var editResult: Result<Void, Error>?
            let edit = reader.$isRenderingReaderHTML.filter { $0 }.prefix(1).sink { _ in
                editResult = Result {
                    try realm.write {
                        row.title = updatedTitle
                        row.isTitlePrefixOfContent = hidesTitle
                    }
                }
            }
            let fallbackDate = "21 November 2026"
            var dateLookups: [URL] = []
            mode.readerPublicationDateLoader = { url in
                dateLookups.append(url)
                return dateLookups.count == 1 ? nil : fallbackDate
            }
            var generatedHTML: Data?
            mode.processHTMLBytes = { bytes, _ in
                await MainActor.run { generatedHTML = Data(bytes) }
                return bytes
            }
            defer {
                edit.cancel()
                mode.readerPublicationDateLoader = nil
                mode.processHTMLBytes = nil
                withExtendedLifetime(realm) {}
            }

            var state = WebViewState.empty
            state.pageURL = loaderURL
            try await mode.onNavigationCommitted(
                readerContent: reader, newState: state,
                scriptCaller: fixture.handler.scriptCaller, navigator: navigator
            )
            await mode.waitForReaderModeRender(for: url)

            try XCTUnwrap(editResult).get()
            XCTAssertEqual(dateLookups.count, 2, "Updating title metadata must rebuild the prepared document")
            XCTAssertEqual(dateLookups.first, url)
            XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)
            let html = try XCTUnwrap(generatedHTML)
            let document = try SwiftSoup.parse(String(decoding: html, as: UTF8.self))
            XCTAssertEqual(try document.getElementById("reader-content")?.text(), "The harbor bell rang twice.")
            XCTAssertEqual(try document.getElementById("reader-title")?.text(), updatedTitle)
            XCTAssertEqual(try document.getElementById("reader-publication-date")?.text(), fallbackDate)
            let body = try XCTUnwrap(document.body())
            XCTAssertEqual(body.hasClass(ReaderContentLoader.snippetReaderTitleSuppressionBodyClass), hidesTitle)
        }
    }

    func testCancelledStoredSnippetDateLookupCannotDispatchStaleHTML() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let mode = fixture.readerModeViewModel
        let reader = fixture.readerContent
        let navigator = fixture.handler.navigator
        let url = URL(string: "internal://local/snippet?key=restore-cancelled-preparation")!
        let loaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: url))
        let (realm, row) = try savedSnippetHistory(url: url)
        reader.pageURL = loaderURL
        reader.content = row
        let entered = expectation(description: "Stored snippet publication date lookup suspended")
        let dateGate = ReaderCallbackGate()
        mode.readerPublicationDateLoader = { lookupURL in
            XCTAssertEqual(lookupURL, url)
            entered.fulfill()
            await dateGate.wait()
            return "20 November 2026"
        }
        var generatedHTML: Data?
        mode.processHTMLBytes = { bytes, _ in
            await MainActor.run { generatedHTML = Data(bytes) }
            return bytes
        }
        defer {
            mode.readerPublicationDateLoader = nil
            mode.processHTMLBytes = nil
            withExtendedLifetime(realm) {}
        }

        let commit = Task { @MainActor in
            var state = WebViewState.empty
            state.pageURL = loaderURL
            try await mode.onNavigationCommitted(
                readerContent: reader, newState: state,
                scriptCaller: fixture.handler.scriptCaller, navigator: navigator
            )
        }
        await fulfillment(of: [entered], timeout: 5)
        commit.cancel()
        await dateGate.release()
        do {
            try await commit.value
            XCTFail("A cancelled loader must stop after the publication date lookup")
        } catch is CancellationError {
        }
        await mode.waitForReaderModeRender(for: url)

        XCTAssertNil(generatedHTML)
        XCTAssertNil(navigator.issuedDataNavigationIdentity)
        XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil")
    }

    func testReplacementDuringStoredSnippetPreparationCannotDispatchPreviousHTML() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let mode = fixture.readerModeViewModel
        let reader = fixture.readerContent
        let navigator = fixture.handler.navigator
        let url = URL(string: "internal://local/snippet?key=restore-replaced-preparation")!
        let loaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: url))
        let (realm, row) = try savedSnippetHistory(url: url)
        reader.pageURL = loaderURL
        reader.content = row

        let replacement = HistoryRecord()
        replacement.url = url
        replacement.compoundKey = row.compoundKey
        replacement.title = row.title
        replacement.html = "<html><body><p>Replacement content.</p></body></html>"
        replacement.isReaderModeByDefault = true
        replacement.rssContainsFullContent = true
        let replace = reader.$isRenderingReaderHTML.filter { $0 }.prefix(1).sink { _ in
            reader.content = replacement
        }
        mode.readerPublicationDateLoader = { _ in nil }
        var generatedHTML: Data?
        mode.processHTMLBytes = { bytes, _ in
            await MainActor.run { generatedHTML = Data(bytes) }
            return bytes
        }
        defer {
            replace.cancel()
            mode.readerPublicationDateLoader = nil
            mode.processHTMLBytes = nil
            withExtendedLifetime(realm) {}
        }

        var state = WebViewState.empty
        state.pageURL = loaderURL
        do {
            try await mode.onNavigationCommitted(
                readerContent: reader, newState: state,
                scriptCaller: fixture.handler.scriptCaller, navigator: navigator
            )
            XCTFail("Replacing the selected row during preparation must cancel the previous commit")
        } catch is CancellationError {
        }
        await mode.waitForReaderModeRender(for: url)

        XCTAssertTrue(reader.validCachedContent === replacement)
        XCTAssertEqual(reader.pageURL, loaderURL)
        XCTAssertNil(generatedHTML)
        XCTAssertNil(navigator.issuedDataNavigationIdentity)
        XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil")
    }

    func testPreparedDocumentURLAnnouncementPreservesRenderSelectionUntilPhysicalCommit() async throws {
        try await verifyPreparedDocumentURLAnnouncement(supersededByUserNavigation: false)
    }

    func testSameURLUserNavigationSupersedesPreparedDocumentExpectation() async throws {
        try await verifyPreparedDocumentURLAnnouncement(supersededByUserNavigation: true)
    }

    func testDistinctSameDocumentIntentRemainsAdmittedAfterPreparedCommit() async throws {
        try await verifyPreparedDocumentURLAnnouncement(
            supersededByUserNavigation: false, distinctSameDocumentIntent: true
        )
    }

    func testCanceledPreparedDocumentCannotExemptLaterSameURLSelection() async throws {
        try await verifyPreparedDocumentURLAnnouncement(
            supersededByUserNavigation: false, cancelBeforeReadiness: true
        )
    }

    func testDistinctSameDocumentIntentRemainsAdmittedBeforePreparedCommit() async throws {
        try await verifyPreparedDocumentURLAnnouncement(
            supersededByUserNavigation: false, distinctBeforePhysicalCommit: true
        )
    }

    func testReaderModeCompletionKeepsTheLoadStartedByAPendingURLSubscriber() {
        let original = URL(string: "https://example.com/reader/original")!
        let different = URL(string: "https://example.com/reader/next")!
        for successor in [original, different] {
            let mode = ReaderModeViewModel()
            mode.beginReaderModeLoad(for: original)
            var completions: [URL] = []
            mode.readerModeLoadCompletionHandler = { completions.append($0) }
            let replacement = mode.$pendingReaderModeURL.dropFirst().filter { $0 == nil }.prefix(1).sink { _ in
                mode.beginReaderModeLoad(for: successor)
                mode.expectSyntheticReaderLoaderCommit(for: successor)
            }

            mode.markReaderModeLoadComplete(for: original)

            XCTAssertEqual(mode.pendingReaderModeURL, successor)
            XCTAssertEqual(mode.expectedSyntheticReaderLoaderURL, successor)
            XCTAssertTrue(mode.isReaderModeLoading)
            XCTAssertEqual(mode.loadingState.pendingReaderModeURL, successor)
            XCTAssertTrue(completions.isEmpty)
            withExtendedLifetime(replacement) {}
        }
    }

    func testReaderModeCancellationKeepsTheLoadStartedByAPendingURLSubscriber() {
        let original = URL(string: "https://example.com/reader/original")!
        let different = URL(string: "https://example.com/reader/next")!
        for successor in [original, different] {
            let mode = ReaderModeViewModel()
            let reader = ReaderContent()
            reader.pageURL = original
            reader.isRenderingReaderHTML = true
            mode.beginReaderModeLoad(for: original)
            let replacement = mode.$pendingReaderModeURL.dropFirst().filter { $0 == nil }.prefix(1).sink { _ in
                mode.beginReaderModeLoad(for: successor)
                mode.expectSyntheticReaderLoaderCommit(for: successor)
            }

            mode.cancelReaderModeLoad(for: original, readerContent: reader)

            XCTAssertEqual(mode.pendingReaderModeURL, successor)
            XCTAssertEqual(mode.expectedSyntheticReaderLoaderURL, successor)
            XCTAssertTrue(mode.isReaderModeLoading)
            XCTAssertTrue(reader.isRenderingReaderHTML)
            withExtendedLifetime(replacement) {}
        }
    }

    func testReaderModeCompletionKeepsTheSpinnerStartedByALoadingSubscriber() {
        let original = URL(string: "https://example.com/reader/original")!
        let successor = URL(string: "https://example.com/reader/successor")!
        let mode = ReaderModeViewModel()
        mode.beginReaderModeLoad(for: original)
        let replacement = mode.$isReaderModeLoading.dropFirst().filter { !$0 }.prefix(1).sink { _ in
            mode.beginReaderModeLoad(for: successor)
        }

        mode.markReaderModeLoadComplete(for: original)

        XCTAssertEqual(mode.pendingReaderModeURL, successor)
        XCTAssertTrue(mode.isReaderModeLoading)
        XCTAssertTrue(mode.loadingState.isReaderModeLoading)
        withExtendedLifetime(replacement) {}
    }

    func testReaderModeCompletionKeepsSuccessorStartedByRenderedURLSubscriber() async {
        let original = URL(string: "https://example.com/reader/original")!
        let successor = URL(string: "https://example.com/reader/successor")!
        let mode = ReaderModeViewModel()
        mode.isReaderMode = true
        mode.sharedFontCSSBase64Provider = { nil }
        mode.readabilityContent = "<main>Original document</main>"
        mode.beginReaderModeLoad(for: original)
        var completions: [URL] = []
        mode.readerModeLoadCompletionHandler = { completions.append($0) }
        let replacement = mode.$lastRenderedURL.filter { $0 == original }.prefix(1).sink { _ in
            mode.beginReaderModeLoad(for: successor)
            mode.expectSyntheticReaderLoaderCommit(for: successor)
            XCTAssertFalse(mode.hasRenderedReadabilityContent)
        }

        mode.markReaderModeLoadComplete(for: original)

        XCTAssertNil(mode.lastRenderedURL)
        XCTAssertNil(mode.loadingState.lastRenderedURL)
        XCTAssertEqual(mode.pendingReaderModeURL, successor)
        XCTAssertEqual(mode.expectedSyntheticReaderLoaderURL, successor)
        XCTAssertTrue(completions.isEmpty)

        var state = WebViewState.empty
        state.pageURL = successor
        await mode.onNavigationFinished(newState: state, scriptCaller: WebViewScriptCaller())

        XCTAssertEqual(mode.expectedSyntheticReaderLoaderURL, successor)
        XCTAssertTrue(mode.isReaderModeLoadPending(for: successor))
        XCTAssertTrue(mode.loadingState.isReaderModeLoading)
        XCTAssertTrue(completions.isEmpty)
        withExtendedLifetime(replacement) {}
    }

    func testSameURLNavigatorIntentPreventsSuspendedRenderDispatch() async throws {
        try await verifyPreparedDocumentURLAnnouncement(
            supersededByUserNavigation: false, supersededBeforeHTMLDispatch: true
        )
    }

    private func verifyPreparedDocumentURLAnnouncement(
        supersededByUserNavigation: Bool, distinctSameDocumentIntent: Bool = false,
        cancelBeforeReadiness: Bool = false, distinctBeforePhysicalCommit: Bool = false,
        supersededBeforeHTMLDispatch: Bool = false
    ) async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let mode = fixture.readerModeViewModel
        let reader = fixture.readerContent
        let caller = fixture.handler.scriptCaller
        let callbackReader = ReaderCallbackViewModel(
            realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
        )
        fixture.handler.readerViewModel = callbackReader
        fixture.handler.readerMediaPlayerViewModel = ReaderCallbackMediaViewModel(readAloudController: ReaderReadAloudController())
        let url = URL(string: "internal://local/snippet?key=prepared-selection")!
        let (realm, row) = try cachedHistoryRecord(url: url)
        try realm.write {
            row.isReaderModeByDefault = true
            row.isReaderModeAvailable = false
            row.isReaderModeOfferHidden = false
            row.rssContainsFullContent = true
        }
        reader.pageURL = url
        reader.content = row
        caller.installBinding(
            ownedBy: UUID(), asyncCaller: { _, _, _, _ in .init(nil) },
            unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
        )
        let binding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let originalIntent = WebViewURLTransitionIntent(destinationURL: url, javaScriptBindingToken: binding)
        XCTAssertNotNil(reader.receiveSelectionIntent(originalIntent))
        try await reader.load(url: url, consuming: originalIntent)
        let originalSelection = try XCTUnwrap(reader.currentSelectionID)
        let selectionIsCurrent = reader.makeSelectionCommitFence(requiring: originalSelection)
        reader.isRenderingReaderHTML = true
        mode.navigator = fixture.handler.navigator
        mode.sharedFontCSSBase64Provider = { nil }
        mode.readerPublicationDateLoader = { _ in nil }
        var state = WebViewState.empty
        state.pageURL = url
        // Settle the originating document through the real callback manager.
        fixture.handler.onNavigationCommitted(state: state)
        fixture.handler.onNavigationFinished(state: state)
        try await XCTUnwrap(fixture.taskManager.onNavigationFinishedTask).value
        XCTAssertEqual(callbackReader.committedCount, 1)
        reader.isRenderingReaderHTML = true
        mode.readabilityContent = "<html><body><div id='reader-content'><p>Prepared reader selection.</p></div></body></html>"
        var generatedHTML: Data?
        let processingGate = ReaderCallbackGate()
        let processingEntered = supersededBeforeHTMLDispatch
            ? expectation(description: "initial Reader render is processing HTML") : nil
        mode.processHTMLBytes = { bytes, _ in
            if let processingEntered {
                processingEntered.fulfill()
                await processingGate.wait()
            }
            await MainActor.run { generatedHTML = Data(bytes) }
            return bytes
        }
        defer {
            mode.processHTMLBytes = nil
            mode.readerPublicationDateLoader = nil
            withExtendedLifetime(realm) {}
        }
        mode.showReaderView(readerContent: reader, scriptCaller: caller)
        if let processingEntered {
            let navigator = fixture.handler.navigator
            await fulfillment(of: [processingEntered], timeout: 5)
            navigator.load(URLRequest(url: url))
            let newerIntent = navigator.navigationIntent
            await processingGate.release()
            await mode.waitForReaderModeRender(for: url)
            XCTAssertTrue(navigator.isCurrent(newerIntent))
            XCTAssertNil(navigator.issuedDataNavigationIdentity)
            return
        }
        await mode.waitForReaderModeRender(for: url)
        let html = try XCTUnwrap(generatedHTML)
        let document = try SwiftSoup.parse(String(decoding: html, as: UTF8.self))
        let generationText = try XCTUnwrap(document.select("html").first()).attr("data-mnb-reader-render-generation")
        let generation = try XCTUnwrap(UUID(uuidString: generationText))
        XCTAssertEqual(mode.currentRenderGenerationDescription(for: url), generation.uuidString)

        var publicURLCount = 0
        fixture.handler.onURLChanged = { _ in publicURLCount += 1 }
        state.isLoading = true
        if supersededByUserNavigation {
            fixture.handler.navigator.load(URLRequest(url: url))
            // WebKit still displays the original document and binding. The
            // newer native request already owns this exact same address.
            XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
                pageURL: url, hasReaderContent: true, renderGeneration: generation,
                navigator: fixture.handler.navigator
            ))
            XCTAssertTrue(mode.isReaderModeLoading)
            XCTAssertFalse(mode.expectsSyntheticReaderLoaderCommit(for: url))
            state.urlTransitionIntent = WebViewURLTransitionIntent(
                destinationURL: url, javaScriptBindingToken: binding
            )
            fixture.handler.onURLChanged(state: state)
            try await XCTUnwrap(fixture.taskManager.onURLChangedTask).value
            XCTAssertNotEqual(reader.currentSelectionID, originalSelection,
                "An explicit same-URL navigation must acquire its own selection")
            XCTAssertFalse(selectionIsCurrent())
            XCTAssertEqual(callbackReader.committedCount, 2)
            XCTAssertEqual(publicURLCount, 1)
            return
        }

        // Main-frame policy acknowledges our data load before WebKit commits.
        // Resolver reservations turn over, but the issued document still owns
        // readiness until an actual successor takes its place.
        let issued = try XCTUnwrap(fixture.handler.navigator.issuedDataNavigationIdentity)
        let reservation = fixture.handler.navigator.navigationIntent
        fixture.handler.navigator.beginNavigationIntent()
        XCTAssertFalse(fixture.handler.navigator.isCurrent(reservation))
        XCTAssertTrue(fixture.handler.navigator.isCurrent(issued))

        // Native URL publication may arrive before physical commit, while its
        // semantic commit is suspended, or after expectation consumption. All
        // deliveries of this exact intent belong to the prepared document.
        let preparedIntent = WebViewURLTransitionIntent(destinationURL: url, javaScriptBindingToken: binding)
        state.urlTransitionIntent = preparedIntent
        fixture.handler.onURLChanged(state: state)
        XCTAssertNil(reader.selectionHandoff(for: preparedIntent),
            "Classify the prepared URL before reserving a successor selection")
        XCTAssertNil(fixture.taskManager.onURLChangedTask)
        XCTAssertEqual(mode.expectedSyntheticReaderLoaderURL, url)

        if distinctBeforePhysicalCommit {
            state.urlTransitionIntent = WebViewURLTransitionIntent(
                destinationURL: url, javaScriptBindingToken: binding
            )
            fixture.handler.onURLChanged(state: state)
            try await XCTUnwrap(fixture.taskManager.onURLChangedTask).value
            XCTAssertNotEqual(reader.currentSelectionID, originalSelection)
            XCTAssertFalse(selectionIsCurrent())
            XCTAssertNil(mode.expectedSyntheticReaderLoaderURL)
            XCTAssertEqual(callbackReader.committedCount, 2)
            XCTAssertEqual(publicURLCount, 1)
            return
        }

        let beforeMode = ReaderCallbackGate()
        let afterMode = ReaderCallbackGate()
        let commitEntered = expectation(description: "physical commit suspended before mode initialization")
        let expectationConsumed = expectation(description: "semantic commit consumed prepared expectation")
        callbackReader.beforeCommitReturns = {
            commitEntered.fulfill()
            await beforeMode.wait()
        }
        fixture.handler.onNavigationCommitted = { _ in
            XCTAssertNil(mode.expectedSyntheticReaderLoaderURL)
            expectationConsumed.fulfill()
            await afterMode.wait()
        }
        addTeardownBlock { @MainActor in
            await beforeMode.release()
            await afterMode.release()
            let commit = fixture.taskManager.onNavigationCommittedTask
            let finish = fixture.taskManager.onNavigationFinishedTask
            let urlChange = fixture.taskManager.onURLChangedTask
            fixture.taskManager.cancelNavigationWork()
            _ = try? await commit?.value
            _ = try? await finish?.value
            _ = try? await urlChange?.value
        }
        fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
        fixture.handler.onNavigationCommitted(state: state)
        await fulfillment(of: [commitEntered], timeout: 5)
        fixture.handler.onURLChanged(state: state)
        fixture.handler.onNavigationFinished(state: state)
        let finish = try XCTUnwrap(fixture.taskManager.onNavigationFinishedTask)
        XCTAssertNil(reader.selectionHandoff(for: preparedIntent))

        await beforeMode.release()
        await fulfillment(of: [expectationConsumed], timeout: 5)
        // The finish task is now waiting on semantic commit after its synthetic
        // expectation was consumed. A deferred execution-time check is too late.
        fixture.handler.onURLChanged(state: state)
        XCTAssertNil(reader.selectionHandoff(for: preparedIntent))
        await afterMode.release()
        try await finish.value
        callbackReader.beforeCommitReturns = nil
        fixture.handler.onNavigationCommitted = nil
        fixture.handler.onURLChanged(state: state)

        XCTAssertNil(fixture.taskManager.onURLChangedTask)
        XCTAssertEqual(publicURLCount, 0)
        XCTAssertEqual(callbackReader.committedCount, 2)
        XCTAssertEqual(reader.currentSelectionID, originalSelection)
        XCTAssertTrue(selectionIsCurrent(), "Prepared navigation must retain the render's original selection fence")
        XCTAssertEqual(mode.currentRenderGenerationDescription(for: url), generation.uuidString)
        XCTAssertTrue(mode.isReaderModeLoadPending(for: url))

        if cancelBeforeReadiness {
            mode.cancelReaderModeLoad()
            mode.beginReaderModeLoad(for: url)
            XCTAssertFalse(mode.isPreparedReaderDocumentURLAnnouncement(for: url, intent: preparedIntent),
                "Canceled preparation cannot exempt a later same-URL selection")
            XCTAssertNil(mode.expectedSyntheticReaderLoaderURL)
            return
        }
        if distinctSameDocumentIntent {
            // A fresh native intent (for example A → B → A before semantic URL
            // publication) cannot inherit the synthetic intent's exemption.
            state.urlTransitionIntent = WebViewURLTransitionIntent(
                destinationURL: url, javaScriptBindingToken: binding
            )
            fixture.handler.onURLChanged(state: state)
            try await XCTUnwrap(fixture.taskManager.onURLChangedTask).value
            XCTAssertNotEqual(reader.currentSelectionID, originalSelection)
            XCTAssertFalse(selectionIsCurrent())
            XCTAssertEqual(callbackReader.committedCount, 3)
            XCTAssertEqual(publicURLCount, 1)
            return
        }
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: url, hasReaderContent: true))
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: UUID()
        ))
        let replacementNavigator = WebViewNavigator()
        mode.navigator = replacementNavigator
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation,
            navigator: replacementNavigator
        ))
        XCTAssertTrue(mode.isReaderModeLoading)

        let originatingNavigator = fixture.handler.navigator
        mode.navigator = originatingNavigator
        var logicalCompletions = [URL]()
        mode.readerModeLoadCompletionHandler = { logicalCompletions.append($0) }
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation,
            navigator: originatingNavigator, ownsDocument: { false }
        ))
        XCTAssertTrue(mode.isReaderModeLoading)

        var documentChecks = 0
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation,
            navigator: originatingNavigator, ownsDocument: {
                documentChecks += 1
                return documentChecks == 1
            }
        ))
        XCTAssertTrue(mode.isReaderModeLoading)
        XCTAssertTrue(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation, navigator: originatingNavigator,
            binding: binding, ownsDocument: { caller.currentJavaScriptBindingToken == binding }
        ))
        XCTAssertFalse(mode.isReaderModeLoading)
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation, navigator: originatingNavigator,
            binding: binding, ownsDocument: { caller.currentJavaScriptBindingToken == binding }
        ))
        caller.installBinding(
            ownedBy: UUID(), asyncCaller: { _, _, _, _ in .init(nil) },
            unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
        )
        let replacementBinding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        XCTAssertNotEqual(replacementBinding, binding)
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation, navigator: originatingNavigator,
            binding: binding, ownsDocument: { caller.currentJavaScriptBindingToken == binding }
        ))
        XCTAssertTrue(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation, navigator: originatingNavigator,
            binding: replacementBinding, ownsDocument: { caller.currentJavaScriptBindingToken == replacementBinding }
        ))
        XCTAssertEqual(logicalCompletions, [url])
        mode.beginReaderModeLoad(for: url)
        caller.installBinding(
            ownedBy: UUID(), asyncCaller: { _, _, _, _ in .init(nil) },
            unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
        )
        let replayBinding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        XCTAssertNotEqual(replayBinding, replacementBinding)
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation, navigator: originatingNavigator,
            binding: replayBinding, ownsDocument: { caller.currentJavaScriptBindingToken == replayBinding }
        ))
        XCTAssertTrue(mode.isReaderModeLoading)
        XCTAssertFalse(mode.isPreparedReaderDocumentURLAnnouncement(for: url, intent: preparedIntent),
            "Completed preparation cannot exempt a later same-URL selection")
    }


    func testSharedFontInjectionRejectsMountedCallerWithoutDocumentIdentity() async throws {
        let viewModel = ReaderModeViewModel()
        let caller = WebViewScriptCaller()
        let owner = UUID()
        var evaluations = 0
        caller.installBinding(
            ownedBy: owner,
            asyncCaller: { _, _, _, _ in
                evaluations += 1
                return .init(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil },
            documentGenerationProvider: { nil }
        )
        defer { _ = caller.clearBinding(ownedBy: owner) }
        XCTAssertTrue(caller.canEvaluateJavaScript)
        XCTAssertNil(caller.currentJavaScriptBindingToken)

        await viewModel.injectSharedFontIfNeeded(
            scriptCaller: caller,
            pageURL: URL(string: "ebook:///missing-document-identity.epub")!
        )
        XCTAssertEqual(evaluations, 0)
    }

    func testManagedFontInstallOrderRejectsLateEqualRevisionRequest() throws {
        let context = try XCTUnwrap(JSContext())
        let function = try XCTUnwrap(context.evaluateScript("""
            (priorSequence, requestSequence, sameDocument) => {
                const root = {};
                const prior = {
                    root: sameDocument ? root : {},
                    revision: '7',
                    requestSequence: String(priorSequence)
                };
                const fontRequestSequence = String(requestSequence);
                \(ReaderModeViewModel.managedFontInstallOrderGuard)
                return true;
            }
            """))

        XCTAssertTrue(function.call(withArguments: ["8", "9", true]).toBool())
        XCTAssertFalse(function.call(withArguments: ["9", "8", true]).toBool(),
            "A late request must not replace a newer asset when availability revisions match")
        XCTAssertTrue(function.call(withArguments: ["9", "8", false]).toBool(),
            "A replacement document owns a distinct installation sequence")
    }

    func testManagedFontRefreshReleasesFirstPaintOnlyForLoadedCurrentFace() throws {
        let context = try XCTUnwrap(JSContext())
        let result = try XCTUnwrap(context.evaluateScript("""
            (() => {
            const root = { dataset: { mnbFontFirstPaint: 'pending', mnbFontPending: '1', mnbFontReady: '0' } };
            const document = { documentElement: root };
            const Event = function(type) { this.type = type; };
            root.dispatchEvent = event => { root.lastEvent = event.type; };
            const release = (owns, faces) => {
                const ownsStyle = () => owns;
                const shouldRelease = \(ReaderModeViewModel.managedFontFirstPaintReleaseCondition);
                if (shouldRelease) { (\(releaseReaderFontFirstPaintJavaScript))(root); }
                return shouldRelease;
            };
            const loaded = release(true, [{ status: 'loaded' }]);
            const loadedState = root.dataset.mnbFontFirstPaint === 'revealed'
                && !root.dataset.mnbFontPending && root.dataset.mnbFontReady === '1'
                && root.lastEvent === 'manabi-reader-font-first-paint-settled';
            root.dataset.mnbFontFirstPaint = 'pending';
            root.dataset.mnbFontPending = '1';
            root.dataset.mnbFontReady = '0';
            const missing = release(true, []);
            const missingStayedPending = root.dataset.mnbFontFirstPaint === 'pending';
            const retired = release(false, [{ status: 'loaded' }]);
            return { loaded, loadedState, missing, missingStayedPending, retired,
                retiredStayedPending: root.dataset.mnbFontFirstPaint === 'pending' };
            })()
            """).toDictionary() as? [String: Any])
        XCTAssertEqual((result["loaded"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((result["loadedState"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((result["missing"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((result["missingStayedPending"] as? NSNumber)?.boolValue, true)
        XCTAssertEqual((result["retired"] as? NSNumber)?.boolValue, false)
        XCTAssertEqual((result["retiredStayedPending"] as? NSNumber)?.boolValue, true)
    }

    func testSharedFontInjectionCannotAdoptReplacementBinding() async throws {
        let viewModel = ReaderModeViewModel()
        let caller = WebViewScriptCaller()
        let firstOwner = UUID()
        caller.installBinding(
            ownedBy: firstOwner,
            asyncCaller: { _, _, _, _ in
                XCTFail("Retired binding must not execute")
                return .init(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        let retiredBinding = try XCTUnwrap(
            caller.currentJavaScriptBindingToken
        )
        _ = caller.clearBinding(ownedBy: firstOwner)

        let replacementOwner = UUID()
        let replacementEvaluation = expectation(
            description: "retired injection must not run on replacement binding"
        )
        replacementEvaluation.isInverted = true
        caller.installBinding(
            ownedBy: replacementOwner,
            asyncCaller: { _, _, _, _ in
                replacementEvaluation.fulfill()
                return .init(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        defer { _ = caller.clearBinding(ownedBy: replacementOwner) }

        await viewModel.injectSharedFontIfNeeded(
            scriptCaller: caller,
            pageURL: URL(string: "ebook:///binding-fence.epub")!,
            requiring: retiredBinding
        )

        await fulfillment(of: [replacementEvaluation], timeout: 0.05)
    }

    func testNavigationFinishedCannotSettleReplacementBindingAfterFontWait()
    async throws {
        let viewModel = ReaderModeViewModel()
        let caller = WebViewScriptCaller()
        let firstOwner = UUID()
        let fontEvaluationStarted = expectation(
            description: "original document font injection started"
        )
        let gate = ReaderCallbackGate()
        caller.installBinding(
            ownedBy: firstOwner,
            asyncCaller: { _, _, _, _ in
                fontEvaluationStarted.fulfill()
                await gate.wait()
                return .init(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )

        let url = URL(string: "ebook:///same-url-replacement.epub")!
        viewModel.beginReaderModeLoad(for: url)
        var state = WebViewState.empty
        state.pageURL = url

        let finish = Task { @MainActor in
            await viewModel.onNavigationFinished(
                newState: state,
                scriptCaller: caller
            )
        }
        await fulfillment(of: [fontEvaluationStarted], timeout: 1)

        _ = caller.clearBinding(ownedBy: firstOwner)
        let replacementOwner = UUID()
        caller.installBinding(
            ownedBy: replacementOwner,
            asyncCaller: { _, _, _, _ in .init(nil) },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        defer { _ = caller.clearBinding(ownedBy: replacementOwner) }

        await gate.release()
        await finish.value

        XCTAssertTrue(viewModel.isReaderModeLoading)
        XCTAssertTrue(viewModel.isReaderModeLoadPending(for: url))
    }

    func testPreservedDocumentFailureKeepsSettledURLLifecycleAvailable() async throws {
        let manager = NavigationTaskManager()
        var order: [String] = []

        manager.startOnNavigationCommitted {
            order.append("commit")
        }
        manager.startOnNavigationFinished {
            order.append("finish")
        }
        try await manager.onNavigationFinishedTask?.value

        manager.startOnNavigationFailed(preservingCommittedDocument: true) {
            order.append("recoverable-failure")
        }
        try await manager.onNavigationFailedTask?.value

        manager.startOnURLChanged {
            order.append("url")
        }
        try await manager.onURLChangedTask?.value

        XCTAssertEqual(order, ["commit", "finish", "recoverable-failure", "url"])
    }
}

#if os(iOS)
private typealias ReaderMountedPlatformView = UIView
#else
private typealias ReaderMountedPlatformView = NSView
#endif

@MainActor
private final class ReaderHistoryScheme: NSObject, WKURLSchemeHandler {
    var servesPDF = true

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        let pdf = servesPDF && url.path == "/book.pdf"
        let bytes: Data
        if pdf {
            let data = NSMutableData()
            var page = CGRect(x: 0, y: 0, width: 300, height: 400)
            guard let sink = CGDataConsumer(data: data as CFMutableData),
                  let context = CGContext(consumer: sink, mediaBox: &page, nil) else {
                return task.didFailWithError(URLError(.cannotDecodeContentData))
            }
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 20, y: 20, width: 20, height: 20))
            context.endPDFPage()
            context.closePDF()
            bytes = data as Data
        } else {
            bytes = Data("<html><body><a id='pdf' href='/book.pdf'>PDF</a></body></html>".utf8)
        }
        task.didReceive(URLResponse(url: url, mimeType: pdf ? "application/pdf" : "text/html",
                                    expectedContentLength: bytes.count, textEncodingName: pdf ? nil : "utf-8"))
        task.didReceive(bytes)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

@MainActor
private final class ReaderMountedSession: ObservableObject {
    @Published var store = WKWebsiteDataStore.nonPersistent()
    var callbackStores: [WKWebsiteDataStore] = []
    let history = ReaderHistoryScheme()
    let navigator: WebViewNavigator
    var committed: [URL] = []
    var pdfDocumentIDs = Set<UUID>()
    let content = ReaderContent()
    let reader = ReaderViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
    let mode = ReaderModeViewModel()
    let media = ReaderMediaPlayerViewModel()
    let files = ReaderFileManager()

    init() {
        let navigator = WebViewNavigator()
        navigator.shouldLoadFallbackOnAttach = false
        self.navigator = navigator
    }
}

private struct ReaderMountedSessionView: View {
    @ObservedObject var session: ReaderMountedSession

    var body: some View {
        ReaderWebView(obscuredInsets: nil, schemeHandlers: [(session.history, "readerhistory")])
            .readerWebViewDataStore(session.store)
            .readerNativeViewProvider(ReaderNativeViewProvider(
                canHandle: { _ in false }, makeView: { _ in nil },
                navigationEvent: { event, store in
                    if case let .committed(id, url, request, _, mime, _) = event, url.scheme == "readerhistory" {
                        XCTAssertTrue(store === session.store)
                        if url.path == "/book.pdf" {
                            XCTAssertEqual(request?.url, url)
                            XCTAssertEqual(mime, session.history.servesPDF ? "application/pdf" : "text/html")
                            if mime == "application/pdf" { session.pdfDocumentIDs.insert(id) }
                        } else if url.path == "/login.pdf" {
                            XCTAssertEqual(mime, "text/html")
                        }
                        session.committed.append(url)
                    }
                }
            ))
            .readerNavigationActionContextHandler { context in
                await MainActor.run {
                    guard context.action.request.url?.scheme == "https", context.action.request.url?.path == "/book.pdf" else { return nil }
                    session.callbackStores.append(context.websiteDataStore)
                    return .cancel
                }
            }
            .environment(\.webViewNavigator, session.navigator)
            .environmentObject(session.content)
            .environmentObject(session.reader)
            .environmentObject(session.reader.scriptCaller)
            .environmentObject(session.mode)
            .environmentObject(session.media)
            .environmentObject(session.files)
    }
}
