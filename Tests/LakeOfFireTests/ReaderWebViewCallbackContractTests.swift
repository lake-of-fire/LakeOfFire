import XCTest
import SwiftSoup
import JavaScriptCore
@preconcurrency import WebKit
#if os(iOS)
import UIKit
#endif
import SwiftUI
import Combine
import RealmSwift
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
    let html: Data
    let loaded: XCTestExpectation
    let pending: XCTestExpectation
    let ready: XCTestExpectation
    let receive: @Sendable (WebViewMessage) async -> Void
    let nativeIsReady: @MainActor () -> Bool
    private var reportedPending = false
    private var reportedReady = false
    private var messageTasks: [Task<Void, Never>] = []

    init(
        html: Data,
        loaded: XCTestExpectation,
        pending: XCTestExpectation,
        ready: XCTestExpectation,
        receive: @escaping @Sendable (WebViewMessage) async -> Void,
        nativeIsReady: @escaping @MainActor () -> Bool
    ) {
        self.html = html
        self.loaded = loaded
        self.pending = pending
        self.ready = ready
        self.receive = receive
        self.nativeIsReady = nativeIsReady
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url!
        // Exercise the real local-scheme injection with a deterministic system
        // font stylesheet. No bundled font file or network access is needed.
        let isStylesheet = url.path == "/manabi-fonts.css"
        let payload = isStylesheet ? Data("html { font-family: serif; }".utf8) : html
        urlSchemeTask.didReceive(URLResponse(
            url: url, mimeType: isStylesheet ? "text/css" : "text/html",
            expectedContentLength: payload.count, textEncodingName: "utf-8"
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
            frameInfo: message.frameInfo, uuid: UUID(), name: message.name, body: body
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
            reason: "page", requestOutcome: "pending"
        )
        model.state.pageURL = URL(string: "ebook://ebook/load/successor.epub")!
        XCTAssertFalse(model.ebookNativeMarkReadAvailable)
        XCTAssertFalse(model.ebookNativeMarkReadCanUnmark)
        XCTAssertFalse(model.ebookNativeMarkReadHasBeenAvailable)
        XCTAssertFalse(model.ebookNativeMarkReadIsBusy)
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
            html: html, loaded: loaded, pending: pending, ready: ready,
            receive: receive,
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
        webView.load(URLRequest(url: url))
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
            html: generated, loaded: loaded, pending: pending, ready: ready,
            receive: receive, nativeIsReady: { handler.readerViewModel.state.hasReaderRenderReady }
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
            if action == "dismiss" { media.closePlaybackPresentation() }
            if action == "select" { allowsPresentation = false }
            if action == "replace" { media.beginCommittedPlaybackLoad(at: url, navigator: navigator) }

            record.voiceAudioURLs.append(try XCTUnwrap(URL(string: "https://example.invalid/late.mp3")))
            try await media.onNavigationCommitted(content: record, newState: state, startsNewDocument: false)
            XCTAssertEqual(media.isMediaPlayerPresented, action == "continue", action)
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
        var preservedDocumentEvents = 0
        fixture.handler.onPreservedCommittedDocument = { _ in
            preservedDocumentEvents += 1
        }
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

        XCTAssertEqual(preservedDocumentEvents, 0)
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
        var callbackOrder: [String] = []
        fixture.handler.onPreservedCommittedDocument = { state in
            XCTAssertEqual(state.pageURL, url)
            callbackOrder.append("preserved")
        }
        fixture.handler.onNavigationFailed = { _ in
            callbackOrder.append("failure")
        }

        fixture.handler.onNavigationFailed(
            state: state,
            disposition: .preservedCommittedDocument
        )
        XCTAssertEqual(callbackOrder, ["preserved"])
        try await fixture.taskManager.onNavigationFailedTask?.value

        XCTAssertEqual(callbackOrder, ["preserved", "failure"])
        XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertTrue(fixture.readerModeViewModel.isReaderModeLoading)
        XCTAssertTrue(fixture.readerModeViewModel.isReaderModeLoadPending(for: url))
    }

    func testReentrantCommittedDocumentInvalidationRetiresDeferredFailure() async {
        let fixture = makeReaderWebViewHandlerFixture()
        let taskManager = fixture.taskManager
        var deferredFailure: Task<Void, Error>?
        var failureEvents = 0
        fixture.handler.onNavigationFailed = { _ in
            failureEvents += 1
        }
        fixture.handler.onPreservedCommittedDocument = { [weak handler = fixture.handler] state in
            deferredFailure = taskManager.onNavigationFailedTask
            handler?.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
        }

        fixture.handler.onNavigationFailed(state: .empty, disposition: .preservedCommittedDocument)

        XCTAssertNotNil(deferredFailure)
        XCTAssertNil(taskManager.onNavigationFailedTask)
        _ = await deferredFailure?.result
        _ = await taskManager.onNavigationFailedTask?.result
        XCTAssertEqual(failureEvents, 0)
    }

    func testWebContentProcessTerminationReleasesOwnedReaderRender() {
        let fixture = makeReaderWebViewHandlerFixture()
        var preservedDocumentEvents = 0
        fixture.handler.onPreservedCommittedDocument = { _ in
            preservedDocumentEvents += 1
        }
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

        XCTAssertEqual(preservedDocumentEvents, 0)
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

    private func verifyPreparedDocumentURLAnnouncement(
        supersededByUserNavigation: Bool, distinctSameDocumentIntent: Bool = false,
        cancelBeforeReadiness: Bool = false, distinctBeforePhysicalCommit: Bool = false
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
        mode.processHTMLBytes = { bytes, _ in
            await MainActor.run { generatedHTML = Data(bytes) }
            return bytes
        }
        defer {
            mode.processHTMLBytes = nil
            mode.readerPublicationDateLoader = nil
            withExtendedLifetime(realm) {}
        }
        mode.showReaderView(readerContent: reader, scriptCaller: caller)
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
        XCTAssertTrue(mode.handleRenderedReaderDocumentReady(
            pageURL: url, hasReaderContent: true, renderGeneration: generation
        ))
        XCTAssertFalse(mode.isReaderModeLoading)
        mode.beginReaderModeLoad(for: url)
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
