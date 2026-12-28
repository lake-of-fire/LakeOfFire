import CoreText
import XCTest
import SwiftSoup
@preconcurrency import WebKit
#if os(iOS)
import UIKit
#endif
import SwiftUI
import Combine
import RealmSwift
import BigSyncKit
import LakeKit
import LakeOfFireFiles
import WebKit
@testable import RealmSwiftGaps
@testable import SwiftUIWebView
@testable import LakeOfFireContent
@testable import LakeOfFireReader

private actor ReaderCallbackGate {
    private var isOpen = false
    private var hasEntered = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var entryWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilEntered() async {
        guard !hasEntered else { return }
        await withCheckedContinuation { continuation in
            entryWaiters.append(continuation)
        }
    }

    func wait() async {
        if !hasEntered {
            hasEntered = true
            let entryWaiters = entryWaiters
            self.entryWaiters.removeAll()
            entryWaiters.forEach { $0.resume() }
        }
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

private actor ReaderCallbackHTMLCapture {
    private var capturedBytes: [UInt8]?

    func store(_ bytes: [UInt8]) {
        capturedBytes = bytes
    }

    func value() -> [UInt8]? {
        capturedBytes
    }
}

@MainActor
private final class ReaderCallbackRenderTaskOwner {
    var renderTasks: [Task<Void, Never>] = []
    var waiters: [Task<Void, Never>] = []
}

private enum ReaderCallbackTestError: Error {
    case commitFailed
}

@MainActor
private final class ReaderOriginalReloadProbe: WKWebView {
    private(set) var reloadCount = 0

    override func reload() -> WKNavigation? {
        reloadCount += 1
        return nil
    }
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
    var committedStartsNewDocument: [Bool] = []

    override func onNavigationCommitted(
        content: any ReaderContentProtocol,
        newState: WebViewState,
        startsNewDocument: Bool
    ) async throws {
        committedContents.append(ObjectIdentifier(content))
        committedStartsNewDocument.append(startsNewDocument)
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

    var stylesheetCSS = "html { font-family: serif; }"
    var holdsStylesheets = false
    private var pendingStylesheets: [WKURLSchemeTask] = []
    var stylesheetFailuresRemaining = 0
    private(set) var stylesheetRequests: [URL] = []
    var onStylesheetRequest: ((URL) -> Void)?
    var onFontLoadPending: (() -> Void)?

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url!
        // Exercise the real local-scheme injection with a deterministic system
        // font stylesheet. No bundled font file or network access is needed.
        let isStylesheet = url.path == "/manabi-fonts.css"
        if isStylesheet {
            stylesheetRequests.append(url)
            if holdsStylesheets {
                pendingStylesheets.append(urlSchemeTask)
                onStylesheetRequest?(url)
                return
            }
            onStylesheetRequest?(url)
            if stylesheetFailuresRemaining > 0 {
                stylesheetFailuresRemaining -= 1
                urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
                return
            }
        }
        let payload = isStylesheet ? Data(stylesheetCSS.utf8) : html
        urlSchemeTask.didReceive(URLResponse(
            url: url, mimeType: isStylesheet ? "text/css" : "text/html",
            expectedContentLength: payload.count, textEncodingName: "utf-8"
        ))
        urlSchemeTask.didReceive(payload)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        pendingStylesheets.removeAll { ($0 as AnyObject) === (urlSchemeTask as AnyObject) }
    }

    func releaseStylesheets(failing: Bool = false) {
        let tasks = pendingStylesheets
        pendingStylesheets.removeAll()
        for task in tasks {
            if failing { task.didFailWithError(URLError(.resourceUnavailable)); continue }
            let payload = Data(stylesheetCSS.utf8)
            task.didReceive(URLResponse(url: task.request.url!, mimeType: "text/css",
                expectedContentLength: payload.count, textEncodingName: "utf-8"))
            task.didReceive(payload)
            task.didFinish()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded.fulfill()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any] else { return }
        if body["fontLoadPending"] as? Bool == true {
            onFontLoadPending?()
            return
        }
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
        pendingStylesheets.removeAll()
        messageTasks.forEach { $0.cancel() }
        messageTasks.removeAll()
    }
}

@MainActor
final class ReaderWebViewCallbackContractTests: XCTestCase {

    func testBookTurnAvailabilitySurvivesChromeChangesButNotDocumentReplacement() {
        let model = ReaderViewModel(realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
        model.setEbookPageTurnStyles(["slide", "unknown", "instant", "slide"])
        func update(hidden: Bool, left: Bool? = nil, right: Bool? = nil) {
            model.setEbookNativeOverlayState(
                percentLabel: "50%", navigationHidden: hidden, titleLocationLabel: "",
                titleLocationVisible: false, bookTitleLabel: "", pagesLeftLabel: "", source: "test",
                relocateBackEnabled: false, relocateForwardEnabled: false, canGoLeft: left, canGoRight: right
            )
        }
        update(hidden: false, left: true, right: false)
        update(hidden: true)
        XCTAssertTrue(model.ebookNativeOverlayCanGoLeft)
        XCTAssertFalse(model.ebookNativeOverlayCanGoRight)
        XCTAssertEqual(model.ebookPageTurnStyles, ["instant", "slide"])
        model.setEbookViewerLoadedProbeSummary(nil)
        XCTAssertFalse(model.ebookNativeOverlayCanGoLeft)
        XCTAssertTrue(model.ebookPageTurnStyles.isEmpty)
        update(hidden: false, left: false, right: true)
        XCTAssertTrue(model.ebookNativeOverlayCanGoRight)
        model.clearEbookNativeOverlayState(source: "replaced")
        XCTAssertFalse(model.ebookNativeOverlayCanGoRight)
    }

    func testFontFamilyChangeIsTransientMarkReadInvalidation() {
        XCTAssertTrue(ReaderViewModel.isTransientEbookNativeMarkReadInvalidationReason("invalidation:font-family-change"))
        XCTAssertTrue(ReaderViewModel.isTransientEbookNativeMarkReadInvalidationReason("invalidation:font-family-change-child"))
    }

    func testNonEBookNavigationProgressSetsBaselineAndLiveScrollControlsVisibility() throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let url = try XCTUnwrap(URL(string: "https://example.com/restoring-article"))
        var visibilityChanges: [Bool] = []
        let handlers = ReaderMessageHandlers(
            forceReaderModeWhenAvailable: false,
            scriptCaller: fixture.handler.scriptCaller,
            readerViewModel: fixture.handler.readerViewModel,
            readerModeViewModel: fixture.readerModeViewModel,
            readerContent: fixture.readerContent,
            navigator: fixture.handler.navigator,
            hideNavigationDueToScroll: Binding(
                get: { visibilityChanges.last ?? false },
                set: { visibilityChanges.append($0) }
            ),
            showOriginalWillBeginHandler: nil,
            navigationVisibilityWillChangeHandler: nil,
            colorScheme: .light
        )

        func apply(_ reason: String, _ fraction: Double) throws {
            let progress = try XCTUnwrap(FractionalCompletionMessage(body: [
                "fractionalCompletion": fraction,
                "cfi": "epubcfi(/6/2)",
                "reason": reason,
                "mainDocumentURL": url.absoluteString,
            ]))
            handlers.handleNavigationVisibility(for: progress)
        }

        try apply("navigation", 0.3)
        try apply("live-scroll", 0.3)
        XCTAssertTrue(visibilityChanges.isEmpty, "The initial live-scroll sample establishes a baseline")
        try apply("live-scroll", 0.6)
        try apply("live-scroll", 0.5)
        XCTAssertEqual(visibilityChanges, [true, false])
    }

    private func withSharedFontWebView(
        syntheticDocument: (url: URL, html: String)? = nil,
        fontAsset: SharedReaderFontAsset? = nil,
        readerFixture: (mode: ReaderModeViewModel, caller: WebViewScriptCaller)? = nil,
        _ operation: @MainActor (ReaderModeViewModel, WebViewScriptCaller, WKWebView, ReaderGeneratedReadinessFixture, URL) async throws -> Void
    ) async throws {
        let loaded = expectation(description: "Font test document loads")
        let fixture = ReaderGeneratedReadinessFixture(
            html: Data("<html><head></head><body>Readable fallback 日本語.</body></html>".utf8),
            loaded: loaded, pending: loaded, ready: loaded,
            receive: { _ in }, nativeIsReady: { false })
        let controller = WKUserContentController()
        controller.add(fixture, name: "readerDocState")
        var script = ReaderDocStateUserScript().userScript
        controller.addUserScript(script.webKitUserScript)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        if let fontAsset {
            let handler = InternalURLSchemeHandler()
            handler.sharedReaderFontAsset = fontAsset
            configuration.setURLSchemeHandler(handler, forURLScheme: "internal")
        } else {
            configuration.setURLSchemeHandler(fixture, forURLScheme: "internal")
        }
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 932), configuration: configuration)
        webView.navigationDelegate = fixture
#if os(iOS)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }, "Requires the native app-hosted test plan")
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
        let caller = readerFixture?.caller ?? WebViewScriptCaller()
        let bindingOwner = UUID()
        caller.installBinding(ownedBy: bindingOwner, asyncCaller: { source, arguments, frame, world in
            let result = try await webView.callAsyncJavaScript(source,
                arguments: arguments?.mapValues { $0 as Any } ?? [:], in: frame, contentWorld: world ?? .page)
            return .init(result)
        }, unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
        defer {
            _ = caller.clearBinding(ownedBy: bindingOwner)
            webView.stopLoading()
            webView.navigationDelegate = nil
            controller.removeScriptMessageHandler(forName: "readerDocState")
            fixture.stop()
#if os(iOS)
            webView.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
#endif
        }
        let url = syntheticDocument?.url ?? URL(string: "internal://local/snippet?key=font-revision-fixture")!
        let navigation: WKNavigation?
        if let syntheticDocument {
            navigation = webView.load(Data(syntheticDocument.html.utf8), mimeType: "text/html",
                                      characterEncodingName: "UTF-8", baseURL: url)
        } else {
            navigation = webView.load(URLRequest(url: url))
        }
        defer { withExtendedLifetime(navigation) {} }
        await fulfillment(of: [loaded], timeout: 10)
        try await operation(readerFixture?.mode ?? ReaderModeViewModel(), caller, webView, fixture, url)
    }

    private func awaitCurrentFontGate(_ webView: WKWebView) async throws {
        _ = try await webView.callAsyncJavaScript("""
            const installation = globalThis.manabiReaderFontStyleInstallation;
            await installation.stylesheet.ready;
            if (globalThis.manabiReaderFontStyleInstallation !== installation) throw new Error('Font gate owner replaced');
            const root = document.documentElement;
            if (root.dataset.mnbFontReady !== '1') {
                await new Promise((resolve, reject) => {
                    const timer = setTimeout(() => {
                        observer.disconnect();
                        reject(new Error('Timed out waiting for data-mnb-font-ready=1'));
                    }, 10000);
                    const observer = new MutationObserver(() => {
                        if (root.dataset.mnbFontReady === '1') {
                            clearTimeout(timer);
                            observer.disconnect();
                            resolve();
                        }
                    });
                    observer.observe(root, { attributes: true, attributeFilter: ['data-mnb-font-ready'] });
                });
            }
            return true;
            """, arguments: [:], in: nil, contentWorld: .page)
    }

    func testRestoredHTTPSReaderDocumentRendersSelectedRoutedFont() async throws {
        let horizontal = "YuKyokasho"
        let vertical = "YuKyokasho Yoko"
        // Use the actual downloadable faces on runtimes where Core Text has
        // them. A system Japanese collection exercises the same route offline.
        func installedFace(_ name: String, fallback: String) -> String {
            let font = CTFontCreateWithName(name as CFString, 17, nil)
            return CTFontCopyPostScriptName(font) as String == name ? name : fallback
        }
        let horizontalFace = installedFace("YuKyo-Medium", fallback: "HiraMinProN-W3")
        let verticalFace = installedFace("YuKyo_Yoko-Medium", fallback: "HiraMinProN-W6")
        XCTContext.runActivity(named: "Managed Japanese faces: \(horizontalFace), \(verticalFace)") { _ in }
        let asset = SharedReaderFontAsset(
            systemFontNames: [horizontal: horizontalFace, vertical: verticalFace],
            horizontalFamilyName: horizontal, verticalFamilyName: vertical,
            enablesRuntimeResourceDelivery: true
        )
        let url = try XCTUnwrap(URL(string: "https://example.invalid/saved-article"))
        let html = """
            <!doctype html>
            <html lang="ja" data-mnb-horizontal-font-family="Old Font" data-mnb-vertical-font-family="Old Font"
                  style="--mnb-content-font: system-ui; --mnb-content-vertical-font: system-ui;">
            <head><style>p { font-family: var(--mnb-content-font); }</style></head>
            <body style="--mnb-content-font: system-ui; --mnb-content-vertical-font: system-ui;">
            <p>日本語の文章を読みます。</p><canvas width="640" height="90"></canvas>
            </body></html>
            """
        let source = try XCTUnwrap(URL(string: "internal://local/?revision=\(sharedReaderFontRevisionPlaceholder)"))
        let css = try XCTUnwrap(sharedReaderFontFaceCSS(for: source, asset: asset))
            // The installed local face would hide a transport regression.
            .replacingOccurrences(of: ", local('\(horizontalFace)')", with: "")
        let acquireCSS = ReaderCallbackGate()
        let sourcePrepared = expectation(description: "Restored Reader document requests font CSS")
        let commitGate = ReaderCallbackGate()
        let commitEntered = expectation(description: "Physical Reader commit entered the semantic callback")
        let fixture = makeReaderWebViewHandlerFixture()
        let callbackReader = ReaderCallbackViewModel(
            realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
        )
        fixture.handler.readerViewModel = callbackReader
        fixture.handler.readerMediaPlayerViewModel = ReaderCallbackMediaViewModel(readAloudController: ReaderReadAloudController())
        callbackReader.beforeCommitReturns = {
            commitEntered.fulfill()
            await commitGate.wait()
        }
        let reader = fixture.readerContent
        let (realm, row) = try cachedHistoryRecord(url: url, in: makeReaderHTMLRenderingRealm())
        try realm.write {
            row.html = html
            row.isReaderModeByDefault = true
            row.rssContainsFullContent = true
        }
        defer { withExtendedLifetime(realm) {} }
        reader.pageURL = url
        reader.content = row
        let mode = fixture.readerModeViewModel
        let navigator = fixture.handler.navigator
        mode.navigator = navigator
        mode.readerPublicationDateLoader = { _ in nil }
        mode.readabilityContent = "<html><body><div id='reader-content'><p>Saved article.</p></div></body></html>"
        // Preserve the production renderer's dispatch and generation, using the
        // stale inline styles above as the final HTML sent to WebKit.
        mode.processHTMLBytes = { _, _ in Array(html.utf8) }
        mode.showReaderView(readerContent: reader, scriptCaller: fixture.handler.scriptCaller)
        await mode.waitForReaderModeRender(for: url)
        let generationString = try XCTUnwrap(mode.currentRenderGenerationDescription(for: url))
        let generation = try XCTUnwrap(UUID(uuidString: generationString))
        XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)

        try await withSharedFontWebView(
            syntheticDocument: (url, html), fontAsset: asset,
            readerFixture: (mode, fixture.handler.scriptCaller)
        ) { mode, _, webView, _, _ in
            mode.sharedReaderFontAsset = asset
            mode.readerFontFamilyName = "Old Font"
            mode.sharedFontCSSBase64Provider = {
                sourcePrepared.fulfill()
                await acquireCSS.wait()
                return Data(css.utf8).base64EncodedString()
            }
            var state = WebViewState.empty
            state.pageURL = url
            fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
            fixture.handler.onNavigationCommitted(state: state)
            await fulfillment(of: [commitEntered], timeout: 5)
            XCTAssertTrue(mode.handleRenderedReaderDocumentReady(pageURL: url, hasReaderContent: true,
                                                                  renderGeneration: generation, navigator: navigator))
            XCTAssertNil(mode.expectedSyntheticReaderLoaderURL)
            await commitGate.release()
            await fulfillment(of: [sourcePrepared], timeout: 5)
            mode.readerFontFamilyName = horizontal
            await acquireCSS.release()
            try await XCTUnwrap(fixture.taskManager.onNavigationCommittedTask).value
            let result: Any?
            do {
                result = try await webView.callAsyncJavaScript("""
                const sheet = globalThis.manabiReaderFontStyleInstallation?.stylesheet;
                const sheetState = sheet ? await sheet.ready : 'missing';
                const text = document.querySelector('p');
                const canvas = document.querySelector('canvas');
                const context = canvas.getContext('2d');
                const stack = getComputedStyle(text).fontFamily;
                const expected = '"' + alias + '"';
                const raster = family => {
                    context.clearRect(0, 0, canvas.width, canvas.height);
                    context.font = '42px ' + family;
                    context.fillText(text.textContent, 8, 56);
                    return canvas.toDataURL();
                };
                let faces = [];
                let fontError = '';
                try { faces = await document.fonts.load('42px ' + expected, text.textContent); }
                catch (error) { fontError = String(error); }
                return {
                    base: document.baseURI,
                    href: document.getElementById('mnb-custom-fonts-inline')?.href || '',
                    sheetState,
                    fontError,
                    horizontal: document.body.style.getPropertyValue('--mnb-content-font'),
                    vertical: document.body.style.getPropertyValue('--mnb-content-vertical-font'),
                    loaded: faces.length === 1 && faces[0].status === 'loaded',
                    drawsSelectedGlyphs: raster(stack) === raster(expected),
                    differsFromFallback: raster(stack) !== raster('system-ui')
                };
                """, arguments: ["alias": asset.cssFontFaceFamilyName(for: horizontal)], in: nil, contentWorld: .page)
            } catch {
                XCTFail("Could not inspect the final HTTPS Reader document: \(error as NSError)")
                return
            }
            let checks = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(checks["base"] as? String, url.absoluteString)
            XCTAssertTrue((checks["href"] as? String)?.hasPrefix("blob:") == true)
            XCTAssertEqual(checks["sheetState"] as? String, "loaded")
            XCTAssertEqual(checks["fontError"] as? String, "")
            let directionalStacks = ["horizontal": horizontal, "vertical": vertical]
            for (direction, family) in directionalStacks {
                let expected = "\(asset.cssFontFamilyList(for: family)), system-ui"
                XCTAssertEqual((checks[direction] as? String)?.replacingOccurrences(of: "\"", with: "'"), expected)
            }
            for key in ["loaded", "drawsSelectedGlyphs", "differsFromFallback"] {
                XCTAssertEqual(checks[key] as? Bool, true, key)
            }
        }
    }

    func testRestoredHTTPSReaderDocumentDoesNotFlashFallbackBeforeSelectedRoutedFont() async throws {
        try await exerciseRestoredHTTPSReaderFontFirstPaint(stallsProviderPastDeadline: false)
    }

    func testStalledReaderFontProviderRevealsFallbackAndLateRefreshDoesNotRehide() async throws {
        try await exerciseRestoredHTTPSReaderFontFirstPaint(stallsProviderPastDeadline: true)
    }

    private func exerciseRestoredHTTPSReaderFontFirstPaint(stallsProviderPastDeadline: Bool) async throws {
        let horizontal = "YuKyokasho"
        let vertical = "YuKyokasho Yoko"
        // Use the actual downloadable faces on runtimes where Core Text has
        // them. A system Japanese collection exercises the same route offline.
        func installedFace(_ name: String, fallback: String) -> String {
            let font = CTFontCreateWithName(name as CFString, 17, nil)
            return CTFontCopyPostScriptName(font) as String == name ? name : fallback
        }
        let horizontalFace = installedFace("YuKyo-Medium", fallback: "HiraMinProN-W3")
        let verticalFace = installedFace("YuKyo_Yoko-Medium", fallback: "HiraMinProN-W6")
        XCTContext.runActivity(named: "Managed Japanese faces: \(horizontalFace), \(verticalFace)") { _ in }
        let asset = SharedReaderFontAsset(
            systemFontNames: [horizontal: horizontalFace, vertical: verticalFace],
            horizontalFamilyName: horizontal, verticalFamilyName: vertical,
            enablesRuntimeResourceDelivery: true
        )
        let url = try XCTUnwrap(URL(string: "https://example.invalid/saved-article"))
        let html = """
            <!doctype html>
            <html lang="ja" data-mnb-horizontal-font-family="Old Font" data-mnb-vertical-font-family="Old Font"
                  style="--mnb-content-font: system-ui; --mnb-content-vertical-font: system-ui;">
            <body style="--mnb-content-font: system-ui; --mnb-content-vertical-font: system-ui;">
            <div id="reader-content"><p style="font-family: var(--mnb-content-font, -webkit-standard)">日本語の文章を読みます。</p></div>
            </body></html>
            """
        let source = try XCTUnwrap(URL(string: "internal://local/?revision=\(sharedReaderFontRevisionPlaceholder)"))
        let css = try XCTUnwrap(sharedReaderFontFaceCSS(for: source, asset: asset))
            // The installed local face would hide a transport regression.
            .replacingOccurrences(of: ", local('\(horizontalFace)')", with: "")
        let acquireCSS = ReaderCallbackGate()
        let sourcePrepared = ReaderCallbackGate()
        let fixture = makeReaderWebViewHandlerFixture()
        let callbackReader = ReaderCallbackViewModel(
            realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
        )
        fixture.handler.readerViewModel = callbackReader
        fixture.handler.readerMediaPlayerViewModel = ReaderCallbackMediaViewModel(readAloudController: ReaderReadAloudController())
        let reader = fixture.readerContent
        let (realm, row) = try cachedHistoryRecord(url: url, in: makeReaderHTMLRenderingRealm())
        try realm.write {
            row.html = html
            row.isReaderModeByDefault = true
            row.rssContainsFullContent = true
        }
        defer { withExtendedLifetime(realm) {} }
        reader.pageURL = url
        reader.content = row
        reader.isRenderingReaderHTML = true
        let mode = fixture.readerModeViewModel
        let navigator = fixture.handler.navigator
        mode.navigator = navigator
        mode.readerPublicationDateLoader = { _ in nil }
        mode.sharedReaderFontAsset = asset
        mode.readerFontFamilyName = horizontal
        mode.readabilityContent = html
        var revision: UInt64 = 1
        mode.readerFontAvailabilityRevisionProvider = { revision }
        mode.sharedFontCSSBase64Provider = {
            await sourcePrepared.release()
            await acquireCSS.wait()
            return Data(css.utf8).base64EncodedString()
        }
        let generatedHTMLCapture = ReaderCallbackHTMLCapture()
        mode.processHTMLBytes = { bytes, _ in
            await generatedHTMLCapture.store(bytes)
            return bytes
        }
        mode.showReaderView(readerContent: reader, scriptCaller: fixture.handler.scriptCaller)
        await mode.waitForReaderModeRender(for: url)
        let generatedHTMLBytes = await generatedHTMLCapture.value()
        let generatedHTML = String(decoding: try XCTUnwrap(generatedHTMLBytes), as: UTF8.self)
        XCTAssertTrue(generatedHTML.contains("reader-content"), "The captured generated document must contain its canonical Reader article")
        let generationString = try XCTUnwrap(mode.currentRenderGenerationDescription(for: url))
        let generation = try XCTUnwrap(UUID(uuidString: generationString))
        XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, url.absoluteString)
        try await withSharedFontWebView(
            syntheticDocument: (url, generatedHTML), fontAsset: asset,
            readerFixture: (mode, fixture.handler.scriptCaller)
        ) { mode, _, webView, _, _ in
            var state = WebViewState.empty
            state.pageURL = url
            fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
            XCTAssertTrue(mode.handleRenderedReaderDocumentReady(pageURL: url, hasReaderContent: true,
                                                                  renderGeneration: generation, navigator: navigator))
            XCTAssertNil(mode.expectedSyntheticReaderLoaderURL)
            fixture.handler.onNavigationCommitted(state: state)
            await sourcePrepared.wait()

            func captureVisibleRaster() async throws -> [String: Any] {
                let value = try await webView.callAsyncJavaScript("""
                // Headless macOS WKWebViews without an NSWindow have no display link,
                // so requestAnimationFrame may never fire; bound the flush with a short timer.
                await new Promise(resolve => {
                    let settled = false;
                    const finish = () => {
                        if (settled) return;
                        settled = true;
                        clearTimeout(timer);
                        void document.documentElement.offsetHeight;
                        resolve();
                    };
                    const timer = setTimeout(finish, 100);
                    requestAnimationFrame(() => requestAnimationFrame(finish));
                });
                const text = document.querySelector('p');
                let canvas = document.querySelector('canvas');
                if (!canvas) {
                    canvas = document.createElement('canvas');
                    canvas.width = 640;
                    canvas.height = 90;
                    document.body.append(canvas);
                }
                const context = canvas.getContext('2d');
                const stack = getComputedStyle(text).fontFamily;
                const raster = family => {
                    context.clearRect(0, 0, canvas.width, canvas.height);
                    context.font = '42px ' + family;
                    context.fillText(text.textContent, 8, 56);
                    return context.getImageData(0, 0, canvas.width, canvas.height).data;
                };
                const actualRaster = raster(stack);
                const systemFallbackRaster = raster('system-ui');
                const standardFallbackRaster = raster('-webkit-standard');
                const equalsRaster = (left, right) => {
                    if (left.length !== right.length) return false;
                    for (let index = 0; index < left.length; index++) {
                        if (left[index] !== right[index]) return false;
                    }
                    return true;
                };
                const rect = text.getBoundingClientRect();
                let visible = true;
                for (let node = text; node && node.nodeType === 1; node = node.parentElement) {
                    const ancestorStyle = getComputedStyle(node);
                    if (ancestorStyle.display === 'none' || ancestorStyle.visibility === 'hidden'
                        || Number(ancestorStyle.opacity) <= 0) {
                        visible = false;
                        break;
                    }
                }
                return {
                    visible: visible && rect.width > 0 && rect.height > 0,
                    stack,
                    matchesFallback: equalsRaster(actualRaster, systemFallbackRaster),
                    matchesStandardFallback: equalsRaster(actualRaster, standardFallbackRaster),
                    fontPending: document.documentElement.dataset.mnbFontPending === '1',
                    renderReady: document.documentElement.dataset.mnbReaderRenderReady === '1'
                };
                """, arguments: [:], in: nil, contentWorld: .page)
                return try XCTUnwrap(value as? [String: Any])
            }

            let firstPaint = try await captureVisibleRaster()
            try await Task.sleep(nanoseconds: 500_000_000)
            let heldProviderPaint = try await captureVisibleRaster()
            XCTAssertFalse(firstPaint["visible"] as? Bool ?? true, "The initial paint remains withheld until the selected face loads")
            XCTAssertFalse(heldProviderPaint["visible"] as? Bool ?? true, "A stalled provider must not reveal fallback before its deadline")
            if stallsProviderPastDeadline {
                try await Task.sleep(nanoseconds: 1_200_000_000)
                let deadlinePaint = try await captureVisibleRaster()
                XCTAssertTrue(deadlinePaint["visible"] as? Bool == true, "The document deadline must reveal readable fallback")
                XCTAssertTrue(
                    deadlinePaint["matchesFallback"] as? Bool == true
                        || deadlinePaint["matchesStandardFallback"] as? Bool == true,
                    "The document deadline must reveal readable system fallback glyphs"
                )
                XCTAssertFalse(deadlinePaint["fontPending"] as? Bool ?? true)
                XCTAssertTrue(deadlinePaint["renderReady"] as? Bool == true)
            }
            let nativeReadyBeforeFontDelivery = !mode.isReaderModeLoading
                && !mode.isReaderModeLoadPending(for: url)
            await acquireCSS.release()
            try await XCTUnwrap(fixture.taskManager.onNavigationCommittedTask).value
            // Sample immediately after the native provider resumes. This does
            // not call document.fonts.load before measuring the first reveal.
            let releasedPaint = try await captureVisibleRaster()
            XCTAssertTrue(releasedPaint["visible"] as? Bool == true)
            XCTAssertFalse(
                releasedPaint["matchesFallback"] as? Bool ?? true,
                "The first visible article paint must use selected glyphs; stack=\(releasedPaint["stack"] as? String ?? "missing"), fontPending=\(releasedPaint["fontPending"] as? Bool ?? false), renderReady=\(releasedPaint["renderReady"] as? Bool ?? false)"
            )

            if stallsProviderPastDeadline {
                let lateProviderStarted = expectation(description: "Late font refresh starts after fallback reveal")
                let lateProviderGate = ReaderCallbackGate()
                revision = 2
                mode.sharedFontCSSBase64Provider = {
                    lateProviderStarted.fulfill()
                    await lateProviderGate.wait()
                    return Data(css.utf8).base64EncodedString()
                }
                let lateRefresh = Task { @MainActor in
                    await mode.refreshManagedFontsInSyntheticReaderDocument(
                        scriptCaller: fixture.handler.scriptCaller, pageURL: url
                    )
                }
                await fulfillment(of: [lateProviderStarted], timeout: 5)
                let lateRefreshPaint = try await captureVisibleRaster()
                XCTAssertTrue(lateRefreshPaint["visible"] as? Bool == true, "A late font refresh must not re-hide the revealed article")
                await lateProviderGate.release()
                await lateRefresh.value
                let settledRefreshPaint = try await captureVisibleRaster()
                XCTAssertTrue(settledRefreshPaint["visible"] as? Bool == true)
            }
            let result: Any?
            do {
                result = try await webView.callAsyncJavaScript("""
                const sheet = globalThis.manabiReaderFontStyleInstallation?.stylesheet;
                const sheetState = sheet ? await sheet.ready : 'missing';
                const text = document.querySelector('p');
                let canvas = document.querySelector('canvas');
                if (!canvas) {
                    canvas = document.createElement('canvas');
                    canvas.width = 640;
                    canvas.height = 90;
                    document.body.append(canvas);
                }
                const context = canvas.getContext('2d');
                const stack = getComputedStyle(text).fontFamily;
                const expected = '"' + alias + '"';
                const raster = family => {
                    context.clearRect(0, 0, canvas.width, canvas.height);
                    context.font = '42px ' + family;
                    context.fillText(text.textContent, 8, 56);
                    return context.getImageData(0, 0, canvas.width, canvas.height).data;
                };
                const equalRaster = (left, right) => {
                    if (left.length !== right.length) return false;
                    for (let index = 0; index < left.length; index++) {
                        if (left[index] !== right[index]) return false;
                    }
                    return true;
                };
                let faces = [];
                let fontError = '';
                try { faces = await document.fonts.load('42px ' + expected, text.textContent); }
                catch (error) { fontError = String(error); }
                const selectedRaster = raster(stack);
                const expectedRaster = raster(expected);
                const fallbackRaster = raster('system-ui');
                return {
                    base: document.baseURI,
                    href: document.getElementById('mnb-custom-fonts-inline')?.href || '',
                    sheetState,
                    fontError,
                    horizontal: document.body.style.getPropertyValue('--mnb-content-font'),
                    vertical: document.body.style.getPropertyValue('--mnb-content-vertical-font'),
                    loaded: faces.length === 1 && faces[0].status === 'loaded',
                    drawsSelectedGlyphs: equalRaster(selectedRaster, expectedRaster),
                    differsFromFallback: !equalRaster(selectedRaster, fallbackRaster)
                };
                """, arguments: ["alias": asset.cssFontFaceFamilyName(for: horizontal)], in: nil, contentWorld: .page)
            } catch {
                XCTFail("Could not inspect the final HTTPS Reader document: \(error as NSError)")
                return
            }
            let checks = try XCTUnwrap(result as? [String: Any])
            XCTAssertEqual(checks["base"] as? String, url.absoluteString)
            XCTAssertTrue((checks["href"] as? String)?.hasPrefix("blob:") == true)
            XCTAssertEqual(checks["sheetState"] as? String, "loaded")
            XCTAssertEqual(checks["fontError"] as? String, "")
            let directionalStacks = ["horizontal": horizontal, "vertical": vertical]
            for (direction, family) in directionalStacks {
                let expected = "\(asset.cssFontFamilyList(for: family)), system-ui"
                XCTAssertEqual((checks[direction] as? String)?.replacingOccurrences(of: "\"", with: "'"), expected)
            }
            for key in ["loaded", "drawsSelectedGlyphs", "differsFromFallback"] {
                XCTAssertEqual(checks[key] as? Bool, true, key)
            }
            let firstVisibleFallback = (firstPaint["visible"] as? Bool == true)
                && (firstPaint["matchesFallback"] as? Bool == true)
            let heldVisibleFallback = (heldProviderPaint["visible"] as? Bool == true)
                && (heldProviderPaint["matchesFallback"] as? Bool == true)
            let flashObserved = (firstVisibleFallback || heldVisibleFallback)
                && (checks["drawsSelectedGlyphs"] as? Bool == true)
                && (checks["differsFromFallback"] as? Bool == true)
                && (heldProviderPaint["fontPending"] as? Bool != true)
            let firstFontPending = firstPaint["fontPending"] as? Bool ?? false
            let heldFontPending = heldProviderPaint["fontPending"] as? Bool ?? false
            let firstRenderReady = firstPaint["renderReady"] as? Bool ?? false
            let heldRenderReady = heldProviderPaint["renderReady"] as? Bool ?? false
            XCTAssertFalse(
                flashObserved,
                "Visible HTTPS fallback preceded selected Japanese glyphs; firstFallback=\(firstVisibleFallback), heldFallback=\(heldVisibleFallback), firstFontPending=\(firstFontPending), heldFontPending=\(heldFontPending), firstRenderReady=\(firstRenderReady), heldRenderReady=\(heldRenderReady), nativeReady=\(nativeReadyBeforeFontDelivery)"
            )
        }
    }

    func testSharedFontInjectionRetriesFailedStylesheetWithCurrentRevisionAndRejectsDowngrade() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, url in
            var revision: UInt64 = 7
            mode.readerFontAvailabilityRevisionProvider = { revision }
            fixture.stylesheetFailuresRemaining = 1
            let firstRequest = self.expectation(description: "Initial font stylesheet requested")
            let refreshRequest = self.expectation(description: "Available font revision requests a fresh stylesheet")
            fixture.onStylesheetRequest = { requestedURL in
                let requestedRevision = URLComponents(url: requestedURL, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "revision" })?.value
                if requestedRevision == "7" { firstRequest.fulfill() }
                if requestedRevision == "8" { refreshRequest.fulfill() }
            }
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            await self.fulfillment(of: [firstRequest], timeout: 5)
            try await self.awaitCurrentFontGate(webView)
            fixture.holdsStylesheets = true
            revision = 8
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            await self.fulfillment(of: [refreshRequest], timeout: 5)
            let readableDuringRefresh = try await webView.evaluateJavaScript("""
                globalThis.manabiReaderFontStyleInstallation.stylesheet.state === 'pending'
                    && document.documentElement.dataset.mnbFontPending !== '1'
                    && document.documentElement.dataset.mnbFontReady === '1'
                """)
            XCTAssertEqual(readableDuringRefresh as? Bool, true)
            fixture.releaseStylesheets()
            try await self.awaitCurrentFontGate(webView)
            revision = 0
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            let href = try await webView.evaluateJavaScript("document.getElementById('mnb-custom-fonts-inline').href") as? String
            let stylesheetURL = try XCTUnwrap(href.flatMap(URL.init(string:)))
            XCTAssertEqual(URLComponents(url: stylesheetURL, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "revision" })?.value, "8")
            let retainedRevision = try await webView.evaluateJavaScript("globalThis.manabiReaderFontAvailabilityRevision")
            XCTAssertEqual(retainedRevision as? String, "8")
            let styleRevision = try await webView.evaluateJavaScript("document.getElementById('mnb-custom-fonts-inline').dataset.mnbFontRevision")
            XCTAssertEqual(styleRevision as? String, "8")
        }
    }

    func testSharedFontGateWaitsForStylesheetBeforeRequestingFontsAndReusesLoadedSheet() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, url in
            _ = try await webView.evaluateJavaScript("""
                window.__fontLoadCalls = 0;
                Object.defineProperty(document, 'fonts', { configurable: true, value: {
                    ready: Promise.resolve(),
                    load: () => { window.__fontLoadCalls++; return Promise.resolve([]); }
                }});
                null;
                """)
            fixture.holdsStylesheets = true
            let requested = self.expectation(description: "Stylesheet request is suspended")
            fixture.onStylesheetRequest = { _ in requested.fulfill() }
            let injection = Task { @MainActor in
                await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            }
            defer { injection.cancel() }
            await self.fulfillment(of: [requested], timeout: 2)
            let callsBeforeCSS = try await webView.evaluateJavaScript("window.__fontLoadCalls")
            XCTAssertEqual(callsBeforeCSS as? Int, 0)
            let stateBeforeCSS = try await webView.evaluateJavaScript("globalThis.manabiReaderFontStyleInstallation.stylesheet.state")
            XCTAssertEqual(stateBeforeCSS as? String, "pending")
            fixture.releaseStylesheets()
            try await self.awaitCurrentFontGate(webView)
            let callsAfterCSS = try await webView.evaluateJavaScript("window.__fontLoadCalls")
            XCTAssertEqual(callsAfterCSS as? Int, 1)
            let stateAfterCSS = try await webView.evaluateJavaScript("globalThis.manabiReaderFontStyleInstallation.stylesheet.state")
            XCTAssertEqual(stateAfterCSS as? String, "loaded")
            fixture.onStylesheetRequest = nil
            let requestCount = fixture.stylesheetRequests.count
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            XCTAssertEqual(fixture.stylesheetRequests.count, requestCount)
            let reusedState = try await webView.evaluateJavaScript("globalThis.manabiReaderFontStyleInstallation.stylesheet.state")
            XCTAssertEqual(reusedState as? String, "loaded")
        }
    }

    func testBlobFontInjectionRefreshesUnchangedCSSForNewAvailabilityRevision() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, _ in
            _ = try await webView.evaluateJavaScript("""
                window.__lateFontBlobCount = 0;
                window.__lateFontBlobs = [];
                URL.createObjectURL = blob => {
                    window.__lateFontBlobs.push(blob);
                    return 'internal://local/manabi-fonts.css?late=' + (++window.__lateFontBlobCount);
                };
                URL.revokeObjectURL = () => {};
                null;
                """)
            // Exercise real CSS FontFaces. The missing local face deterministically
            // enters error; a revision must create another face even with identical CSS.
            fixture.stylesheetCSS = "@font-face { font-family: 'YuKyokasho'; src: local('__ManabiMissingLateFont__'); }"
            let css = fixture.stylesheetCSS + "\n@font-face { font-family: 'Routed Test'; src: url('internal://local/manabi-fonts/system-test?revision=\(sharedReaderFontRevisionPlaceholder)'); }"
            mode.sharedFontCSSBase64Provider = { Data(css.utf8).base64EncodedString() }
            var revision: UInt64 = 1
            mode.readerFontAvailabilityRevisionProvider = { revision }
            let sourceURL = URL(string: "https://example.invalid/late-font")!
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            try await self.awaitCurrentFontGate(webView)
            let failed = try await webView.callAsyncJavaScript("""
                try { await document.fonts.load("1em 'YuKyokasho'"); } catch (_) {}
                window.__failedLateFace = Array.from(document.fonts).find(face => face.family.includes('YuKyokasho'));
                window.__lateFontReceipt = globalThis.manabiReaderFontStyleInstallation.stylesheet;
                return window.__failedLateFace?.status;
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(failed as? String, "error")
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            try await self.awaitCurrentFontGate(webView)
            let reused = try await webView.evaluateJavaScript("window.__lateFontReceipt === globalThis.manabiReaderFontStyleInstallation.stylesheet && window.__lateFontBlobCount === 1")
            XCTAssertEqual(reused as? Bool, true)
            fixture.holdsStylesheets = true
            revision = 2
            let requested = self.expectation(description: "New availability reparses unchanged blob CSS")
            fixture.onStylesheetRequest = { _ in requested.fulfill() }
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            await self.fulfillment(of: [requested], timeout: 2)
            let readableDuringRefresh = try await webView.evaluateJavaScript("""
                globalThis.manabiReaderFontStyleInstallation.stylesheet.state === 'pending'
                    && document.documentElement.dataset.mnbFontPending !== '1'
                    && document.documentElement.dataset.mnbFontReady === '1'
                """)
            XCTAssertEqual(readableDuringRefresh as? Bool, true)
            fixture.releaseStylesheets()
            try await self.awaitCurrentFontGate(webView)
            let refreshed = try await webView.evaluateJavaScript("Array.from(document.fonts).some(face => face.family.includes('YuKyokasho') && face !== window.__failedLateFace) && document.getElementById('mnb-custom-fonts-inline').dataset.mnbFontRevision === '2' && window.__lateFontBlobCount === 2")
            XCTAssertEqual(refreshed as? Bool, true)
            let resourceURLs = try await webView.callAsyncJavaScript("""
                return await Promise.all(window.__lateFontBlobs.map(async blob => {
                    const css = await blob.text();
                    const match = css.match(new RegExp("internal://local/manabi-fonts/system-test[?]revision=[0-9]+"));
                    return match?.[0];
                }));
                """, arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(resourceURLs as? [String], [
                "internal://local/manabi-fonts/system-test?revision=1",
                "internal://local/manabi-fonts/system-test?revision=2",
            ])
            fixture.onStylesheetRequest = nil
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            try await self.awaitCurrentFontGate(webView)
            let stable = try await webView.evaluateJavaScript("window.__lateFontBlobCount")
            XCTAssertEqual(stable as? Int, 2)
        }
    }

    func testOlderFontRequestCannotDisplacePendingNewerSource() async throws {
        try await withSharedFontWebView { mode, caller, webView, _, _ in
            let url = try XCTUnwrap(URL(string: "https://example.invalid/saved-article"))
            let gate = ReaderCallbackGate()
            let entered = self.expectation(description: "Preparing revision 8")
            mode.readerFontAvailabilityRevisionProvider = { 8 }
            mode.sharedFontCSSBase64Provider = {
                entered.fulfill()
                await gate.wait()
                return Data("html { color: inherit; }".utf8).base64EncodedString()
            }
            let newest = Task { @MainActor in
                await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            }
            await self.fulfillment(of: [entered], timeout: 5)
            mode.readerFontAvailabilityRevisionProvider = { 7 }
            mode.sharedFontCSSBase64Provider = {
                XCTFail("The older request displaced a pending revision")
                return nil
            }
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            await gate.release()
            await newest.value
            let revision = try await webView.evaluateJavaScript("globalThis.manabiReaderFontAvailabilityRevision")
            XCTAssertEqual(revision as? String, "8")
        }
    }

    func testAbandonedFontSourceSettlesAndPreservesInstalledStylesheet() async throws {
        try await withSharedFontWebView { mode, caller, webView, _, _ in
            let url = try XCTUnwrap(URL(string: "https://example.invalid/saved-article"))
            mode.sharedFontCSSBase64Provider = { Data("html { color: inherit; }".utf8).base64EncodedString() }
            mode.readerFontAvailabilityRevisionProvider = { 1 }
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url)
            try await awaitCurrentFontGate(webView)

            for cancelTask in [true, false] {
                let preparing = self.expectation(description: "The replacement font source is preparing")
                let gate = ReaderCallbackGate()
                mode.sharedFontCSSBase64Provider = {
                    await gate.wait()
                    return Data("html { color: black; }".utf8).base64EncodedString()
                }
                let refresh = Task { @MainActor in
                    await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url) {
                        preparing.fulfill()
                    }
                }
                await self.fulfillment(of: [preparing], timeout: 5)
                do {
                    _ = try await webView.callAsyncJavaScript("""
                        window.__pendingFontSource = globalThis.manabiReaderFontStyleInstallation.stylesheet;
                        if (!cancelTask) globalThis.manabiReaderFontAvailabilityRevision = '2';
                        return window.__pendingFontSource.state;
                        """, arguments: ["cancelTask": cancelTask], in: nil, contentWorld: .page)
                } catch {
                    await gate.release()
                    await refresh.value
                    throw error
                }
                if cancelTask { refresh.cancel() }
                await gate.release()
                await refresh.value
                let restored = try await webView.evaluateJavaScript("""
                    window.__pendingFontSource.state === 'failed'
                        && globalThis.manabiReaderFontStyleInstallation.stylesheet === window.__pendingFontSource.previousStylesheet
                        && globalThis.manabiReaderFontStyleInstallation.stylesheet.state === 'loaded'
                    """)
                XCTAssertEqual(restored as? Bool, true, cancelTask ? "Canceled task" : "Superseded revision")
            }
        }
    }

    func testMissingBlobProviderReleasesSourceWaitAndPreservesExistingSheet() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, _ in
            let sourceURL = URL(string: "https://example.invalid/blob-font-fallback")!
            mode.sharedFontCSSBase64Provider = { nil }
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            let missing = try await webView.callAsyncJavaScript(
                "return await globalThis.manabiReaderFontStyleInstallation.stylesheet.ready;",
                arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(missing as? String, "failed")
            _ = try await webView.evaluateJavaScript("""
                URL.createObjectURL = () => 'internal://local/manabi-fonts.css?blob=existing';
                URL.revokeObjectURL = () => {};
                null;
                """)
            mode.sharedFontCSSBase64Provider = { Data("html { font-family: serif; }".utf8).base64EncodedString() }
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            try await self.awaitCurrentFontGate(webView)
            _ = try await webView.evaluateJavaScript("window.__retainedFontSheet = globalThis.manabiReaderFontStyleInstallation.stylesheet; null;")
            let requests = fixture.stylesheetRequests.count
            mode.sharedFontCSSBase64Provider = { nil }
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            let retained = try await webView.evaluateJavaScript("window.__retainedFontSheet === globalThis.manabiReaderFontStyleInstallation.stylesheet && window.__retainedFontSheet.state === 'loaded'")
            XCTAssertEqual(retained as? Bool, true)
            XCTAssertEqual(fixture.stylesheetRequests.count, requests)
        }
    }

    func testBlobFontGateWaitsForCSSAndReplacesChangedBlobWithCurrentReceipt() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, _ in
            _ = try await webView.evaluateJavaScript("""
                window.__createdFontBlobs = [];
                window.__revokedFontBlobs = [];
                // Serve generated blob requests through the controlled scheme
                // transport so the actual emitter's CSS load can be suspended.
                URL.createObjectURL = blob => {
                    window.__createdFontBlobs.push(blob);
                    return 'internal://local/manabi-fonts.css?blob=' + window.__createdFontBlobs.length;
                };
                URL.revokeObjectURL = url => window.__revokedFontBlobs.push(url);
                window.__fontLoadCalls = 0;
                Object.defineProperty(document, 'fonts', { configurable: true, value: {
                    ready: Promise.resolve(),
                    load: () => { window.__fontLoadCalls++; return Promise.resolve([]); }
                }});
                null;
                """)
            var css = "html { font-family: serif; }"
            mode.sharedFontCSSBase64Provider = { Data(css.utf8).base64EncodedString() }
            let sourceURL = URL(string: "https://example.invalid/blob-font-document")!
            fixture.holdsStylesheets = true
            let requested = self.expectation(description: "Generated blob stylesheet is held")
            fixture.onStylesheetRequest = { _ in requested.fulfill() }
            let first = Task { @MainActor in await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL) }
            defer { first.cancel() }
            await self.fulfillment(of: [requested], timeout: 2)
            let callsBeforeCSS = try await webView.evaluateJavaScript("window.__fontLoadCalls")
            XCTAssertEqual(callsBeforeCSS as? Int, 0)
            let modeName = try await webView.evaluateJavaScript("globalThis.manabiReaderFontInjectionMode")
            XCTAssertEqual(modeName as? String, "blob")
            _ = try await webView.evaluateJavaScript("window.__firstBlobReceipt = globalThis.manabiReaderFontStyleInstallation.stylesheet; null;")
            css = "html { font-family: sans-serif; }"
            let replaced = self.expectation(description: "Changed CSS replaces generated blob")
            fixture.onStylesheetRequest = { _ in replaced.fulfill() }
            let second = Task { @MainActor in await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL) }
            defer { second.cancel() }
            await self.fulfillment(of: [replaced], timeout: 2)
            let retired = try await webView.callAsyncJavaScript(
                "return await window.__firstBlobReceipt.ready;", arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(retired as? String, "cancelled")
            fixture.releaseStylesheets()
            try await self.awaitCurrentFontGate(webView)
            let loaded = try await webView.evaluateJavaScript("globalThis.manabiReaderFontStyleInstallation.stylesheet.state")
            XCTAssertEqual(loaded as? String, "loaded")
            let revoked = try await webView.evaluateJavaScript("window.__revokedFontBlobs.length")
            XCTAssertEqual(revoked as? Int, 1)
            fixture.onStylesheetRequest = nil
            let requests = fixture.stylesheetRequests.count
            await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: sourceURL)
            XCTAssertEqual(fixture.stylesheetRequests.count, requests, "Unchanged blob CSS retains its loaded sheet")
        }
    }

    func testReadableFontGateTimeoutDoesNotSettleStillPendingStylesheet() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, url in
            _ = try await webView.evaluateJavaScript("""
                const originalSetTimeout = window.setTimeout.bind(window);
                window.setTimeout = (callback, delay, ...args) => {
                    if (delay === 4000) { window.__releaseFontGateDeadline = callback; return -1; }
                    return originalSetTimeout(callback, delay, ...args);
                };
                window.__fontLoadCalls = 0;
                Object.defineProperty(document, 'fonts', { configurable: true, value: {
                    ready: Promise.resolve(),
                    load: () => { window.__fontLoadCalls++; return Promise.resolve([]); }
                }});
                null;
                """)
            fixture.holdsStylesheets = true
            let requested = self.expectation(description: "CSS remains pending beyond readable gate")
            fixture.onStylesheetRequest = { _ in requested.fulfill() }
            let injection = Task { @MainActor in await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url) }
            defer { injection.cancel() }
            await self.fulfillment(of: [requested], timeout: 2)
            _ = try await webView.evaluateJavaScript("window.__releaseFontGateDeadline(); null;")
            await injection.value
            let ready = try await webView.evaluateJavaScript("document.documentElement.dataset.mnbFontReady")
            XCTAssertEqual(ready as? String, "1")
            let pending = try await webView.evaluateJavaScript("globalThis.manabiReaderFontStyleInstallation.stylesheet.state")
            XCTAssertEqual(pending as? String, "pending", "UI fallback must not claim CSS failed or loaded")
            let calls = try await webView.evaluateJavaScript("window.__fontLoadCalls")
            XCTAssertEqual(calls as? Int, 0)
            fixture.releaseStylesheets()
            let loaded = try await webView.callAsyncJavaScript(
                "return await globalThis.manabiReaderFontStyleInstallation.stylesheet.ready;",
                arguments: [:], in: nil, contentWorld: .page)
            XCTAssertEqual(loaded as? String, "loaded")
            let lateFontCalls = try await webView.evaluateJavaScript("window.__fontLoadCalls")
            XCTAssertEqual(lateFontCalls as? Int, 1)
        }
    }

    func testSharedFontGateReusesPendingSheetAndReleasesFailedFallback() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, url in
            fixture.holdsStylesheets = true
            let requested = self.expectation(description: "Shared pending stylesheet")
            fixture.onStylesheetRequest = { _ in requested.fulfill() }
            let first = Task { @MainActor in await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url) }
            defer { first.cancel() }
            await self.fulfillment(of: [requested], timeout: 2)
            _ = try await webView.evaluateJavaScript("window.__firstSheetReceipt = globalThis.manabiReaderFontStyleInstallation.stylesheet; null;")
            let reinstalled = self.expectation(description: "Second installer publishes its pending state")
            fixture.onFontLoadPending = { reinstalled.fulfill() }
            _ = try await webView.evaluateJavaScript("""
                const observer = new MutationObserver(() => {
                    observer.disconnect();
                    window.webkit.messageHandlers.readerDocState.postMessage({ fontLoadPending: true });
                });
                observer.observe(document.documentElement, { attributes: true, attributeFilter: ['data-mnb-font-pending'] });
                null;
                """)
            let second = Task { @MainActor in await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url) }
            defer { second.cancel() }
            await self.fulfillment(of: [reinstalled], timeout: 2)
            let reused = try await webView.evaluateJavaScript("window.__firstSheetReceipt === globalThis.manabiReaderFontStyleInstallation.stylesheet")
            XCTAssertEqual(reused as? Bool, true)
            fixture.releaseStylesheets(failing: true)
            try await self.awaitCurrentFontGate(webView)
            let ready = try await webView.evaluateJavaScript("document.documentElement.dataset.mnbFontReady")
            XCTAssertEqual(ready as? String, "1")
            let failed = try await webView.evaluateJavaScript("globalThis.manabiReaderFontStyleInstallation.stylesheet.state")
            XCTAssertEqual(failed as? String, "failed")
            XCTAssertEqual(fixture.stylesheetRequests.count, 1)
        }
    }

    func testLateFontReadinessCannotClearNewerRevisionGate() async throws {
        try await withSharedFontWebView { mode, caller, webView, fixture, url in
            _ = try await webView.evaluateJavaScript("""
                window.__fontLoadReleases = [];
                Object.defineProperty(document, 'fonts', { configurable: true, value: {
                    status: 'loading', ready: Promise.resolve(),
                    load: () => new Promise(resolve => {
                        window.__fontLoadReleases.push(resolve);
                        window.webkit.messageHandlers.readerDocState.postMessage({ fontLoadPending: true });
                    })
                }});
                null;
                """)
            let firstPending = self.expectation(description: "First font readiness is suspended")
            let secondPending = self.expectation(description: "New font revision readiness is suspended")
            var loadCount = 0
            fixture.onFontLoadPending = {
                loadCount += 1
                if loadCount == 1 { firstPending.fulfill() }
                if loadCount == 2 { secondPending.fulfill() }
            }
            var revision: UInt64 = 1
            mode.readerFontAvailabilityRevisionProvider = { revision }
            let first = Task { @MainActor in await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url) }
            defer { first.cancel() }
            await self.fulfillment(of: [firstPending], timeout: 2)
            revision = 2
            let second = Task { @MainActor in await mode.injectSharedFontIfNeeded(scriptCaller: caller, pageURL: url) }
            defer { second.cancel() }
            await self.fulfillment(of: [secondPending], timeout: 2)
            _ = try await webView.evaluateJavaScript("window.__fontLoadReleases[0]([]); null;")
            await first.value
            let pending = try await webView.evaluateJavaScript("document.documentElement.dataset.mnbFontPending")
            XCTAssertEqual(pending as? String, "1", "Retired font completion must not settle its successor")
            let currentRevision = try await webView.evaluateJavaScript("globalThis.manabiReaderFontAvailabilityRevision")
            XCTAssertEqual(currentRevision as? String, "2")
            _ = try await webView.evaluateJavaScript("window.__fontLoadReleases[1]([]); null;")
            await second.value
            let ready = try await webView.evaluateJavaScript("document.documentElement.dataset.mnbFontReady")
            XCTAssertEqual(ready as? String, "1")
        }
    }


    func testStoredSnippetLoaderUsesPublicationDateOnceBeforeDispatch() async throws {
        for publicationDate in [nil, "20 November 2026"] as [String?] {
            let fixture = makeReaderWebViewHandlerFixture()
            let mode = fixture.readerModeViewModel
            let reader = fixture.readerContent
            let navigator = fixture.handler.navigator
            let url = URL(string: "internal://local/snippet?key=restore-single-preparation")!
            let loaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: url))
            let (realm, row) = try cachedHistoryRecord(url: url, in: makeReaderHTMLRenderingRealm())
            try realm.write {
                row.title = "Saved snippet title"
                row.html = "<html><body><p>The harbor bell rang twice.</p></body></html>"
                row.isReaderModeByDefault = true
                row.isReaderModeAvailable = false
                row.rssContainsFullContent = true
            }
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
            let doc = try SwiftSoup.parse(String(decoding: html, as: UTF8.self))
            XCTAssertEqual(try doc.getElementById("reader-content")?.text(), "The harbor bell rang twice.")
            XCTAssertEqual(try doc.getElementById("reader-title")?.text(), "Saved snippet title")
            XCTAssertEqual(try doc.getElementById("reader-publication-date")?.text(), publicationDate)
        }
    }

    func testGeneratedReadableDocumentFontSettlementPublishesNativeReadiness() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let mode = fixture.readerModeViewModel
        let reader = fixture.readerContent
        let navigator = fixture.handler.navigator
        let url = URL(string: "internal://local/snippet?key=generated-font-readiness")!
        let (realm, row) = try cachedHistoryRecord(url: url, in: makeReaderHTMLRenderingRealm())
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

    private func withShowOriginalRealm(
        _ operation: @MainActor (Realm) async throws -> Void
    ) async throws {
        var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuration.objectTypes = [Bookmark.self, ContentFile.self, HistoryRecord.self, FeedEntry.self]
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let priorBookmarks = ReaderContentLoader.bookmarkRealmConfiguration
        let priorHistory = ReaderContentLoader.historyRealmConfiguration
        let priorFeeds = ReaderContentLoader.feedEntryRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = priorBookmarks
            ReaderContentLoader.historyRealmConfiguration = priorHistory
            ReaderContentLoader.feedEntryRealmConfiguration = priorFeeds
        }
        await ReaderContentLoader.resetTransientCachesForTesting()
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        let realm = try Realm(configuration: configuration, queue: nil)
        do {
            try await operation(realm)
        } catch {
            await ReaderContentLoader.resetTransientCachesForTesting()
            throw error
        }
        await ReaderContentLoader.resetTransientCachesForTesting()
    }

    @MainActor
    func testFullContentDefaultFeedEntrySkipsDerivedFlagMetadataWrite() async throws {
        var configuration = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuration.objectTypes = [Feed.self, FeedEntry.self]
        configureLakeOfFireMutationTrackingForTesting(&configuration)
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)

        let feed = Feed()
        feed.isReaderModeByDefault = true
        feed.rssContainsFullContent = true
        let entry = FeedEntry()
        entry.feedID = feed.id
        entry.url = try XCTUnwrap(URL(string: "https://example.com/full-content-feed-entry"))
        entry.title = "Full content article"
        let html = "<article><p>Cached RSS article text.</p></article>"
        entry.html = html
        entry.updateCompoundKey()
        try await realm.asyncWrite {
            realm.add(feed)
            realm.add(entry)
        }

        XCTAssertEqual(entry.html, html)
        XCTAssertTrue(entry.isReaderModeByDefault)
        XCTAssertTrue(entry.isReaderModeAvailable)
        XCTAssertFalse(entry.isReaderModeOfferHidden)
        XCTAssertFalse(readerModeMetadataFlagsRequireWrite(for: entry))

        let history = HistoryRecord()
        history.url = entry.url
        history.isReaderModeByDefault = false
        history.isReaderModeAvailable = true
        history.updateCompoundKey()
        XCTAssertTrue(readerModeMetadataFlagsRequireWrite(for: history))
    }

    private func showOriginalReloadProbe() -> ReaderOriginalReloadProbe {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return ReaderOriginalReloadProbe(frame: .zero, configuration: configuration)
    }

    private func showOriginalRecord(in realm: Realm, url: URL) throws -> HistoryRecord {
        let record = HistoryRecord()
        record.url = url
        record.isReaderModeByDefault = true
        record.isReaderModeAvailable = false
        record.isReaderModeOfferHidden = true
        record.rssContainsFullContent = true
        record.updateCompoundKey()
        try realm.write {
            realm.add(record)
            record.refreshChangeMetadata(explicitlyModified: true)
        }
        return record
    }

    private func showOriginalHandlers(
        fixture: (handler: ReaderWebViewHandler, taskManager: NavigationTaskManager,
                  readerContent: ReaderContent, readerModeViewModel: ReaderModeViewModel),
        willBegin: ReaderShowOriginalWillBeginHandler? = nil
    ) -> ReaderMessageHandlers {
        ReaderMessageHandlers(
            forceReaderModeWhenAvailable: false,
            scriptCaller: fixture.handler.scriptCaller,
            readerViewModel: fixture.handler.readerViewModel,
            readerModeViewModel: fixture.readerModeViewModel,
            readerContent: fixture.readerContent,
            navigator: fixture.handler.navigator,
            hideNavigationDueToScroll: .constant(false),
            showOriginalWillBeginHandler: willBegin,
            navigationVisibilityWillChangeHandler: nil,
            colorScheme: .light
        )
    }

    func testShowOriginalCurrentActionUpdatesFlagsAndDispatchesOneReload() async throws {
        try await withShowOriginalRealm { realm in
            let fixture = makeReaderWebViewHandlerFixture()
            let source = try XCTUnwrap(URL(string: "https://example.com/show-original-current"))
            let record = try self.showOriginalRecord(in: realm, url: source)
            try await fixture.readerContent.load(url: source, resolveContent: { _ in record })
            fixture.readerModeViewModel.readabilityContent = "Captured reader content"
            fixture.readerModeViewModel.readabilityContainerSelector = "#reader-content"
            let webView = self.showOriginalReloadProbe()
            fixture.handler.navigator.webView = webView
            let caller = fixture.handler.scriptCaller
            let bindingOwner = UUID()
            caller.installBinding(ownedBy: bindingOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                  unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            defer { _ = caller.clearBinding(ownedBy: bindingOwner) }
            let binding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
            var hookCount = 0
            let handlers = self.showOriginalHandlers(fixture: fixture) { contentURL, pageURL in
                XCTAssertEqual(contentURL, source)
                XCTAssertEqual(pageURL, source)
                hookCount += 1
            }
            try await handlers.showOriginal(requiring: binding)
            XCTAssertEqual(hookCount, 1)
            XCTAssertEqual(webView.reloadCount, 1)
            XCTAssertFalse(record.isReaderModeByDefault)
            XCTAssertTrue(record.isReaderModeAvailable)
            // Captured/stored full content stays recoverable after showing the
            // original. This flag enables the Reader Mode menu in that state.
            XCTAssertTrue(record.isReaderModeOfferHidden)
            XCTAssertTrue(fixture.readerModeViewModel.isReaderModeVisibleInMenu(content: record))
            XCTAssertNil(fixture.readerModeViewModel.readabilityContent)
            XCTAssertNil(fixture.readerModeViewModel.readabilityContainerSelector)
        }
    }

    func testSuspendedShowOriginalCannotReloadReplacementOrCancelledDocument() async throws {
        for retirement in ["cancelled", "same-url-binding", "new-url-selection", "deleted-row"] {
            try await withShowOriginalRealm { realm in
                let fixture = makeReaderWebViewHandlerFixture()
                let source = try XCTUnwrap(URL(string: "https://example.com/show-original-retired"))
                let record = try self.showOriginalRecord(in: realm, url: source)
                try await fixture.readerContent.load(url: source, resolveContent: { _ in record })
                let caller = fixture.handler.scriptCaller
                var bindingOwner = UUID()
                caller.installBinding(ownedBy: bindingOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                defer { _ = caller.clearBinding(ownedBy: bindingOwner) }
                let binding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
                let webView = self.showOriginalReloadProbe()
                fixture.handler.navigator.webView = webView
                let enteredHook = self.expectation(description: "show-original hook suspended: \(retirement)")
                let gate = ReaderCallbackGate()
                let handlers = self.showOriginalHandlers(fixture: fixture) { _, _ in
                    enteredHook.fulfill()
                    await gate.wait()
                }
                let action = Task { @MainActor in try await handlers.showOriginal(requiring: binding) }
                await self.fulfillment(of: [enteredHook], timeout: 1)
                switch retirement {
                case "cancelled":
                    action.cancel()
                case "same-url-binding":
                    _ = caller.clearBinding(ownedBy: bindingOwner)
                    bindingOwner = UUID()
                    caller.installBinding(ownedBy: bindingOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                          unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                case "new-url-selection":
                    let destination = try XCTUnwrap(URL(string: "https://example.com/successor"))
                    let successor = HistoryRecord()
                    successor.url = destination
                    try await fixture.readerContent.load(url: destination, resolveContent: { _ in successor })
                default:
                    try realm.write { realm.delete(record) }
                }
                let successorCapture = "Successor capture after old action suspended"
                fixture.readerModeViewModel.readabilityContent = successorCapture
                fixture.readerModeViewModel.readabilityContainerSelector = "#successor"
                fixture.readerContent.isRenderingReaderHTML = true
                await gate.release()
                do {
                    try await action.value
                    XCTFail("Retired show-original action returned successfully: \(retirement)")
                } catch is CancellationError {
                }
                XCTAssertEqual(webView.reloadCount, 0, retirement)
                XCTAssertEqual(fixture.readerModeViewModel.readabilityContent, successorCapture, retirement)
                XCTAssertEqual(fixture.readerModeViewModel.readabilityContainerSelector, "#successor", retirement)
                XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML, retirement)
                if !record.isInvalidated {
                    XCTAssertTrue(record.isReaderModeByDefault, retirement)
                    XCTAssertFalse(record.isReaderModeAvailable, retirement)
                }
            }
        }
    }

#if DEBUG
    func testShowOriginalRejectsAccountChangeAndHostBoundaryReplacement() async throws {
        for replacesHostBoundary in [false, true] {
            try await withShowOriginalRealm { realm in
                let fixture = makeReaderWebViewHandlerFixture()
                let source = try XCTUnwrap(URL(string: "https://example.com/show-original-account"))
                let record = try self.showOriginalRecord(in: realm, url: source)
                try await fixture.readerContent.load(url: source, resolveContent: { _ in record })
                let session = Session.ephemeralForTesting()
                session.authenticated(authToken: "original", userID: 101)
                fixture.readerModeViewModel.readerAccountSessionAccess = AccountSessionAccess(session: session)
                let webView = self.showOriginalReloadProbe()
                fixture.handler.navigator.webView = webView
                let caller = fixture.handler.scriptCaller
                let owner = UUID()
                caller.installBinding(ownedBy: owner, asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                defer { _ = caller.clearBinding(ownedBy: owner) }
                let binding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
                let handlers = self.showOriginalHandlers(fixture: fixture) { _, _ in
                    if replacesHostBoundary {
                        let successor = Session.ephemeralForTesting()
                        successor.authenticated(authToken: "same-user-successor", userID: 101)
                        fixture.readerModeViewModel.readerAccountSessionAccess = AccountSessionAccess(session: successor)
                    } else {
                        session.authenticated(authToken: "other-user", userID: 202)
                    }
                }
                do {
                    try await handlers.showOriginal(requiring: binding)
                    XCTFail("A retired account must not change flags or reload")
                } catch is CancellationError { }
                XCTAssertEqual(webView.reloadCount, 0)
                XCTAssertTrue(record.isReaderModeByDefault)
                XCTAssertFalse(record.isReaderModeAvailable)
            }
        }
    }
#endif

    func testShowOriginalIgnoresAlreadyInvalidatedCachedRow() async throws {
        try await withShowOriginalRealm { realm in
            let fixture = makeReaderWebViewHandlerFixture()
            let source = try XCTUnwrap(URL(string: "https://example.com/show-original-deleted"))
            let record = try self.showOriginalRecord(in: realm, url: source)
            try await fixture.readerContent.load(url: source, resolveContent: { _ in record })
            try realm.write { realm.delete(record) }
            let webView = self.showOriginalReloadProbe()
            fixture.handler.navigator.webView = webView
            let caller = fixture.handler.scriptCaller
            let bindingOwner = UUID()
            caller.installBinding(ownedBy: bindingOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                  unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            defer { _ = caller.clearBinding(ownedBy: bindingOwner) }
            let binding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
            let handlers = self.showOriginalHandlers(fixture: fixture) { _, _ in
                XCTFail("Invalidated cached row must not start the action")
            }
            do {
                try await handlers.showOriginal(requiring: binding)
                XCTFail("Invalidated cached row was accepted")
            } catch is CancellationError {
            }
            XCTAssertEqual(webView.reloadCount, 0)
        }
    }

    func testShowOriginalCannotAdoptOldReceiptOrSynchronousReplacement() async throws {
        for replacesDuringCacheClear in [false, true] {
            try await withShowOriginalRealm { realm in
                let fixture = makeReaderWebViewHandlerFixture()
                let source = try XCTUnwrap(URL(string: "https://example.com/show-original-reentry"))
                let record = try self.showOriginalRecord(in: realm, url: source)
                try await fixture.readerContent.load(url: source, resolveContent: { _ in record })
                let mode = fixture.readerModeViewModel
                mode.readabilityContent = "Original capture"
                mode.readabilityContainerSelector = "#original"
                let caller = fixture.handler.scriptCaller
                let originalOwner = UUID()
                let replacementOwner = UUID()
                caller.installBinding(ownedBy: originalOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                defer {
                    _ = caller.clearBinding(ownedBy: originalOwner)
                    _ = caller.clearBinding(ownedBy: replacementOwner)
                }
                let binding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
                let webView = self.showOriginalReloadProbe()
                fixture.handler.navigator.webView = webView
                var hookCount = 0
                let handlers = self.showOriginalHandlers(fixture: fixture) { _, _ in hookCount += 1 }
                var replaced = false
                let replaceDocument = {
                    replaced = true
                    _ = caller.clearBinding(ownedBy: originalOwner)
                    caller.installBinding(ownedBy: replacementOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                          unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                    mode.readabilityContainerSelector = "#successor"
                    handlers.showOriginalWillBeginHandler = { _, _ in
                        XCTFail("Old action invoked the successor's hook")
                    }
                }
                let publication = mode.$readabilityContent.sink { html in
                    if replacesDuringCacheClear, html == nil, !replaced { replaceDocument() }
                }
                defer { publication.cancel() }
                if !replacesDuringCacheClear { replaceDocument() }
                do {
                    try await handlers.showOriginal(requiring: binding)
                    XCTFail("Retired original receipt was accepted")
                } catch is CancellationError {
                }
                XCTAssertTrue(replaced)
                XCTAssertEqual(hookCount, 0)
                XCTAssertEqual(webView.reloadCount, 0)
                XCTAssertEqual(mode.readabilityContainerSelector, "#successor",
                               "A reentrant first cache clear cannot authorize clearing successor fields")
                XCTAssertTrue(record.isReaderModeByDefault)
                XCTAssertFalse(record.isReaderModeAvailable)
            }
        }
    }

    func testSameURLReplacementRetiresSuspendedReaderRender() async throws {
        for processingSucceeds in [false, true] {
            for deliversCommitBeforeResuming in [false, true] {
                let fixture = makeReaderWebViewHandlerFixture()
                let renderingRealm = try makeReaderHTMLRenderingRealm()
                defer { withExtendedLifetime(renderingRealm) {} }
                fixture.handler.readerViewModel = ReaderCallbackViewModel(
                    realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
                )
                let source = try XCTUnwrap(URL(string: "reader-file://file/load/local/render-replacement.html"))
                let record = HistoryRecord()
                record.url = source
                record.title = "Reader render fixture"
                record.isReaderModeByDefault = true
                record.isReaderModeAvailable = false
                record.isReaderModeOfferHidden = false
                record.rssContainsFullContent = true
                record.html = "<html><body><p>Original document body.</p></body></html>"
                record.updateCompoundKey()
                fixture.readerContent.preloadResolvedContent(record, for: source)
                try await fixture.readerContent.load(url: source)
                let selectionID = fixture.readerContent.currentSelectionID
                let mode = fixture.readerModeViewModel
                mode.navigator = fixture.handler.navigator
                mode.readerLocalHTMLLoader = { _ in "<html><body><p>Original document body.</p></body></html>" }
                mode.readerPublicationDateLoader = { _ in nil }
                let started = expectation(description: "original document processing suspended")
                let gate = ReaderCallbackGate()
                mode.swiftReadabilityProcessor = { _, _, _, _ in
                    started.fulfill()
                    await gate.wait()
                    return processingSucceeds
                        ? "<html><body><div id='reader-content'>Retired document output.</div></body></html>"
                        : nil
                }
                let caller = fixture.handler.scriptCaller
                let originalOwner = UUID()
                caller.installBinding(ownedBy: originalOwner,
                                      asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                mode.showReaderView(readerContent: fixture.readerContent, scriptCaller: caller)
                let retiredTask = try XCTUnwrap(mode.readerModeRenderTaskForTesting(for: source))
                cleanUpCallbackRenderAtTeardown(retiredTask, mode: mode, releasing: gate)
                await fulfillment(of: [started], timeout: 1)
                let retiredGeneration = try XCTUnwrap(UUID(uuidString: mode.currentRenderGenerationDescription(for: source)))
                XCTAssertNil(mode.expectedSyntheticReaderLoaderURL, "No self-issued HTML navigation exists yet")

                // Reproduce the native committed-replacement ordering: retire the old
                // caller, activate the new document, invalidate, then deliver its commit.
                _ = caller.clearBinding(ownedBy: originalOwner)
                let replacementOwner = UUID()
                caller.installBinding(ownedBy: replacementOwner,
                                      asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                defer { _ = caller.clearBinding(ownedBy: replacementOwner) }
                var replacementState = WebViewState.empty
                replacementState.pageURL = source
                if deliversCommitBeforeResuming {
                    fixture.handler.onDocumentContextInvalidated(state: replacementState, reason: .navigationCommitted)
                    fixture.handler.onNavigationCommitted(state: replacementState)
                    try await fixture.taskManager.onNavigationCommittedTask?.value
                }
                XCTAssertEqual(fixture.readerContent.currentSelectionID, selectionID,
                               "A same-URL commit reuses the cached selection; binding is the distinguishing identity")
                if deliversCommitBeforeResuming {
                    XCTAssertEqual(mode.currentRenderGenerationDescription(for: source), "nil")
                }
                let replacementCapture = "Replacement document capture"
                mode.beginReaderModeLoad(for: source)
                mode.readabilityContent = replacementCapture
                fixture.readerContent.isRenderingReaderHTML = true

                await gate.release()
                await awaitCallbackRenderTasks([retiredTask], description: "retired same-URL render finishes")
                XCTAssertEqual(fixture.handler.navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil",
                               "The old document's processing must not replace the newly committed document")
                XCTAssertEqual(mode.readabilityContent, replacementCapture,
                               "Retired processing cannot republish or clear the replacement capture")
                XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
                XCTAssertTrue(mode.isReaderModeLoading)
                XCTAssertEqual(mode.pendingReaderModeURL, source)
                XCTAssertEqual(mode.currentRenderGenerationDescription(for: source), "nil",
                               "A stale early return cannot manufacture a completed render owner")
                XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: source, hasReaderContent: true,
                                                                       renderGeneration: retiredGeneration))
            }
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

    func testSameBindingRowReplacementDoesNotManufactureCompletedRender() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let renderingRealm = try makeReaderHTMLRenderingRealm()
        defer { withExtendedLifetime(renderingRealm) {} }
        defer { fixture.readerModeViewModel.swiftReadabilityProcessor = nil }
        let source = try XCTUnwrap(URL(string: "reader-file://file/load/local/row-retirement.html"))
        let record = HistoryRecord()
        record.url = source
        record.title = "Reader render fixture"
        record.isReaderModeByDefault = true
        record.isReaderModeAvailable = false
        record.isReaderModeOfferHidden = false
        record.rssContainsFullContent = true
        record.html = "<html><body><p>Source content.</p></body></html>"
        record.updateCompoundKey()
        fixture.readerContent.preloadResolvedContent(record, for: source)
        try await fixture.readerContent.load(url: source)
        let mode = fixture.readerModeViewModel
        mode.navigator = fixture.handler.navigator
        mode.readerLocalHTMLLoader = { _ in record.html }
        mode.readerPublicationDateLoader = { _ in nil }
        let successor = HistoryRecord()
        successor.url = source
        let replacementCapture = "Replacement row capture"
        mode.swiftReadabilityProcessor = { _, _, _, _ in
            await Task.yield()
            fixture.readerContent.content = successor
            fixture.readerContent.isRenderingReaderHTML = true
            mode.readabilityContent = replacementCapture
            return "<html><body><div id='reader-content'>Retired row output.</div></body></html>"
        }
        let caller = fixture.handler.scriptCaller
        let owner = UUID()
        caller.installBinding(ownedBy: owner, asyncCaller: { _, _, _, _ in .init(nil) },
                              unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
        defer { _ = caller.clearBinding(ownedBy: owner) }
        mode.showReaderView(readerContent: fixture.readerContent, scriptCaller: caller)
        let retiredGeneration = try XCTUnwrap(UUID(uuidString: mode.currentRenderGenerationDescription(for: source)))
        await mode.waitForReaderModeRender(for: source)
        XCTAssertEqual(fixture.handler.navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil")
        XCTAssertEqual(mode.readabilityContent, replacementCapture)
        XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertEqual(mode.currentRenderGenerationDescription(for: source), "nil")
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: source, hasReaderContent: true,
                                                               renderGeneration: retiredGeneration))
    }

    func testThrowingCapturedReadabilityCannotCleanUpReplacementBinding() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let renderingRealm = try makeReaderHTMLRenderingRealm()
        defer { withExtendedLifetime(renderingRealm) {} }
        let source = try XCTUnwrap(URL(string: "reader-file://file/load/local/throwing-capture.html"))
        let record = HistoryRecord()
        record.url = source
        record.title = "Captured reader"
        record.isReaderModeByDefault = true
        record.isReaderModeAvailable = false
        record.isReaderModeOfferHidden = false
        record.rssContainsFullContent = true
        record.html = "<html><body><p>Original source.</p></body></html>"
        record.updateCompoundKey()
        fixture.readerContent.preloadResolvedContent(record, for: source)
        try await fixture.readerContent.load(url: source)
        let mode = fixture.readerModeViewModel
        mode.navigator = fixture.handler.navigator
        mode.readerLocalHTMLLoader = { _ in nil }
        mode.readerPublicationDateLoader = { _ in nil }
        mode.readabilityContent = "<html><body><div id='reader-content'>Captured source.</div></body></html>"
        let caller = fixture.handler.scriptCaller
        let originalOwner = UUID()
        let replacementOwner = UUID()
        caller.installBinding(ownedBy: originalOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                              unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
        defer {
            _ = caller.clearBinding(ownedBy: originalOwner)
            _ = caller.clearBinding(ownedBy: replacementOwner)
            mode.processReadabilityContent = nil
        }
        let replacementCapture = "Replacement document capture"
        let processed = expectation(description: "captured-readability processor invoked")
        mode.processReadabilityContent = { _, _, _, _, _, _, _ in
            await MainActor.run {
                _ = caller.clearBinding(ownedBy: originalOwner)
                caller.installBinding(ownedBy: replacementOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                fixture.readerContent.isRenderingReaderHTML = true
                mode.beginReaderModeLoad(for: source)
                mode.readabilityContent = replacementCapture
                processed.fulfill()
            }
            throw ReaderCallbackTestError.commitFailed
        }
        mode.showReaderView(readerContent: fixture.readerContent, scriptCaller: caller)
        let retiredTask = try XCTUnwrap(mode.readerModeRenderTaskForTesting(for: source))
        cleanUpCallbackRenderAtTeardown(retiredTask, mode: mode)
        let retiredGeneration = try XCTUnwrap(UUID(uuidString: mode.currentRenderGenerationDescription(for: source)))
        await awaitCallbackRenderTasks([retiredTask], description: "retired throwing render finishes")
        await fulfillment(of: [processed], timeout: 1)
        XCTAssertEqual(fixture.handler.navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil")
        XCTAssertEqual(mode.readabilityContent, replacementCapture)
        XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertTrue(mode.isReaderModeLoading)
        XCTAssertEqual(mode.pendingReaderModeURL, source)
        XCTAssertEqual(mode.currentRenderGenerationDescription(for: source), "nil")
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: source, hasReaderContent: true,
                                                               renderGeneration: retiredGeneration))
    }

    func testSyntheticExpectationPublicationCannotDispatchAfterSynchronousReplacement() async throws {
        for successorPublication in ["none", "same-url", "different-url", "during-clear"] {
            let fixture = makeReaderWebViewHandlerFixture()
            let renderingRealm = try makeReaderHTMLRenderingRealm()
            defer { withExtendedLifetime(renderingRealm) {} }
            let source = try XCTUnwrap(URL(string: "reader-file://file/load/local/reentrant-dispatch.html"))
            let successorURL = successorPublication == "same-url" ? source
                : try XCTUnwrap(URL(string: "reader-file://file/load/local/successor-dispatch.html"))
            let record = HistoryRecord()
            record.url = source
            record.title = "Reader render fixture"
            record.isReaderModeByDefault = true
            record.isReaderModeAvailable = false
            record.isReaderModeOfferHidden = false
            record.rssContainsFullContent = true
            record.html = "<html><body><p>Source content.</p></body></html>"
            record.updateCompoundKey()
            fixture.readerContent.preloadResolvedContent(record, for: source)
            try await fixture.readerContent.load(url: source)
            let mode = fixture.readerModeViewModel
            mode.navigator = fixture.handler.navigator
            mode.readerLocalHTMLLoader = { _ in record.html }
            mode.readerPublicationDateLoader = { _ in nil }
            mode.swiftReadabilityProcessor = { _, _, _, _ in
                "<html><body><div id='reader-content'>Processed document.</div></body></html>"
            }
            let caller = fixture.handler.scriptCaller
            let originalOwner = UUID()
            let replacementOwner = UUID()
            caller.installBinding(ownedBy: originalOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                  unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            defer {
                _ = caller.clearBinding(ownedBy: originalOwner)
                _ = caller.clearBinding(ownedBy: replacementOwner)
            }
            var replaced = false
            var publishedSuccessor = false
            let replacementCapture = "Synchronous replacement capture"
            let publication = mode.$expectedSyntheticReaderLoaderURL.sink { expected in
                if expected == nil, successorPublication == "during-clear", replaced, !publishedSuccessor {
                    publishedSuccessor = true
                    mode.beginReaderModeLoad(for: successorURL)
                    mode.expectSyntheticReaderLoaderCommit(for: successorURL)
                    return
                }
                guard expected != nil, !replaced else { return }
                replaced = true
                _ = caller.clearBinding(ownedBy: originalOwner)
                caller.installBinding(ownedBy: replacementOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
                mode.beginReaderModeLoad(for: source)
                mode.readabilityContent = replacementCapture
                fixture.readerContent.isRenderingReaderHTML = true
                if successorPublication == "same-url" || successorPublication == "different-url" {
                    publishedSuccessor = true
                    mode.beginReaderModeLoad(for: successorURL)
                    mode.expectSyntheticReaderLoaderCommit(for: successorURL)
                }
            }
            defer { publication.cancel() }
            mode.showReaderView(readerContent: fixture.readerContent, scriptCaller: caller)
            let predecessorTask = try XCTUnwrap(mode.readerModeRenderTaskForTesting(for: source))
            cleanUpCallbackRenderAtTeardown(predecessorTask, mode: mode)
            let generation = try XCTUnwrap(UUID(uuidString: mode.currentRenderGenerationDescription(for: source)))
            await awaitCallbackRenderTasks([predecessorTask], description: "reentrant render finishes")
            XCTAssertTrue(replaced)
            XCTAssertEqual(fixture.handler.navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil")
            XCTAssertEqual(mode.expectedSyntheticReaderLoaderURL, successorPublication == "none" ? nil : successorURL)
            XCTAssertEqual(mode.loadingState.expectedSyntheticReaderLoaderURL,
                           successorPublication == "none" ? nil : successorURL)
            if successorPublication != "none" {
                XCTAssertTrue(publishedSuccessor)
                XCTAssertTrue(mode.expectsSyntheticReaderLoaderCommit(for: successorURL))
            }
            XCTAssertEqual(mode.currentRenderGenerationDescription(for: source), "nil")
            XCTAssertEqual(mode.readabilityContent, replacementCapture)
            XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
            XCTAssertTrue(mode.isReaderModeLoading)
            XCTAssertEqual(mode.pendingReaderModeURL, successorPublication == "none" ? source : successorURL)
            XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: source, hasReaderContent: true,
                                                                   renderGeneration: generation))
        }
    }

    func testSelfIssuedReaderDocumentRetainsExactReadyGenerationAcrossCommit() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let renderingRealm = try makeReaderHTMLRenderingRealm()
        defer { withExtendedLifetime(renderingRealm) {} }
        fixture.handler.readerViewModel = ReaderCallbackViewModel(
            realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
        )
        let source = try XCTUnwrap(URL(string: "reader-file://file/load/local/self-dispatch.html"))
        let record = HistoryRecord()
        record.url = source
        record.title = "Reader render fixture"
        record.isReaderModeByDefault = true
        record.isReaderModeAvailable = false
        record.isReaderModeOfferHidden = false
        record.rssContainsFullContent = true
        record.html = "<html><body><p>Source content.</p></body></html>"
        record.updateCompoundKey()
        fixture.readerContent.preloadResolvedContent(record, for: source)
        try await fixture.readerContent.load(url: source)
        let mode = fixture.readerModeViewModel
        mode.navigator = fixture.handler.navigator
        mode.readerLocalHTMLLoader = { _ in record.html }
        mode.readerPublicationDateLoader = { _ in nil }
        mode.swiftReadabilityProcessor = { _, _, _, _ in
            "<html><body><div id='reader-content'>Processed document.</div></body></html>"
        }
        let caller = fixture.handler.scriptCaller
        let originalOwner = UUID()
        caller.installBinding(ownedBy: originalOwner,
                              asyncCaller: { _, _, _, _ in .init(nil) },
                              unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
        mode.showReaderView(readerContent: fixture.readerContent, scriptCaller: caller)
        await mode.waitForReaderModeRender(for: source)
        XCTAssertEqual(fixture.handler.navigator.debugLoadSnapshot.lastDataLoadBaseURL, source.absoluteString)
        XCTAssertEqual(mode.expectedSyntheticReaderLoaderURL, source)
        let generation = try XCTUnwrap(UUID(uuidString: mode.currentRenderGenerationDescription(for: source)))

        _ = caller.clearBinding(ownedBy: originalOwner)
        let committedOwner = UUID()
        caller.installBinding(ownedBy: committedOwner,
                              asyncCaller: { _, _, _, _ in .init(nil) },
                              unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
        defer { _ = caller.clearBinding(ownedBy: committedOwner) }
        var state = WebViewState.empty
        state.pageURL = source
        fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
        fixture.handler.onNavigationCommitted(state: state)
        try await fixture.taskManager.onNavigationCommittedTask?.value
        XCTAssertNil(mode.expectedSyntheticReaderLoaderURL)
        XCTAssertEqual(mode.currentRenderGenerationDescription(for: source), generation.uuidString)
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: source, hasReaderContent: true,
                                                               renderGeneration: UUID()))
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: source, hasReaderContent: true, renderGeneration: generation,
            binding: caller.currentJavaScriptBindingToken, ownsDocument: { false }
        ))
        XCTAssertTrue(mode.handleRenderedReaderDocumentReady(pageURL: source, hasReaderContent: true,
                                                              renderGeneration: generation))
        XCTAssertFalse(mode.handleRenderedReaderDocumentReady(
            pageURL: source, hasReaderContent: true, renderGeneration: generation
        ), "One document can only finish the same render once")
        XCTAssertTrue(mode.handleRenderedReaderDocumentReady(
            pageURL: source, hasReaderContent: true, renderGeneration: generation,
            binding: caller.currentJavaScriptBindingToken
        ), "A replacement binding can report readiness for the previously settled render")
        XCTAssertEqual(mode.lastRenderedURL, source)
        XCTAssertNil(mode.pendingReaderModeURL)
        XCTAssertFalse(mode.isReaderModeLoading)
    }

    private func cleanUpCallbackRenderAtTeardown(
        _ task: Task<Void, Never>, mode: ReaderModeViewModel, releasing gate: ReaderCallbackGate? = nil
    ) {
        addTeardownBlock { @MainActor in
            await gate?.release()
            mode.cancelReaderModeLoad()
            task.cancel()
            await self.awaitCallbackRenderTasks([task], description: "callback render teardown")
            mode.swiftReadabilityProcessor = nil
            mode.processReadabilityContent = nil
        }
    }

    private func awaitCallbackRenderTasks(_ tasks: [Task<Void, Never>], description: String) async {
        let completed = expectation(description: description)
        let waiter = Task { @MainActor in
            for task in tasks { await task.value }
            guard !Task.isCancelled else { return }
            completed.fulfill()
        }
        await fulfillment(of: [completed], timeout: 5)
        waiter.cancel()
    }

    func testRenderDeduplicationUsesDocumentBindingAndDispatchesCurrentLocation() async throws {
        for (replacesBinding, replacesCaller) in [(false, false), (true, false), (false, true)] {
            let expectsReplacement = replacesBinding || replacesCaller
            let fixture = makeReaderWebViewHandlerFixture()
            let renderingRealm = try makeReaderHTMLRenderingRealm()
            defer { withExtendedLifetime(renderingRealm) {} }
            let source = try XCTUnwrap(URL(string: "reader-file://file/load/local/hash-render.html"))
            let record = HistoryRecord()
            record.url = source
            record.title = "Reader render fixture"
            record.isReaderModeByDefault = true
            record.isReaderModeAvailable = false
            record.isReaderModeOfferHidden = false
            record.rssContainsFullContent = true
            record.html = "<html><body><p>Source content.</p></body></html>"
            record.updateCompoundKey()
            fixture.readerContent.preloadResolvedContent(record, for: source)
            try await fixture.readerContent.load(url: source)
            let mode = fixture.readerModeViewModel
            mode.navigator = fixture.handler.navigator
            mode.readerLocalHTMLLoader = { _ in record.html }
            mode.readerPublicationDateLoader = { _ in nil }
            let gate = ReaderCallbackGate()
            let renderTaskOwner = ReaderCallbackRenderTaskOwner()
            addTeardownBlock { @MainActor in
                await gate.release()
                mode.cancelReaderModeLoad()
                renderTaskOwner.renderTasks.forEach { $0.cancel() }
                await self.awaitCallbackRenderTasks(renderTaskOwner.renderTasks, description: "deduplication render teardown")
                renderTaskOwner.waiters.forEach { $0.cancel() }
                mode.swiftReadabilityProcessor = nil
            }
            let started = expectation(description: "same-binding processing suspended")
            var processingCalls = 0
            mode.swiftReadabilityProcessor = { _, _, _, _ in
                processingCalls += 1
                let ordinal = processingCalls
                if ordinal == 1 {
                    started.fulfill()
                    await gate.wait()
                }
                return "<html><body><div id='reader-content'>Processed document \(ordinal).</div></body></html>"
            }
            let caller = fixture.handler.scriptCaller
            var owner = UUID()
            caller.installBinding(ownedBy: owner, asyncCaller: { _, _, _, _ in .init(nil) },
                                  unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            defer { _ = caller.clearBinding(ownedBy: owner) }
            let originalBinding = try XCTUnwrap(caller.currentJavaScriptBindingToken)
            mode.showReaderView(readerContent: fixture.readerContent, scriptCaller: caller)
            let predecessorTask = try XCTUnwrap(mode.readerModeRenderTaskForTesting(for: source))
            renderTaskOwner.renderTasks.append(predecessorTask)
            await fulfillment(of: [started], timeout: 1)
            let generation = mode.currentRenderGenerationDescription(for: source)
            let anchor = try XCTUnwrap(URL(string: source.absoluteString + "#next%2Fpart"))
            try await fixture.readerContent.load(url: anchor)
            if replacesBinding {
                _ = caller.clearBinding(ownedBy: owner)
                owner = UUID()
                caller.installBinding(ownedBy: owner, asyncCaller: { _, _, _, _ in .init(nil) },
                                      unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            }
            let requestedCaller = replacesCaller ? WebViewScriptCaller() : caller
            let requestedOwner = UUID()
            if replacesCaller {
                requestedCaller.installBinding(ownedBy: requestedOwner,
                    asyncCaller: { _, _, _, _ in .init(nil) }, unsafeCaller: nil,
                    snapshotCapture: nil, coordinateOriginInWindow: { nil })
                XCTAssertEqual(caller.currentJavaScriptBindingToken, originalBinding,
                               "The old caller must remain live and current")
                XCTAssertNotEqual(requestedCaller.currentJavaScriptBindingToken, originalBinding)
                XCTAssertNotNil(requestedCaller.currentJavaScriptBindingToken)
            }
            defer {
                if replacesCaller { _ = requestedCaller.clearBinding(ownedBy: requestedOwner) }
            }
            mode.showReaderView(readerContent: fixture.readerContent, scriptCaller: requestedCaller)
            if expectsReplacement {
                XCTAssertNotEqual(mode.currentRenderGenerationDescription(for: source), generation)
                // Prove completion while the predecessor's gate remains closed.
                // A deduplication regression must fail finitely, then release it.
                let successorTask = try XCTUnwrap(mode.readerModeRenderTaskForTesting(for: source))
                renderTaskOwner.renderTasks.append(successorTask)
                let successorFinished = expectation(description: "replacement render finishes independently")
                let successorObserver = Task { @MainActor in
                    await successorTask.value
                    guard !Task.isCancelled else { return }
                    successorFinished.fulfill()
                }
                renderTaskOwner.waiters.append(successorObserver)
                await fulfillment(of: [successorFinished], timeout: 5)
                XCTAssertTrue(mode.readabilityContent?.contains("Processed document 2.") == true)
            } else {
                XCTAssertEqual(mode.currentRenderGenerationDescription(for: source), generation)
            }
            await gate.release()
            await awaitCallbackRenderTasks(renderTaskOwner.renderTasks, description: "deduplication renders finish")
            if expectsReplacement {
                XCTAssertTrue(mode.readabilityContent?.contains("Processed document 2.") == true,
                              "Retired processing must not overwrite the completed successor")
            }
            if replacesCaller {
                XCTAssertEqual(caller.currentJavaScriptBindingToken, originalBinding,
                               "Replacement must not rely on invalidating the old caller")
            }
            XCTAssertEqual(processingCalls, expectsReplacement ? 2 : 1)
            XCTAssertEqual(fixture.handler.navigator.debugLoadSnapshot.lastDataLoadBaseURL, anchor.absoluteString)
        }
    }

#if DEBUG
    func testOtherDocumentInvalidationsRetireSelectionEvenWithPreparedCommitPending() throws {
        for reason in [WebViewDocumentContextInvalidationReason.webViewDetached, .webContentProcessTerminated, .navigationCommitted] {
            let fixture = makeReaderWebViewHandlerFixture()
            let preparedURL = URL(string: "https://example.com/prepared")!
            fixture.readerContent.pageURL = preparedURL
            fixture.readerModeViewModel.beginReaderModeLoad(for: preparedURL)
            fixture.readerModeViewModel.expectSyntheticReaderLoaderCommit(for: preparedURL)
            let caller = fixture.handler.scriptCaller
            let owner = UUID()
            caller.installBinding(ownedBy: owner, asyncCaller: { _, _, _, _ in .init(nil) },
                unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            defer { _ = caller.clearBinding(ownedBy: owner) }
            let intent = WebViewURLTransitionIntent(destinationURL: preparedURL,
                javaScriptBindingToken: try XCTUnwrap(caller.currentJavaScriptBindingToken))
            let handoff = try XCTUnwrap(fixture.readerContent.receiveSelectionIntent(intent))
            XCTAssertTrue(handoff.permitsCapture)
            var state = WebViewState.empty
            state.pageURL = reason == .navigationCommitted ? URL(string: "https://example.com/other")! : preparedURL
            fixture.handler.onDocumentContextInvalidated(state: state, reason: reason)
            XCTAssertFalse(handoff.permitsCapture, "\(reason)")
            XCTAssertNil(fixture.readerModeViewModel.expectedSyntheticReaderLoaderURL)
            XCTAssertNil(fixture.readerModeViewModel.pendingReaderModeURL)
        }
    }

    func testDispatchedReaderDocumentRetainsGenerationAcrossCommitSelectionHandoff() async throws {
        for replacement in ["same-content", "other-document", "same-url-row"] {
            let fixture = makeReaderWebViewHandlerFixture()
            let mode = fixture.readerModeViewModel
            let reader = fixture.readerContent
            let url = URL(string: "https://example.com/prepared-reader-race")!
            let (realm, row) = try cachedHistoryRecord(url: url, in: makeReaderHTMLRenderingRealm())
            defer { mode.readerDocumentDispatchedForTesting = nil; withExtendedLifetime(realm) {} }
            reader.content = row
            reader.pageURL = url
            mode.navigator = fixture.handler.navigator
            mode.readerPublicationDateLoader = { _ in nil }
            mode.readabilityContent = "<html><body><div id='reader-content'>Prepared reader content.</div></body></html>"
            let oldSelectionIsCurrent = reader.makeSelectionCommitFence(requiring: reader.currentSelectionID)
            let caller = fixture.handler.scriptCaller
            let bindingOwner = UUID()
            caller.installBinding(ownedBy: bindingOwner, asyncCaller: { _, _, _, _ in .init(nil) },
                unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            defer { _ = caller.clearBinding(ownedBy: bindingOwner) }
            var generation: UUID?
            var dispatched = false
            mode.readerDocumentDispatchedForTesting = {
                dispatched = true
                generation = UUID(uuidString: mode.currentRenderGenerationDescription(for: url))
                do {
                    let intent = WebViewURLTransitionIntent(destinationURL: url,
                        javaScriptBindingToken: try XCTUnwrap(caller.currentJavaScriptBindingToken))
                    XCTAssertNotNil(reader.receiveSelectionIntent(intent))
                    try await reader.load(url: url, consuming: intent, resolveContent: { _ in row })
                    XCTAssertFalse(oldSelectionIsCurrent(), "The real selection handoff must retire preprocessing authority")
                    if replacement == "same-url-row" {
                        let replacementRow = HistoryRecord()
                        replacementRow.url = url
                        reader.content = replacementRow
                    } else if replacement == "other-document" {
                        var state = WebViewState.empty
                        state.pageURL = URL(string: "https://example.com/other-document")!
                        fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
                    }
                } catch { XCTFail("Could not perform the native selection handoff: \(error)") }
            }
            mode.showReaderView(readerContent: reader, scriptCaller: caller)
            await mode.waitForReaderModeRender(for: url)
            XCTAssertTrue(dispatched)
            let admittedGeneration = try XCTUnwrap(generation)
            XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: url, hasReaderContent: true, renderGeneration: nil))
            XCTAssertFalse(mode.handleRenderedReaderDocumentReady(pageURL: url, hasReaderContent: true, renderGeneration: UUID()))
            XCTAssertEqual(mode.handleRenderedReaderDocumentReady(pageURL: url, hasReaderContent: true,
                renderGeneration: admittedGeneration), replacement == "same-content", replacement)
        }
    }

#endif

    func testSettledReaderAnchorRoundTripPreservesCacheAndSelection() async throws {
        for sourceText in ["https://example.com/article", "https://example.com/article#original"] {
            for usesLoaderTransport in [false, true] {
                let fixture = makeReaderWebViewHandlerFixture()
                fixture.handler.readerViewModel = ReaderCallbackViewModel(
                    realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
                )
                let source = try XCTUnwrap(URL(string: sourceText))
                let transport = usesLoaderTransport
                    ? try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: source)) : source
                let record = HistoryRecord()
                record.url = source
                record.title = "Article"
                record.isReaderModeByDefault = true
                record.updateCompoundKey()
                fixture.readerContent.preloadResolvedContent(record, for: transport)
                try await fixture.readerContent.load(url: transport)
                let selectionID = fixture.readerContent.currentSelectionID
                let mode = fixture.readerModeViewModel
                let html = "<html><body>Canonical reader cache</body></html>"
                mode.isReaderMode = true
                mode.beginReaderModeLoad(for: source)
                mode.readabilityContent = html
                mode.readabilityContainerSelector = "#reader-content"
                mode.markReaderModeLoadComplete(for: source)

                for fragment in ["next", "third", source.fragment] {
                    var parts = try XCTUnwrap(URLComponents(url: transport, resolvingAgainstBaseURL: false))
                    // The source's persisted fragment is inside a loader's query.
                    // Removing the outer fragment returns to that original identity.
                    parts.fragment = usesLoaderTransport && fragment == source.fragment ? nil : fragment
                    var state = WebViewState.empty
                    state.pageURL = try XCTUnwrap(parts.url)
                    state.isLoading = false
                    try await fixture.handler.handleURLChanged(state: state)

                    XCTAssertEqual(mode.readabilityContent, html, "Lost cache returning to \(state.pageURL)")
                    XCTAssertEqual(mode.readabilityContainerSelector, "#reader-content")
                    XCTAssertEqual(mode.lastRenderedURL, source)
                    XCTAssertFalse(mode.isReaderModeLoading)
                    XCTAssertEqual(fixture.readerContent.currentSelectionID, selectionID)
                    XCTAssertTrue(fixture.readerContent.content === record)
                }
            }
        }
    }

    func testRealReplacementAtDifferentAnchorDoesNotInheritReaderCache() async throws {
        for destination in ["https://example.com/article", "https://example.com/article#new-document"] {
            let fixture = makeReaderWebViewHandlerFixture()
            fixture.handler.readerViewModel = ReaderCallbackViewModel(
                realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
            )
            let source = try XCTUnwrap(URL(string: "https://example.com/article"))
            let record = HistoryRecord()
            record.url = source
            record.isReaderModeByDefault = true
            record.updateCompoundKey()
            fixture.readerContent.preloadResolvedContent(record, for: source)
            try await fixture.readerContent.load(url: source)
            let mode = fixture.readerModeViewModel
            mode.isReaderMode = true
            mode.beginReaderModeLoad(for: source)
            mode.readabilityContent = "Old document cache"
            mode.readabilityContainerSelector = "#old-document"
            mode.markReaderModeLoadComplete(for: source)

            var state = WebViewState.empty
            state.pageURL = try XCTUnwrap(URL(string: destination))
            state.isLoading = false
            try await fixture.handler.handleNavigationCommitted(state: state)

            XCTAssertNil(mode.readabilityContent)
            XCTAssertNil(mode.readabilityContainerSelector)
        }
    }

    func testURLChangeToDifferentPathOrQueryDoesNotPreserveReaderCache() async throws {
        for destination in ["https://example.com/other", "https://example.com/article?chapter=2"] {
            let fixture = makeReaderWebViewHandlerFixture()
            fixture.handler.readerViewModel = ReaderCallbackViewModel(
                realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: []
            )
            let source = try XCTUnwrap(URL(string: "https://example.com/article"))
            let original = HistoryRecord()
            original.url = source
            original.isReaderModeByDefault = true
            original.updateCompoundKey()
            fixture.readerContent.preloadResolvedContent(original, for: source)
            try await fixture.readerContent.load(url: source)
            let mode = fixture.readerModeViewModel
            mode.isReaderMode = true
            mode.beginReaderModeLoad(for: source)
            mode.readabilityContent = "Old document cache"
            mode.readabilityContainerSelector = "#old-document"
            mode.markReaderModeLoadComplete(for: source)

            let target = try XCTUnwrap(URL(string: destination))
            let replacement = HistoryRecord()
            replacement.url = target
            replacement.isReaderModeByDefault = true
            replacement.updateCompoundKey()
            fixture.readerContent.preloadResolvedContent(replacement, for: target)
            var state = WebViewState.empty
            state.pageURL = target
            state.isLoading = false
            try await fixture.handler.handleURLChanged(state: state)

            XCTAssertTrue(fixture.readerContent.content === replacement)
            XCTAssertEqual(fixture.readerContent.pageURL, target)
            XCTAssertNil(mode.readabilityContent)
            XCTAssertNil(mode.readabilityContainerSelector)
        }
    }

    func testDeferredURLChangeCannotAdoptReplacementDocumentBinding() async throws {
        for queuesBehindCommit in [false, true] {
            let fixture = makeReaderWebViewHandlerFixture()
            let gate = ReaderCallbackGate()
            fixture.taskManager.startOnNavigationCommitted { await gate.wait() }
            fixture.taskManager.startOnNavigationFinished {}
            if !queuesBehindCommit {
                await gate.release()
                try await fixture.taskManager.onNavigationFinishedTask?.value
            }
            let source = try XCTUnwrap(URL(string: "https://example.com/article"))
            let record = HistoryRecord()
            record.url = source
            record.updateCompoundKey()
            fixture.readerContent.preloadResolvedContent(record, for: source)
            try await fixture.readerContent.load(url: source)
            fixture.readerContent.isRenderingReaderHTML = true
            let selectionID = fixture.readerContent.currentSelectionID
            let caller = fixture.handler.scriptCaller
            var evaluations = 0
            let oldOwner = UUID()
            caller.installBinding(ownedBy: oldOwner,
                                  asyncCaller: { _, _, _, _ in evaluations += 1; return .init(nil) },
                                  unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            var state = WebViewState.empty
            state.pageURL = try XCTUnwrap(URL(string: source.absoluteString + "#section"))
            fixture.handler.onURLChanged(state: state)
            // Do not suspend: replace the binding before the scheduled task runs.
            _ = caller.clearBinding(ownedBy: oldOwner)
            let newOwner = UUID()
            caller.installBinding(ownedBy: newOwner,
                                  asyncCaller: { _, _, _, _ in evaluations += 1; return .init(nil) },
                                  unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil })
            defer { _ = caller.clearBinding(ownedBy: newOwner) }
            if queuesBehindCommit {
                await gate.release()
                try await fixture.taskManager.onNavigationFinishedTask?.value
            }
            do {
                try await fixture.taskManager.onURLChangedTask?.value
                XCTFail("The old receipt must fail before selecting on the new document")
            } catch is CancellationError { }
            XCTAssertEqual(evaluations, 0)
            XCTAssertEqual(fixture.readerContent.pageURL, source)
            XCTAssertEqual(fixture.readerContent.currentSelectionID, selectionID)
            XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
        }
    }

    private func cachedHistoryRecord(url: URL, in renderingRealm: Realm? = nil) throws -> (Realm, HistoryRecord) {
        let realm = try renderingRealm ?? Realm(configuration: .init(
            inMemoryIdentifier: UUID().uuidString, objectTypes: [HistoryRecord.self]
        ), queue: nil)
        let record = HistoryRecord()
        record.compoundKey = UUID().uuidString
        record.url = url
        try realm.write { realm.add(record) }
        return (realm, record)
    }

    func testRecordedPlayerPresentationSurvivesSyntheticAndAutomaticCommits() async throws {
        for synthetic in [false, true] {
            for remainsOpen in [false, true] {
                let fixture = makeReaderWebViewHandlerFixture()
                fixture.handler.readerViewModel = ReaderCallbackViewModel(
                    realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
                let url = URL(string: "https://example.com/recorded-presentation")!
                let (realm, record) = try cachedHistoryRecord(url: url)
                let audio = URL(string: "https://example.com/recorded-presentation.m4a")!
                try realm.write {
                    record.voiceAudioURL = audio
                    record.autoOpenMediaPlayer = true
                }
                fixture.readerContent.pageURL = url
                fixture.readerContent.preloadResolvedContent(record, for: url)
                try await fixture.readerContent.load(url: url)
                let media = fixture.handler.readerMediaPlayerViewModel
                var state = WebViewState.empty
                state.pageURL = url
                try await media.onNavigationCommitted(content: record, newState: state)
                let loadID = media.currentContentLoadID
                media.registerPlaybackStart(contentKey: record.compoundKey, contentLoadID: loadID)
                if !remainsOpen { media.closePlaybackPresentation() }
                media.isPlaying = false
                try realm.write { record.autoOpenMediaPlayer = !remainsOpen }
                if synthetic {
                    fixture.readerModeViewModel.beginReaderModeLoad(for: url)
                    fixture.readerModeViewModel.expectSyntheticReaderLoaderCommit(for: url)
                } else {
                    let fence = try XCTUnwrap(fixture.readerContent.makeNativeContentCommitFence(for: url))
                    let navigator = fixture.handler.navigator
                    _ = try await navigator.loadResolvedContent(content: record, readerModeViewModel: fixture.readerModeViewModel,
                        shouldLoad: { true }, didDispatchLoad: { receipt in
                            media.retainPlaybackForAutomaticRefresh(contentKey: record.compoundKey,
                                contentLoadID: loadID, intent: receipt.issuedNavigationIdentity, contentIsCurrent: fence)
                        }, resolveURL: { url })
                }
                fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
                try await fixture.handler.handleNavigationCommitted(state: state)
                XCTAssertEqual(media.currentContentLoadID, loadID)
                XCTAssertEqual(media.isMediaPlayerPresented, remainsOpen)
                XCTAssertEqual(media.shouldShowMinimizedPlaybackControls, remainsOpen)
                XCTAssertTrue(media.hasStartedPlaybackForCurrentContent)
                XCTAssertEqual(media.audioURLs, [audio])
                XCTAssertEqual(media.playbackSource, .recordedAudio)
                XCTAssertFalse(media.isPlaying)
                media.closePlaybackPresentation()
                withExtendedLifetime(realm) {}
            }
        }
    }

    func testCancelledLoaderResolutionDoesNotDispatchOrChangeLoadingState() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let navigator = fixture.handler.navigator
        let mode = fixture.readerModeViewModel
        let url = try XCTUnwrap(URL(string: "https://example.com/cancelled-rss-reload"))
        let loaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: url))
        let record = HistoryRecord()
        record.url = url
        record.isReaderModeByDefault = true

        let entered = expectation(description: "saved article resolution started")
        let gate = ReaderCallbackGate()
        let previousRequest = navigator.debugLoadSnapshot.lastRequestURL
        let operation = Task { @MainActor in
            try await navigator.loadResolvedContent(
                content: record,
                readerModeViewModel: mode,
                shouldLoad: { true },
                willDispatchLoad: { XCTFail("Retired URL resolution cannot prepare a navigation") },
                didDispatchLoad: { _ in XCTFail("Retired URL resolution cannot dispatch a navigation") },
                resolveURL: {
                    entered.fulfill()
                    await gate.wait()
                    return loaderURL
                }
            )
        }

        await fulfillment(of: [entered], timeout: 2)
        operation.cancel()
        await gate.release()
        do {
            _ = try await operation.value
            XCTFail("Cancelled resolution must throw")
        } catch is CancellationError {}

        XCTAssertFalse(mode.isReaderModeLoading)
        XCTAssertEqual(navigator.debugLoadSnapshot.lastRequestURL, previousRequest)
    }

    func testAutomaticRefreshCommitRetainsPlaybackAndConsumesOnlyFinalArticleAdmission() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        fixture.handler.readerViewModel = ReaderCallbackViewModel(
            realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
        let url = URL(string: "https://example.com/playback-automatic-refresh")!
        let (realm, record) = try cachedHistoryRecord(url: url)
        fixture.readerContent.pageURL = url
        fixture.readerContent.preloadResolvedContent(record, for: url)
        try await fixture.readerContent.load(url: url)
        let media = fixture.handler.readerMediaPlayerViewModel
        var state = WebViewState.empty
        state.pageURL = url
        try await media.onNavigationCommitted(content: record, newState: state)
        let loadID = media.currentContentLoadID
        XCTAssertTrue(media.presentAITTS(utterances: [
            ReaderTTSUtterance(sentenceIdentifier: "sentence", text: "日本語")], autoplay: false))
        media.registerPlaybackStart(contentKey: record.compoundKey, contentLoadID: loadID)
        let fence = try XCTUnwrap(fixture.readerContent.makeNativeContentCommitFence(for: url))
        let navigator = fixture.handler.navigator
        _ = try await navigator.loadResolvedContent(content: record, readerModeViewModel: fixture.readerModeViewModel,
            shouldLoad: { true }, didDispatchLoad: { receipt in
                media.retainPlaybackForAutomaticRefresh(contentKey: record.compoundKey,
                    contentLoadID: loadID, intent: receipt.issuedNavigationIdentity, contentIsCurrent: fence)
            }, resolveURL: { url })
        XCTAssertTrue(media.isAutomaticPlaybackRefresh(contentKey: record.compoundKey, navigator: navigator))
        let articleSelectionID = fixture.readerContent.currentSelectionID
        var blankState = WebViewState.empty
        blankState.pageURL = URL(string: "about:blank")!
        fixture.handler.onDocumentContextInvalidated(state: blankState, reason: .navigationCommitted)
        try await fixture.handler.handleNavigationCommitted(state: blankState)
        XCTAssertEqual(fixture.readerContent.currentSelectionID, articleSelectionID)
        XCTAssertEqual(fixture.readerContent.pageURL, url)
        XCTAssertTrue(fixture.readerContent.validCachedContent === record)
        XCTAssertEqual(media.currentContentLoadID, loadID)
        XCTAssertTrue(media.isAutomaticPlaybackRefresh(contentKey: record.compoundKey, navigator: navigator))
        fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
        try await fixture.handler.handleNavigationCommitted(state: state)
        XCTAssertEqual(media.currentContentLoadID, loadID)
        XCTAssertTrue(media.shouldShowMinimizedPlaybackControls)
        XCTAssertTrue(media.isMediaPlayerPresented)
        XCTAssertTrue(media.hasPreparedAITTS)
        XCTAssertFalse(media.isAutomaticPlaybackRefresh(contentKey: record.compoundKey, navigator: navigator))
        media.closePlaybackPresentation()
        withExtendedLifetime(realm) {}
    }

    func testInitialRestoredRecordedAudioSurvivesFirstPhysicalCommitButNotReload() async throws {
        for dismissBeforeCommit in [false, true] {
            let fixture = makeReaderWebViewHandlerFixture()
            fixture.handler.readerViewModel = ReaderCallbackViewModel(
                realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
            let url = URL(string: "https://example.com/cold-restored-recorded-audio")!
            let audioURL = URL(string: "https://example.com/cold-restored-recorded-audio.m4a")!
            let (realm, record) = try cachedHistoryRecord(url: url)
            try realm.write {
                record.voiceAudioURL = audioURL
                record.autoOpenMediaPlayer = false
            }
            fixture.readerContent.pageURL = url
            fixture.readerContent.preloadResolvedContent(record, for: url)
            try await fixture.readerContent.load(url: url)

            let media = fixture.handler.readerMediaPlayerViewModel
            let navigator = fixture.handler.navigator
            let initialLoadID = media.currentContentLoadID
            let restoreAttempt = UUID()
            let navigation = try await navigator.loadResolvedContent(
                content: record, readerModeViewModel: fixture.readerModeViewModel, shouldLoad: { true },
                didDispatchLoad: { receipt in
                    media.requestRecordedAudioRestore(attempt: restoreAttempt, url: url, request: receipt)
                }, resolveURL: { url }
            )
            guard case .issued = navigation else { return XCTFail("The restore navigation must be accepted") }
            let staging = WebViewState.empty
            fixture.handler.onDocumentContextInvalidated(state: staging, reason: .navigationCommitted)
            try await fixture.handler.handleNavigationCommitted(state: staging)
            XCTAssertEqual(media.currentContentLoadID, initialLoadID)
            XCTAssertTrue(media.audioURLs.isEmpty)
            XCTAssertFalse(media.isMediaPlayerPresented)
            if dismissBeforeCommit { media.closePlaybackPresentation() }
            var state = WebViewState.empty
            state.pageURL = url

            // Exercise the physical SwiftUIWebView callback boundary: invalidation
            // is delivered before the matching navigation commit.
            fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
            let restoredLoadID = media.currentContentLoadID
            XCTAssertNotEqual(restoredLoadID, initialLoadID)
            XCTAssertTrue(media.audioURLs.isEmpty)
            try await fixture.handler.handleNavigationCommitted(state: state)

            XCTAssertEqual(media.currentContentLoadID, restoredLoadID)
            XCTAssertEqual(media.audioURLs, [audioURL])
            XCTAssertEqual(media.isMediaPlayerPresented, !dismissBeforeCommit)
            XCTAssertTrue(media.hasAnyPlayableMedia)
            XCTAssertFalse(record.autoOpenMediaPlayer)

            if !dismissBeforeCommit {
                fixture.handler.navigator.reload()
                fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
                XCTAssertNotEqual(media.currentContentLoadID, restoredLoadID)
                XCTAssertFalse(media.isMediaPlayerPresented)
                XCTAssertFalse(media.shouldShowMinimizedPlaybackControls)
                try await fixture.handler.handleNavigationCommitted(state: state)
            }
            withExtendedLifetime(realm) {}
        }
    }

    func testSyntheticReaderCommitRetainsPlayedArticleAndNativePresentation() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        fixture.handler.readerViewModel = ReaderCallbackViewModel(
            realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
        let url = URL(string: "https://example.com/playback-synthetic")!
        let (realm, record) = try cachedHistoryRecord(url: url)
        fixture.readerContent.pageURL = url
        fixture.readerContent.preloadResolvedContent(record, for: url)
        try await fixture.readerContent.load(url: url)
        let media = fixture.handler.readerMediaPlayerViewModel
        var state = WebViewState.empty
        state.pageURL = url
        try await media.onNavigationCommitted(content: record, newState: state)
        let loadID = media.currentContentLoadID
        XCTAssertTrue(media.presentAITTS(utterances: [
            ReaderTTSUtterance(sentenceIdentifier: "sentence", text: "日本語")], autoplay: false))
        media.registerPlaybackStart(contentKey: record.compoundKey, contentLoadID: loadID)
        fixture.readerModeViewModel.beginReaderModeLoad(for: url)
        fixture.readerModeViewModel.expectSyntheticReaderLoaderCommit(for: url)
        fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
        XCTAssertEqual(media.currentContentLoadID, loadID)
        XCTAssertTrue(media.isMediaPlayerPresented)
        try await fixture.handler.handleNavigationCommitted(state: state)

        XCTAssertNil(fixture.readerModeViewModel.expectedSyntheticReaderLoaderURL)
        XCTAssertEqual(media.currentContentLoadID, loadID)
        XCTAssertTrue(media.shouldShowMinimizedPlaybackControls)
        XCTAssertTrue(media.isMediaPlayerPresented)
        XCTAssertTrue(media.hasPreparedAITTS)
        media.closePlaybackPresentation()
        withExtendedLifetime(realm) {}
    }

    func testExplicitSameURLReloadAndNewArticleRetirePlayedArticle() async throws {
        for changesArticle in [false, true] {
            let fixture = makeReaderWebViewHandlerFixture()
            fixture.handler.readerViewModel = ReaderCallbackViewModel(
                realmConfiguration: makeReaderCallbackLibraryConfiguration(), systemScripts: [])
            let url = URL(string: "https://example.com/playback-original")!
            let (realm, record) = try cachedHistoryRecord(url: url)
            fixture.readerContent.pageURL = url
            fixture.readerContent.preloadResolvedContent(record, for: url)
            try await fixture.readerContent.load(url: url)
            let media = fixture.handler.readerMediaPlayerViewModel
            var state = WebViewState.empty
            state.pageURL = url
            try await media.onNavigationCommitted(content: record, newState: state)
            let loadID = media.currentContentLoadID
            XCTAssertTrue(media.presentAITTS(utterances: [
                ReaderTTSUtterance(sentenceIdentifier: "sentence", text: "日本語")], autoplay: false))
            media.registerPlaybackStart(contentKey: record.compoundKey, contentLoadID: loadID)
            let replacement: HistoryRecord?
            if changesArticle {
                let next = HistoryRecord()
                next.compoundKey = UUID().uuidString
                next.url = URL(string: "https://example.com/playback-next")!
                replacement = next
                state.pageURL = next.url
                fixture.readerContent.preloadResolvedContent(next, for: next.url)
            } else {
                replacement = nil
                fixture.handler.navigator.reload()
            }
            fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)
            XCTAssertNotEqual(media.currentContentLoadID, loadID)
            XCTAssertFalse(media.shouldShowMinimizedPlaybackControls)
            XCTAssertFalse(media.isMediaPlayerPresented)
            try await fixture.handler.handleNavigationCommitted(state: state)
            XCTAssertFalse(media.hasStartedPlaybackForCurrentContent)
            XCTAssertFalse(media.hasPreparedAITTS)
            withExtendedLifetime((realm, replacement)) {}
        }
    }

#if DEBUG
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
#endif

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

            let expectedCommittedContents = change == "live"
                ? [ObjectIdentifier(record), ObjectIdentifier(record)]
                : [ObjectIdentifier(record)]
            XCTAssertEqual(media.committedContents, expectedCommittedContents, change)
            // This fixture registers an expected synthetic reader-loader commit, so the
            // pre-suspension media commit does not start a new document, and only the live
            // case reaches the post-suspension metadata refresh pass.
            XCTAssertEqual(media.committedStartsNewDocument, change == "live" ? [false, false] : [false], change)
            let missingCurrentContent = ["invalidated", "removed"].contains(change)
            XCTAssertEqual(fixture.readerContent.isRenderingReaderHTML, !missingCurrentContent, change)
            XCTAssertEqual(fixture.readerModeViewModel.isReaderModeLoading, !missingCurrentContent, change)
            XCTAssertEqual(fixture.readerModeViewModel.readabilityContent, missingCurrentContent ? nil : html, change)
        }
    }

    func testAutoOpenMediaIsReadyWhileReaderModeCommitIsPendingAndStaleWorkCannotReplaceIt() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let libraryConfiguration = makeReaderCallbackLibraryConfiguration()
        let navigationGate = ReaderCallbackGate()
        let callbackReaderViewModel = ReaderCallbackViewModel(
            realmConfiguration: libraryConfiguration, systemScripts: []
        )
        callbackReaderViewModel.beforeCommitReturns = { await navigationGate.wait() }
        fixture.handler.readerViewModel = callbackReaderViewModel
        let url = URL(string: "https://example.com/restored-audio-reader-pending")!
        let audioURL = URL(string: "https://example.com/restored-audio.m4a")!
        let (realm, record) = try cachedHistoryRecord(url: url)
        try realm.write {
            record.voiceAudioURLs.append(audioURL)
            record.autoOpenMediaPlayer = true
            record.isReaderModeByDefault = true
            record.rssContainsFullContent = true
        }
        fixture.readerContent.content = record
        fixture.readerContent.pageURL = url
        fixture.readerModeViewModel.beginReaderModeLoad(for: url)

        let media = ReaderMediaPlayerViewModel(readAloudController: ReaderReadAloudController())
        fixture.handler.readerMediaPlayerViewModel = media
        let gate = ReaderCallbackGate()
        let caller = fixture.handler.scriptCaller
        let bindingOwner = UUID()
        caller.installBinding(
            ownedBy: bindingOwner,
            asyncCaller: { _, _, _, _ in
                await gate.wait()
                return .init(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        defer {
            _ = caller.clearBinding(ownedBy: bindingOwner)
            fixture.readerModeViewModel.cancelReaderModeLoad(for: url)
            Task {
                await navigationGate.release()
                await gate.release()
            }
        }

        var state = WebViewState.empty
        state.pageURL = url
        let commit = Task { @MainActor in
            try await fixture.handler.handleNavigationCommitted(state: state)
        }
        await navigationGate.waitUntilEntered()
        XCTAssertEqual(callbackReaderViewModel.committedCount, 1)
        XCTAssertEqual(media.audioURLs, [audioURL])
        XCTAssertTrue(media.hasAnyPlayableMedia)
        XCTAssertTrue(media.isMediaPlayerPresented)
        await navigationGate.release()
        await gate.waitUntilEntered()

        XCTAssertTrue(fixture.readerModeViewModel.isReaderModeLoadPending(for: url))
        XCTAssertEqual(media.audioURLs, [audioURL])
        XCTAssertTrue(media.hasAnyPlayableMedia)
        XCTAssertTrue(media.isMediaPlayerPresented)

        let newerURL = URL(string: "https://example.com/newer-media-selection")!
        let newerAudioURL = URL(string: "https://example.com/newer-audio.m4a")!
        let (newerRealm, newerRecord) = try cachedHistoryRecord(url: newerURL)
        try newerRealm.write {
            newerRecord.voiceAudioURLs.append(newerAudioURL)
            newerRecord.autoOpenMediaPlayer = false
        }
        fixture.readerContent.content = newerRecord
        fixture.readerContent.pageURL = newerURL
        var newerState = WebViewState.empty
        newerState.pageURL = newerURL
        try await media.onNavigationCommitted(
            content: newerRecord,
            newState: newerState,
            startsNewDocument: true
        )
        await gate.release()

        do {
            try await commit.value
            XCTFail("The suspended old commit must be cancelled after selection changes")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(fixture.readerContent.validCachedContent?.url, newerURL)
        XCTAssertEqual(media.audioURLs, [newerAudioURL])
        XCTAssertFalse(media.isMediaPlayerPresented)
        withExtendedLifetime((realm, record, newerRealm, newerRecord)) {}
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
            fixture.handler.scriptCaller.installBinding(
                ownedBy: UUID(), asyncCaller: { _, arguments, _, _ in
                    if arguments?["sourceID"] != nil { return .init(true) }
                    return .init(nil)
                },
                unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
            )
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

    func testTerminalFailureObserverPreservesLaterSameURLReaderLoad() async throws {
        let fixture = makeReaderWebViewHandlerFixture()
        let model = fixture.readerModeViewModel
        let url = URL(string: "https://example.com/retry-after-terminal-failure")!
        fixture.readerContent.pageURL = url
        fixture.readerContent.isRenderingReaderHTML = true
        model.beginReaderModeLoad(for: url)
        var state = WebViewState.empty
        state.pageURL = url
        var observations = 0
        fixture.handler.onNavigationFailed = { _ in observations += 1 }

        fixture.handler.onNavigationFailed(state: state, disposition: .terminal)
        let failedObserver = fixture.taskManager.onNavigationFailedTask
        XCTAssertEqual(observations, 0)
        let newerLoaderURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: url))
        model.beginReaderModeLoad(for: url)
        model.expectSyntheticReaderLoaderCommit(for: newerLoaderURL)
        fixture.readerContent.isRenderingReaderHTML = true
        defer { model.cancelReaderModeLoad(for: url) }
        try await failedObserver?.value

        XCTAssertEqual(observations, 1)
        XCTAssertTrue(model.isReaderModeLoadPending(for: url))
        XCTAssertTrue(model.isReaderModeLoading)
        XCTAssertEqual(model.expectedSyntheticReaderLoaderURL, newerLoaderURL)
        XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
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

    func testPlaceholderNavigationFinishSkipsFontSetupAndKeepsArticlePending() async throws {
        let viewModel = ReaderModeViewModel()
        let caller = WebViewScriptCaller()
        let owner = UUID()
        caller.installBinding(
            ownedBy: owner,
            asyncCaller: { _, _, _, _ in
                XCTFail("The placeholder finish must not request font setup")
                return .init(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        defer { _ = caller.clearBinding(ownedBy: owner) }

        let articleURL = try XCTUnwrap(URL(string: "https://example.invalid/saved-article"))
        viewModel.beginReaderModeLoad(for: articleURL)
        var state = WebViewState.empty
        state.pageURL = try XCTUnwrap(ReaderContentLoader.readerLoaderURL(for: articleURL))

        await viewModel.onNavigationFinished(newState: state, scriptCaller: caller)

        XCTAssertTrue(viewModel.isReaderModeLoading)
        XCTAssertTrue(viewModel.isReaderModeLoadPending(for: articleURL))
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
    func testDocumentInvalidationStopsSuspendedHTMLPreparation() async throws {
        for reason in [WebViewDocumentContextInvalidationReason.webViewDetached,
                       .navigationCommitted, .webContentProcessTerminated] {
            let fixture = makeReaderWebViewHandlerFixture()
            let mode = fixture.readerModeViewModel
            let reader = fixture.readerContent
            let navigator = fixture.handler.navigator
            let url = URL(string: "reader-file://file/load/local/retired-render.txt")!
            let (realm, row) = try cachedHistoryRecord(
                url: url, in: makeReaderHTMLRenderingRealm()
            )
            defer {
                mode.processHTMLBytes = nil
                withExtendedLifetime(realm) {}
            }
            try realm.write {
                row.isReaderModeByDefault = true
                row.isReaderModeAvailable = false
                row.isReaderModeOfferHidden = false
                row.rssContainsFullContent = true
            }
            reader.content = row
            reader.pageURL = url
            reader.isRenderingReaderHTML = true
            mode.navigator = navigator
            mode.readerPublicationDateLoader = { _ in nil }
            mode.readabilityContent = "<html><body><div id='reader-content'>Retired article.</div></body></html>"
            var invalidated = false
            mode.processHTMLBytes = { bytes, _ in
                await MainActor.run {
                    invalidated = true
                    var state = WebViewState.empty
                    state.pageURL = url
                    if reason != .navigationCommitted {
                        // A detached or terminated host cannot preserve work
                        // just because a synthetic commit was expected there.
                        mode.expectSyntheticReaderLoaderCommit(for: url)
                    }
                    fixture.handler.onDocumentContextInvalidated(state: state, reason: reason)
                }
                return bytes
            }

            mode.showReaderView(readerContent: reader, scriptCaller: fixture.handler.scriptCaller)
            await mode.waitForReaderModeRender(for: url)

            XCTAssertTrue(invalidated, "The regression must reach preparation: \(reason)")
            XCTAssertEqual(navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil", "\(reason)")
            XCTAssertEqual(navigator.debugLoadSnapshot.lastHTMLBaseURL, "nil", "\(reason)")
            XCTAssertNil(mode.expectedSyntheticReaderLoaderURL, "\(reason)")
            XCTAssertNil(mode.pendingReaderModeURL, "\(reason)")
            XCTAssertFalse(mode.isReaderModeLoading, "\(reason)")
            XCTAssertFalse(reader.isRenderingReaderHTML, "\(reason)")
        }
    }

    func testExpectedProcessedDocumentCommitPreservesReaderReadiness() {
        let fixture = makeReaderWebViewHandlerFixture()
        let url = URL(string: "https://example.com/prepared-reader")!
        fixture.readerContent.pageURL = url
        fixture.readerContent.isRenderingReaderHTML = true
        fixture.readerModeViewModel.beginReaderModeLoad(for: url)
        fixture.readerModeViewModel.expectSyntheticReaderLoaderCommit(for: url)
        var state = WebViewState.empty
        state.pageURL = url

        fixture.handler.onDocumentContextInvalidated(state: state, reason: .navigationCommitted)

        XCTAssertTrue(fixture.readerContent.isRenderingReaderHTML)
        XCTAssertTrue(fixture.readerModeViewModel.isReaderModeLoading)
        XCTAssertEqual(fixture.readerModeViewModel.pendingReaderModeURL, url)
        XCTAssertEqual(fixture.readerModeViewModel.expectedSyntheticReaderLoaderURL, url)
    }

}


extension ReaderWebViewCallbackContractTests {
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
        let (realm, row) = try cachedHistoryRecord(url: url, in: makeReaderHTMLRenderingRealm())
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
        realm.refresh()
        let mutation = try XCTUnwrap(realm.objects(BigSyncPendingMutation.self).filter(
            "entityType == %@ AND objectIdentifier == %@", HistoryRecord.className(), row.compoundKey
        ).first)
        XCTAssertFalse(mutation.generation.isEmpty, "Prepared HTML persistence must retain its real sync journal entry")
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
            XCTAssertFalse(mode.isIssuedPreparedReaderDocument(for: url, navigator: fixture.handler.navigator))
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

    @MainActor
    func testScriptsForDomainUsesEBookFastPathOnlyForEBookURLs() {
        let webMarker = "window.__webOnlyScript = true;"
        let ebookMarker = "window.__ebookOnlyScript = true;"
        let webScript = WebViewUserScript(
            source: webMarker,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            allowedDomains: []
        )
        let ebookScript = WebViewUserScript(
            source: ebookMarker,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            allowedDomains: []
        )
        var webLoads = 0
        var ebookLoads = 0
        let model = ReaderViewModel(
            realmConfiguration: makeReaderCallbackLibraryConfiguration(),
            systemScriptsProvider: {
                webLoads += 1
                return [webScript]
            },
            ebookSystemScriptsProvider: { ebookLoads += 1; return [ebookScript] }
        )

        let ebookURL = URL(string: "ebook://ebook/load/local/Books/book.epub")!
        let ebookScripts = model.scripts(for: ebookURL).map(\.source)
        XCTAssertTrue(ebookScripts.contains(ebookMarker))
        XCTAssertFalse(ebookScripts.contains(webMarker))

        let chapter = URL(string: "ebook://ebook/processed-section?section=1")!
        XCTAssertTrue(model.scripts(for: chapter).contains(ebookScript))
        XCTAssertEqual(webLoads, 0)
        XCTAssertEqual(ebookLoads, 1)
        XCTAssertEqual(ebookScripts, (ReaderViewModel.startupEBookShellUserScripts + [ebookScript]).map(\.source))
        model.registerEBookSystemScriptsProvider { ebookLoads += 1; return [] }
        XCTAssertEqual(ebookLoads, 1)
        XCTAssertFalse(model.scripts(for: chapter).contains(ebookScript))
        XCTAssertFalse(model.scripts(for: ebookURL).contains(ebookScript))
        XCTAssertEqual(ebookLoads, 2)
        XCTAssertEqual(webLoads, 0)

        for domain in [URL(string: "https://example.com/download.epub"), nil,
                       URL(string: "about:blank"), URL(string: "https://example.com/article")] {
            let sources = model.scripts(for: domain).map(\.source)
            XCTAssertTrue(sources.contains(webMarker), "Expected web script for \(domain?.absoluteString ?? "nil")")
            XCTAssertFalse(sources.contains(ebookMarker), "Did not expect ebook-only script for \(domain?.absoluteString ?? "nil")")
        }
    }
}
