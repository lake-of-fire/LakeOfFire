import XCTest
import BigSyncKit
@testable import RealmSwiftGaps
import SwiftUI
@preconcurrency import WebKit
import RealmSwift
@testable import SwiftUIWebView
@testable import LakeOfFireContent
import LakeOfFireCore
@testable import LakeOfFireReader


final class ReaderDocumentMutationAdmissionTests: XCTestCase {
    func testArticleReadinessRequiresCurrentMainFrameProvenance() {
        let target = URL(string: "https://example.com/article#section")!
        let article = URL(string: "https://example.com/article")!
        let other = URL(string: "https://example.com/stale")!

        XCTAssertTrue(ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
            claimedURL: target, frameRequestURL: article, frameMainDocumentURL: nil,
            selectedContentURL: article, isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
            claimedURL: target, frameRequestURL: article, frameMainDocumentURL: article,
            selectedContentURL: article, isMainFrame: false
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
            claimedURL: target, frameRequestURL: nil, frameMainDocumentURL: article,
            selectedContentURL: article, isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
            claimedURL: target, frameRequestURL: article, frameMainDocumentURL: other,
            selectedContentURL: article, isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
            claimedURL: target, frameRequestURL: article, frameMainDocumentURL: article,
            selectedContentURL: other, isMainFrame: true
        ))
    }

    func testSnippetReadinessAcceptsCanonicalAndLegacyAddressesOfTheSameSnippet() {
        let selected = URL(string: "internal://local/snippet?key=owned")!
        let legacy = URL(string: "about:snippet?key=owned")!
        let otherSnippet = URL(string: "internal://local/snippet?key=other")!

        XCTAssertTrue(ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
            claimedURL: selected, frameRequestURL: legacy, frameMainDocumentURL: legacy,
            selectedContentURL: selected, isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsReaderModeReadiness(
            claimedURL: selected, frameRequestURL: legacy, frameMainDocumentURL: legacy,
            selectedContentURL: otherSnippet, isMainFrame: true
        ))
    }

    private let current = URL(string: "https://example.com/article#visible")!

    func testTopLevelAdmissionRequiresPayloadWebKitAndCurrentDocumentToAgree() {
        XCTAssertTrue(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: URL(string: "https://example.com/article#reported"),
            frameMainDocumentURL: URL(string: "https://example.com/article#loaded"),
            currentPageURL: current,
            requiresMainFrame: true,
            isMainFrame: true
        ))

        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: URL(string: "https://victim.example/article"),
            frameMainDocumentURL: URL(string: "https://example.com/article"),
            currentPageURL: current,
            requiresMainFrame: true,
            isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: URL(string: "https://example.com/article"),
            frameMainDocumentURL: URL(string: "https://example.com/previous"),
            currentPageURL: current,
            requiresMainFrame: true,
            isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: URL(string: "https://example.com/article"),
            frameMainDocumentURL: URL(string: "https://example.com/article"),
            currentPageURL: current,
            requiresMainFrame: true,
            isMainFrame: false
        ))
    }

    func testMainFrameRequestSuppliesMissingTopLevelProvenance() {
        for requiresMainFrame in [false, true] {
            XCTAssertTrue(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                claimedURL: URL(string: "https://example.com/article#reported"),
                frameMainDocumentURL: nil,
                frameRequestURL: URL(string: "https://example.com/article#loaded"),
                currentPageURL: current,
                requiresMainFrame: requiresMainFrame,
                isMainFrame: true
            ))
        }
    }

    func testMainFrameRequestMustAgreeWithClaimedAndCurrentDocument() {
        let other = URL(string: "https://example.com/previous")!
        let cases: [(claimed: URL?, request: URL?, current: URL)] = [
            (other, current, current),
            (current, other, current),
            (current, current, other),
            (nil, current, current),
            (current, nil, current)
        ]
        for (index, input) in cases.enumerated() {
            XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                claimedURL: input.claimed,
                frameMainDocumentURL: nil,
                frameRequestURL: input.request,
                currentPageURL: input.current,
                requiresMainFrame: false,
                isMainFrame: true
            ), "Mismatched or absent provenance at case \(index) must be rejected")
        }
    }

    func testMainDocumentURLRemainsAuthoritativeWhenRequestMatchesCurrentDocument() {
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current,
            frameMainDocumentURL: URL(string: "https://example.com/previous"),
            frameRequestURL: current,
            currentPageURL: current,
            requiresMainFrame: false,
            isMainFrame: true
        ))
    }

    func testSubframeRequestCannotSupplyMissingTopLevelProvenance() {
        for requiresMainFrame in [false, true] {
            XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
                claimedURL: current,
                frameMainDocumentURL: nil,
                frameRequestURL: current,
                currentPageURL: current,
                requiresMainFrame: requiresMainFrame,
                isMainFrame: false
            ))
        }
    }

    func testSubframeWithNativeTopLevelProvenanceRemainsAdmissible() {
        XCTAssertTrue(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current,
            frameMainDocumentURL: URL(string: "https://example.com/article#loaded"),
            frameRequestURL: URL(string: "https://example.com/embedded-frame"),
            currentPageURL: current,
            requiresMainFrame: false,
            isMainFrame: false
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current,
            frameMainDocumentURL: current,
            frameRequestURL: URL(string: "https://example.com/embedded-frame"),
            currentPageURL: current,
            requiresMainFrame: true,
            isMainFrame: false
        ))
    }

    func testExistingCallersWithoutRequestProvenanceRemainFailClosed() {
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current,
            frameMainDocumentURL: nil,
            currentPageURL: current,
            requiresMainFrame: false,
            isMainFrame: true
        ))
    }

    func testFrameTargetCannotNameAnUnrelatedRecord() {
        XCTAssertTrue(ReaderDocumentMutationAdmission.acceptsFrameTarget(
            claimedFrameURL: URL(string: "https://www.youtube.com/watch?v=abcdefghijk#captions"),
            frameRequestURL: URL(string: "https://www.youtube.com/watch?v=abcdefghijk")
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsFrameTarget(
            claimedFrameURL: URL(string: "https://www.youtube.com/watch?v=otherrecord"),
            frameRequestURL: URL(string: "https://www.youtube.com/watch?v=abcdefghijk")
        ))
    }
}


private actor ReadabilityReceiptGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var released = false
    func wait() async {
        if released { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func release() {
        released = true
        let pending = continuations
        continuations.removeAll()
        pending.forEach { $0.resume() }
    }
}

@MainActor
private final class ReadabilityReceiptFrameProbe: NSObject, WKScriptMessageHandler, WKURLSchemeHandler {
    let receive: (WKFrameInfo) -> Void
    let includeChildFrame: Bool
    init(includeChildFrame: Bool = false, receive: @escaping (WKFrameInfo) -> Void) {
        self.includeChildFrame = includeChildFrame
        self.receive = receive
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        receive(message.frameInfo)
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url!
        let childHTML = includeChildFrame && url.lastPathComponent != "receipt-child"
            ? "<iframe src='receipt-fixture://example.invalid/receipt-child'></iframe>" : ""
        let html = "<html><body>\(childHTML)<script>window.webkit.messageHandlers.receiptFrame.postMessage('ready')</script></body></html>"
        urlSchemeTask.didReceive(URLResponse(
            url: url, mimeType: "text/html", expectedContentLength: html.utf8.count,
            textEncodingName: "utf-8"
        ))
        urlSchemeTask.didReceive(Data(html.utf8))
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

@MainActor
private final class ReadabilityReceiptScriptProbe {
    var calls = 0
    var cancelAfterDispatch = false
}

extension ReaderDocumentMutationAdmissionTests {
    @MainActor
    private func capturedFrame(for url: URL, captureSubframe: Bool = false) async throws -> (WKWebView, WKFrameInfo) {
        let received = expectation(description: "Capture actual WebKit frame provenance")
        var captured: WKFrameInfo?
        let probe = ReadabilityReceiptFrameProbe(includeChildFrame: captureSubframe) { frame in
            guard captured == nil, frame.isMainFrame != captureSubframe else { return }
            captured = frame
            received.fulfill()
        }
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(probe, name: "receiptFrame")
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(probe, forURLScheme: "receipt-fixture")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        // Navigate to a real locally served document and retain WebKit's actual
        // frame. Its mainDocumentURL may be nil; the native main-frame request
        // must still establish admission without consulting a message payload.
        webView.load(URLRequest(url: url))
        await fulfillment(of: [received], timeout: 5)
        let frame = try XCTUnwrap(captured)
        XCTAssertEqual(frame.isMainFrame, !captureSubframe)
        let expectedRequestURL = captureSubframe
            ? URL(string: "receipt-fixture://example.invalid/receipt-child")! : url
        XCTAssertEqual(frame.request.url?.removingFragmentIfNeeded(), expectedRequestURL)
        if !captureSubframe, let mainDocumentURL = frame.request.mainDocumentURL {
            XCTAssertEqual(mainDocumentURL.removingFragmentIfNeeded(), url)
        }
        XCTAssertEqual(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: url, frameMainDocumentURL: frame.request.mainDocumentURL,
            frameRequestURL: frame.request.url, currentPageURL: url,
            requiresMainFrame: true, isMainFrame: frame.isMainFrame
        ), !captureSubframe, "Only the actual main frame may establish required top-level authority")
        return (webView, frame)
    }

    @MainActor
    func testDelayedForwardVisibilityCannotOvertakeAReversalOrReplaceTheBinding() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/rapid-swipes")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        let (handlers, _, probe) = try receiptFixture(url: url)
        let caller = handlers.scriptCaller
        let retired = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        installReceiptBinding(on: caller, probe: probe)
        let current = try XCTUnwrap(caller.currentJavaScriptBindingToken)
        let receive = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["ebookNavigationVisibility"])
        var changes = [Bool]()
        handlers.navigationVisibilityWillChangeHandler = { changes.append($0.shouldHide) }
        func send(_ hidden: Bool, _ sequence: UInt64, _ binding: WebViewScriptCaller.JavaScriptBindingToken) async {
            await receive(WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "ebookNavigationVisibility",
                body: ["source": "relocate.page-turn", "direction": hidden ? "forward" : "backward",
                       "hideNavigationDueToScroll": hidden, "navigationPaintID": "turn-\(sequence)"],
                receiptSequence: sequence, javaScriptBindingToken: binding
            ))
        }
        handlers.readerViewModel.setEbookNavigationPaint(id: "turn-1", target: true, painted: false, receiptSequence: 1)
        await send(true, 6, retired)
        XCTAssertEqual(handlers.readerViewModel.ebookPaintedNavigationHidden(for: true), false)
        await send(false, 4, current)
        XCTAssertNil(handlers.readerViewModel.ebookPaintedNavigationHidden(for: true))
        await send(true, 3, current)
        await send(true, 5, current)
        XCTAssertEqual(changes, [false, true])
    }

    @MainActor
    func testNavigationPaintWaitsForChapterCommitAndIgnoresLateFrames() throws {
        let url = URL(string: "ebook://fixture/current.epub")!
        let (handlers, _, _) = try receiptFixture(url: url)
        let model = handlers.readerViewModel
        model.setEbookNavigationPaint(id: "first", target: true, painted: false, receiptSequence: 1)
        XCTAssertEqual(model.ebookPaintedNavigationHidden(for: true), false)
        XCTAssertNil(model.ebookPaintedNavigationHidden(for: false))
        XCTAssertTrue(model.acceptEbookOverlayReceipt(5))
        XCTAssertFalse(model.acceptEbookOverlayReceipt(3))
        model.setEbookNavigationPaint(id: "first", target: true, painted: true, receiptSequence: 4)
        model.setEbookNavigationPaint(id: "first", target: true, painted: false, receiptSequence: 2)
        XCTAssertEqual(model.ebookPaintedNavigationHidden(for: true), true)
        model.setEbookNavigationPaint(id: "back", target: false, painted: true, receiptSequence: 8)
        model.setEbookNavigationPaint(id: "first", target: true, painted: true, receiptSequence: 7)
        XCTAssertEqual(model.ebookPaintedNavigationHidden(for: false), true)
        XCTAssertNil(model.ebookPaintedNavigationHidden(for: true))
        XCTAssertFalse(model.ebookNativeOverlayNavigationHidden)
        // The final visibility callback runs before its own earlier paint
        // message. Neither earlier turn can furnish this hold.
        model.observeEbookPaintOwner("third", receiptSequence: 12)
        model.setEbookNavigationPaint(id: "back", target: false, painted: false, receiptSequence: 9)
        XCTAssertNil(model.ebookPaintedNavigationHidden(for: false))
        model.setEbookNavigationPaint(id: "third", target: true, painted: false, receiptSequence: 11)
        XCTAssertEqual(model.ebookPaintedNavigationHidden(for: true), false)
        model.setEbookNavigationPaint(id: "third", target: true, painted: true, receiptSequence: 13)
        model.observeEbookPaintOwner("fourth", receiptSequence: 16)
        model.setEbookNavigationPaint(id: "third", target: true, painted: true, receiptSequence: 14)
        XCTAssertNil(model.ebookPaintedNavigationHidden(for: true))
        model.setEbookNavigationPaint(id: "fourth", target: true, painted: false, receiptSequence: 15)
        XCTAssertEqual(model.ebookPaintedNavigationHidden(for: true), false)
        model.clearEbookNativeOverlayState(source: "replacement")
        XCTAssertNil(model.ebookPaintedNavigationHidden(for: true))
        XCTAssertNil(model.ebookPaintedNavigationHidden(for: false))
    }

    @MainActor
    func testLoadingOnlyAndLabelReceiptsCannotReopenAnOlderCover() throws {
        let (handlers, _, _) = try receiptFixture(url: URL(string: "ebook://fixture/current.epub")!)
        let model = handlers.readerViewModel
        model.setEbookViewerIsLoading(false, receiptSequence: 4)
        XCTAssertTrue(model.acceptEbookOverlayReceipt(3))
        model.setEbookViewerIsLoading(true, receiptSequence: 3)
        XCTAssertFalse(model.ebookViewerIsLoading)
        XCTAssertTrue(model.ebookViewerHasClearedLoading)
        XCTAssertTrue(model.acceptEbookOverlayReceipt(6))
        model.setEbookViewerIsLoading(true, receiptSequence: 6)
        model.setEbookViewerIsLoading(false, receiptSequence: 5)
        XCTAssertTrue(model.ebookViewerIsLoading)
        model.setEbookViewerIsLoading(false, receiptSequence: 7)
        XCTAssertFalse(model.ebookViewerIsLoading)
    }

    @MainActor
    private func receiptFixture(url: URL) throws -> (ReaderMessageHandlers, HistoryRecord, ReadabilityReceiptScriptProbe) {
        let reader = ReaderContent()
        let row = HistoryRecord()
        row.url = url
        row.title = "Current article"
        row.rssContainsFullContent = false
        row.isReaderModeByDefault = true
        row.updateCompoundKey()
        reader.content = row
        reader.pageURL = url
        let caller = WebViewScriptCaller()
        let probe = ReadabilityReceiptScriptProbe()
        installReceiptBinding(on: caller, probe: probe)
        var library = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        library.objectTypes = [LibraryConfiguration.self, FeedCategory.self, UserScript.self]
        configureLakeOfFireMutationTrackingForTesting(&library)
        let viewModel = ReaderViewModel(realmConfiguration: library, systemScripts: [])
        viewModel.scriptCaller = caller
        var state = WebViewState.empty
        state.pageURL = url
        viewModel.state = state
        let mode = ReaderModeViewModel()
        let navigator = WebViewNavigator()
        mode.navigator = navigator
        let handlers = ReaderMessageHandlers(
            forceReaderModeWhenAvailable: false, scriptCaller: caller,
            readerViewModel: viewModel, readerModeViewModel: mode,
            readerContent: reader, navigator: navigator,
            hideNavigationDueToScroll: .constant(false),
            showOriginalWillBeginHandler: nil,
            navigationVisibilityWillChangeHandler: nil, colorScheme: .light
        )
        return (handlers, row, probe)
    }

    @MainActor
    private func installReceiptBinding(on caller: WebViewScriptCaller, probe: ReadabilityReceiptScriptProbe) {
        caller.installBinding(
            ownedBy: UUID(),
            asyncCaller: { _, _, _, _ in
                probe.calls += 1
                if probe.cancelAfterDispatch {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return .init(nil)
            }, unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
        )
    }


    @MainActor
    private func withMetadataFixture(
        _ body: @MainActor (URL, WKFrameInfo, Realm, Bookmark, BigSyncPendingMutation,
                            ReaderMessageHandlers, ReadabilityReceiptScriptProbe) async throws -> Void
    ) async throws {
        let url = URL(string: "receipt-fixture://example.invalid/queued-image-write")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }

        var configuredRealm = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuredRealm.objectTypes = [Bookmark.self, ContentFile.self, HistoryRecord.self, FeedEntry.self]
        configureLakeOfFireMutationTrackingForTesting(&configuredRealm)
        let configuration = configuredRealm
        let previousBookmark = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        let previousFeed = ReaderContentLoader.feedEntryRealmConfiguration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmark
            ReaderContentLoader.historyRealmConfiguration = previousHistory
            ReaderContentLoader.feedEntryRealmConfiguration = previousFeed
        }
        addTeardownBlock {
            await ReaderContentLoader.resetTransientCachesForTesting()
            _ = await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
        }
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let row = Bookmark()
        row.url = url
        row.updateCompoundKey()
        try realm.write {
            realm.add(row)
            try row.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
        let journalID = row.objectSchema.className + "." + row.compoundKey
        let journal = try XCTUnwrap(realm.object(ofType: BigSyncPendingMutation.self, forPrimaryKey: journalID))
        let (handlers, _, probe) = try receiptFixture(url: url)
        try await body(url, frame, realm, row, journal, handlers, probe)
    }

    @MainActor
    func testQueuedImageUpdateRechecksDocumentAndImageAtWriteAdmission() async throws {
        try await withMetadataFixture { url, frame, realm, row, journal, handlers, probe in
            let image = URL(string: "https://example.invalid/updated.jpg")!
            let otherImage = URL(string: "https://example.invalid/manual.jpg")!
            let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["imageUpdated"])
            @MainActor func imageMessage() -> WebViewMessage {
                WebViewMessage(
                    frameInfo: frame, uuid: UUID(), name: "imageUpdated",
                    body: ["mainDocumentURL": url.absoluteString, "newImageURL": image.absoluteString],
                    javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
                )
            }

            for scenario in ["replacement", "sameImage", "differentImage", "current"] {
                try realm.write { row.imageUrl = nil }
                let initialGeneration = journal.generation
                let gate = ReadabilityReceiptGate()
                let entered = expectation(description: "Image use reaches write admission: " + scenario)
                let message = imageMessage()
                let task = Task {
                    await RealmWriteExecutionProtection.$acquire.withValue({
                        entered.fulfill()
                        await gate.wait()
                        return RealmWriteExecutionLease(
                            checkpoint: {}, installInterruptionHandler: { _ in }, release: {}
                        )
                    }) {
                        await handler(message)
                    }
                }
                await fulfillment(of: [entered], timeout: 5)
                if scenario == "replacement" {
                    installReceiptBinding(on: handlers.scriptCaller, probe: probe)
                } else if scenario == "sameImage" {
                    try realm.write { row.imageUrl = image }
                } else if scenario == "differentImage" {
                    try realm.write { row.imageUrl = otherImage }
                }
                await gate.release()
                await task.value
                await realm.asyncRefresh()
                let expected = scenario == "differentImage" ? otherImage : image
                XCTAssertEqual(row.imageUrl, scenario == "replacement" ? nil : expected, scenario)
                XCTAssertEqual(journal.generation == initialGeneration, scenario != "current", scenario)
            }

            let generation = journal.generation
            for value: Any? in [nil, 42, "relative.jpg", NSNull()] {
                var body: [String: Any] = ["mainDocumentURL": url.absoluteString]
                body["newImageURL"] = value
                await handler(WebViewMessage(
                    frameInfo: frame, uuid: UUID(), name: "imageUpdated", body: body,
                    javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
                ))
                await realm.asyncRefresh()
                let clear = value is NSNull
                XCTAssertEqual(row.imageUrl, clear ? nil : image)
                XCTAssertEqual(journal.generation == generation, !clear)
            }
        }
    }

    @MainActor
    func testRSSMetadataRetainsUntitledFeedsAndRejectsMalformedClears() async throws {
        try await withMetadataFixture { url, frame, realm, row, journal, handlers, probe in
            let rssHandler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["rssURLs"])
            let rssURL = URL(string: "https://example.invalid/feed.xml")!
            let untitled = URL(string: "https://example.invalid/untitled.xml")!
            let feeds: [[Any]] = [[rssURL.absoluteString, "Example"], [untitled.absoluteString, NSNull()],
                                  [rssURL.absoluteString, "Duplicate"]]
            @MainActor func rssMessage(_ entries: Any?) -> WebViewMessage {
                var body: [String: Any] = ["windowURL": url.absoluteString]
                body["rssURLs"] = entries
                return WebViewMessage(
                    frameInfo: frame, uuid: UUID(), name: "rssURLs", body: body,
                    javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
                )
            }
            let staleMessage = rssMessage(feeds)
            let imageGeneration = journal.generation
            installReceiptBinding(on: handlers.scriptCaller, probe: probe)
            await rssHandler(staleMessage)
            await realm.asyncRefresh()
            XCTAssertTrue(row.rssURLs.isEmpty)
            XCTAssertEqual(journal.generation, imageGeneration)
            await rssHandler(rssMessage(feeds))
            await realm.asyncRefresh()
            XCTAssertEqual(Array(row.rssURLs), [rssURL, untitled])
            XCTAssertEqual(Array(row.rssTitles), ["Example", untitled.absoluteString])
            XCTAssertTrue(row.isRSSAvailable)
            XCTAssertNotEqual(journal.generation, imageGeneration)
            let rssGeneration = journal.generation
            for value: Any? in [feeds, nil, "bad", [["relative.xml"]], [NSNull()]] {
                await rssHandler(rssMessage(value))
                await realm.asyncRefresh()
                XCTAssertEqual(journal.generation, rssGeneration)
                XCTAssertEqual(Array(row.rssURLs), [rssURL, untitled])
            }
            await rssHandler(rssMessage([]))
            await realm.asyncRefresh()
            XCTAssertTrue(row.rssURLs.isEmpty)
            XCTAssertTrue(row.rssTitles.isEmpty)
            XCTAssertFalse(row.isRSSAvailable)
            XCTAssertNotEqual(journal.generation, rssGeneration)
        }
    }

    @MainActor
    func testPageMetadataRequiresOriginalDocumentAndUneditedFieldsAtWrite() async throws {
        try await withMetadataFixture { url, frame, realm, row, journal, handlers, probe in
            let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["pageMetadataUpdated"])
            @MainActor func metadataMessage() -> WebViewMessage {
                WebViewMessage(
                    frameInfo: frame, uuid: UUID(), name: "pageMetadataUpdated",
                    body: ["url": url.absoluteString, "title": "Article", "author": "Writer"],
                    javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
                )
            }
            let future = Date(timeIntervalSince1970: 4_000_000_000)
            try realm.write {
                row.title = "Original"
                row.author = "Original author"
                try row.refreshChangeMetadataThrowing(explicitlyModified: true, at: future)
            }
            let initialGeneration = journal.generation
            let stale = metadataMessage()
            installReceiptBinding(on: handlers.scriptCaller, probe: probe)
            await handler(stale)
            await realm.asyncRefresh()
            XCTAssertEqual(journal.generation, initialGeneration)
            for replaceDocument in [true, false] {
                let gate = ReadabilityReceiptGate()
                let entered = expectation(description: "Metadata reaches write admission")
                let message = metadataMessage()
                let task = Task {
                    await RealmWriteExecutionProtection.$acquire.withValue({
                        entered.fulfill()
                        await gate.wait()
                        return RealmWriteExecutionLease(
                            checkpoint: {}, installInterruptionHandler: { _ in }, release: {}
                        )
                    }) { await handler(message) }
                }
                await fulfillment(of: [entered], timeout: 5)
                if replaceDocument {
                    installReceiptBinding(on: handlers.scriptCaller, probe: probe)
                } else {
                    try realm.write { row.title = "Edited" }
                }
                await gate.release()
                await task.value
                await realm.asyncRefresh()
                XCTAssertEqual(row.title, replaceDocument ? "Original" : "Edited")
                XCTAssertEqual(row.author, "Original author")
                XCTAssertEqual(journal.generation, initialGeneration)
            }
            await handler(metadataMessage())
            await realm.asyncRefresh()
            XCTAssertEqual(row.title, "Article")
            XCTAssertEqual(row.author, "Writer")
            XCTAssertEqual(row.modifiedAt, future)
            XCTAssertEqual(row.explicitlyModifiedAt, future)
            XCTAssertNotEqual(journal.generation, initialGeneration)
            let updatedGeneration = journal.generation
            await handler(metadataMessage())
            await realm.asyncRefresh()
            XCTAssertEqual(journal.generation, updatedGeneration)

            // Match the web title observer and the no-author EPUB payload.
            for (title, author) in [("Web title", nil as String?), ("Book title", "")] {
                var body = ["url": url.absoluteString, "title": title]
                body["author"] = author
                await handler(WebViewMessage(
                    frameInfo: frame, uuid: UUID(), name: "pageMetadataUpdated", body: body,
                    javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
                ))
                await realm.asyncRefresh()
                XCTAssertEqual(row.title, title)
                XCTAssertEqual(row.author, "Writer")
            }
        }
    }

    @MainActor
    func testOverlappingTitleAndAuthorUpdatesRunInOrder() async throws {
        try await withMetadataFixture { url, _, realm, row, _, handlers, _ in
            let viewModel = handlers.readerViewModel
            let originalAuthor = row.author
            for edited in [true, false] {
                let gate = ReadabilityReceiptGate()
                let entered = expectation(description: "First title is queued")
                let first = Task {
                    try await RealmWriteExecutionProtection.$acquire.withValue({
                        entered.fulfill()
                        await gate.wait()
                        return RealmWriteExecutionLease(
                            checkpoint: {}, installInterruptionHandler: { _ in }, release: {}
                        )
                    }) { try await viewModel.pageMetadataUpdated(title: "First", expectedDocumentURL: url) }
                }
                await fulfillment(of: [entered], timeout: 5)
                let started = expectation(description: "Author callback started")
                let second = Task { @MainActor in
                    started.fulfill()
                    try await viewModel.pageMetadataUpdated(title: "First", author: "Writer", expectedDocumentURL: url)
                }
                await fulfillment(of: [started], timeout: 5)
                if edited { try realm.write { row.title = "Manual" } }
                await gate.release()
                try await first.value
                try await second.value
                await realm.asyncRefresh()
                XCTAssertEqual(row.title, edited ? "Manual" : "First")
                XCTAssertEqual(row.author, edited ? originalAuthor : "Writer")
            }
            try realm.write {
                row.isFromClipboard = true
                row.title = "📎 Article"
            }
            try await viewModel.pageMetadataUpdated(title: "📎 Article", expectedDocumentURL: url)
            await realm.asyncRefresh()
            XCTAssertEqual(row.title, "Article")
        }
    }

    @MainActor
    func testProvisionalImageMatchDoesNotSuppressUpdateAfterRollback() async throws {
        try await withMetadataFixture { url, frame, realm, row, _, handlers, _ in
            let config = realm.configuration
            let image = URL(string: "https://example.invalid/cover.jpg")!
            let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["imageUpdated"])
            let message = WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "imageUpdated",
                body: ["mainDocumentURL": url.absoluteString, "newImageURL": image.absoluteString],
                javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
            )
            let key = row.compoundKey
            try await { @RealmBackgroundActor in
                let writer = try await RealmBackgroundActor.shared.cachedRealm(for: config)
                let bookmark = try XCTUnwrap(writer.object(ofType: Bookmark.self, forPrimaryKey: key))
                writer.beginWrite()
                bookmark.imageUrl = image
            }()
            let submitted = expectation(description: "Committed image still needs the update")
            let task = Task {
                await RealmWriteSubmissionObservation.$willSubmit.withValue({ submitted.fulfill() }) {
                    await handler(message)
                }
            }
            await fulfillment(of: [submitted], timeout: 5)
            try await { @RealmBackgroundActor in
                let writer = try await RealmBackgroundActor.shared.cachedRealm(for: config)
                if writer.isInWriteTransaction { writer.cancelWrite() }
            }()
            await task.value
            await realm.asyncRefresh()
            XCTAssertEqual(row.imageUrl, image)
        }
    }

    @MainActor
    func testLocalReaderModeAvailabilityDoesNotJournalButHidingOfferDoes() async throws {
        var configuredRealm = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuredRealm.objectTypes = [Bookmark.self, ContentFile.self, HistoryRecord.self, FeedEntry.self]
        configureLakeOfFireMutationTrackingForTesting(&configuredRealm)
        let configuration = configuredRealm
        let previousBookmark = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmark
            ReaderContentLoader.historyRealmConfiguration = previousHistory
        }
        addTeardownBlock {
            await ReaderContentLoader.resetTransientCachesForTesting()
            _ = await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
        }
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let row = Bookmark()
        let url = URL(string: "https://example.invalid/article")!
        row.url = url
        row.updateCompoundKey()
        try realm.write {
            realm.add(row)
            try row.refreshChangeMetadataThrowing(explicitlyModified: true)
        }
        let journalID = row.objectSchema.className + "." + row.compoundKey
        let journal = try XCTUnwrap(realm.object(ofType: BigSyncPendingMutation.self, forPrimaryKey: journalID))
        let initialGeneration = journal.generation
        let initialExplicitEdit = row.explicitlyModifiedAt

        try await ReaderContentLoader.updateContent(url: url, skipFeedEntries: true) { content in
            ReaderMessageHandlers.updateReaderModeAvailability(of: content, available: true)
        }
        await realm.asyncRefresh()
        XCTAssertTrue(row.isReaderModeAvailable)
        XCTAssertEqual(journal.generation, initialGeneration)
        XCTAssertEqual(row.explicitlyModifiedAt, initialExplicitEdit)

        try await ReaderContentLoader.updateContent(url: url, skipFeedEntries: true) { content in
            ReaderMessageHandlers.updateReaderModeAvailability(of: content, available: false, hideOffer: true)
        }
        await realm.asyncRefresh()
        XCTAssertFalse(row.isReaderModeAvailable)
        XCTAssertTrue(row.isReaderModeOfferHidden)
        XCTAssertNotEqual(journal.generation, initialGeneration)
        let hiddenOfferGeneration = journal.generation

        try await ReaderContentLoader.updateContent(url: url, skipFeedEntries: true) { content in
            ReaderMessageHandlers.updateReaderModeAvailability(of: content, available: false, hideOffer: true)
        }
        await realm.asyncRefresh()
        XCTAssertEqual(journal.generation, hiddenOfferGeneration)
    }

}
