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

    func testMainFrameRequestFallbackRequiresNativeProvenanceAndAgreement() {
        let request = URL(string: "https://example.com/article#native")!
        XCTAssertTrue(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current, frameMainDocumentURL: nil, frameRequestURL: request,
            currentPageURL: current, requiresMainFrame: true, isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current, frameMainDocumentURL: nil, frameRequestURL: nil,
            currentPageURL: current, requiresMainFrame: false, isMainFrame: true
        ), "A payload URL cannot replace absent native provenance")
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current, frameMainDocumentURL: nil, frameRequestURL: request,
            currentPageURL: current, requiresMainFrame: false, isMainFrame: false
        ), "Even a same-URL child request cannot supply top-level provenance")
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current, frameMainDocumentURL: URL(string: "https://example.com/previous"),
            frameRequestURL: request, currentPageURL: current,
            requiresMainFrame: true, isMainFrame: true
        ), "A supplied main-document identity cannot be bypassed by the fallback")
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: current, frameMainDocumentURL: nil,
            frameRequestURL: URL(string: "https://example.com/previous"),
            currentPageURL: current, requiresMainFrame: true, isMainFrame: true
        ))
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: URL(string: "https://victim.example/article"),
            frameMainDocumentURL: nil, frameRequestURL: request,
            currentPageURL: current, requiresMainFrame: true, isMainFrame: true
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

@MainActor
private final class TrackingCacheScriptProbe {
    var evaluatedScripts: [String] = []
}

@MainActor
private final class TrustedCacheFrameProbe: NSObject, WKScriptMessageHandler, WKURLSchemeHandler {
    let onFrame: (WKFrameInfo) -> Void
    init(onFrame: @escaping (WKFrameInfo) -> Void) { self.onFrame = onFrame }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        onFrame(message.frameInfo)
    }
    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let url = urlSchemeTask.request.url!
        let isChild = url.lastPathComponent == "child.html"
        let child = isChild ? "" : "<iframe src='ebook://ebook/load/local/Books/child.html'></iframe>"
        let html = "<html><body>\(child)<script>window.webkit.messageHandlers.trackingCacheFrame.postMessage('ready')</script></body></html>"
        urlSchemeTask.didReceive(URLResponse(
            url: url, mimeType: "text/html", expectedContentLength: html.utf8.count, textEncodingName: "utf-8"
        ))
        urlSchemeTask.didReceive(Data(html.utf8))
        urlSchemeTask.didFinish()
    }
    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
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
    func testRealSubframeRequestCannotSupplyMissingTopLevelProvenance() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/subframe-parent")!
        let (webView, frame) = try await capturedFrame(for: url, captureSubframe: true)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        XCTAssertFalse(frame.isMainFrame)
        let childURL = try XCTUnwrap(frame.request.url)
        XCTAssertFalse(ReaderDocumentMutationAdmission.acceptsTopLevelDocument(
            claimedURL: childURL, frameMainDocumentURL: nil, frameRequestURL: frame.request.url,
            currentPageURL: childURL, requiresMainFrame: false, isMainFrame: frame.isMainFrame
        ), "A real child request cannot stand in for missing top-level provenance")
    }

    @MainActor
    func testRealMainFrameReadabilityRejectsForgedDocumentAndStaleBinding() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/admission-control")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        for scenario in ["forged", "staleBinding", "live"] {
            let claimedURL = scenario == "forged"
                ? URL(string: "receipt-fixture://victim.invalid/forged")! : url
            let (handlers, row, probe) = try receiptFixture(url: claimedURL)
            row.isReaderModeByDefault = false
            let mode = handlers.readerModeViewModel
            let originalHTML = "<html><body>Current receipt content</body></html>"
            let outputHTML = "<html><body><div id='reader-content'>Admitted native document</div></body></html>"
            mode.readabilityContent = originalHTML
            mode.readerPublicationDateLoader = { _ in nil }
            let message = WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "readabilityParsed",
                body: ["pageURL": claimedURL.absoluteString, "windowURL": claimedURL.absoluteString,
                       "title": "", "byline": "", "content": "Admitted native document",
                       "inputHTML": outputHTML, "outputHTML": outputHTML],
                javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
            )
            if scenario == "staleBinding" {
                installReceiptBinding(on: handlers.scriptCaller, probe: probe)
            }
            // Bound the live case after its actual admitted JS effect, before
            // unrelated durable content discovery, as in the receipt-await test.
            probe.cancelAfterDispatch = true
            let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["readabilityParsed"])
            let task = Task { await handler(message) }
            await task.value
            XCTAssertEqual(probe.calls, scenario == "live" ? 1 : 0, scenario)
            XCTAssertEqual(mode.readabilityContent, scenario == "live" ? outputHTML : originalHTML, scenario)
            mode.readerPublicationDateLoader = nil
        }
    }

    @MainActor
    func testParsedReadabilityKeepsOriginalReceiptAcrossPublicationDateAwait() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/readability-receipt")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        for change in ["binding", "selection", "owners", "cancelled", "live"] {
            let (handlers, row, probe) = try receiptFixture(url: url)
            let mode = handlers.readerModeViewModel
            let originalHTML = "<html><body>Current cached article</body></html>"
            mode.readabilityContent = originalHTML
            let gate = ReadabilityReceiptGate()
            let entered = expectation(description: "Actual parsed handler awaits publication date: \(change)")
            mode.readerPublicationDateLoader = { _ in
                entered.fulfill()
                await gate.wait()
                return nil
            }
            let output = "<html><body><div id='reader-content'>Old receipt article</div></body></html>"
            let message = WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "readabilityParsed",
                body: ["pageURL": url.absoluteString, "windowURL": url.absoluteString,
                       "title": "Old receipt", "byline": "", "content": "Old receipt article",
                       "inputHTML": output, "outputHTML": output],
                javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
            )
            if change == "live" {
                row.isReaderModeByDefault = false
                // End after the admitted publication/JS effect, before unrelated durable discovery.
                probe.cancelAfterDispatch = true
            }
            let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["readabilityParsed"])
            let task = Task { await handler(message) }
            await fulfillment(of: [entered], timeout: 2)
            if change == "binding" {
                installReceiptBinding(on: handlers.scriptCaller, probe: probe)
            } else if change == "selection" {
                let other = HistoryRecord()
                other.url = URL(string: "https://example.invalid/other-selection")!
                other.updateCompoundKey()
                try await handlers.readerContent.load(url: other.url, resolveContent: { _ in other })
                try await handlers.readerContent.load(url: url, resolveContent: { _ in row })
            } else if change == "owners" {
                let successorContent = ReaderContent()
                successorContent.content = row
                successorContent.pageURL = url
                let successorMode = ReaderModeViewModel()
                successorMode.readabilityContent = "Successor cached article"
                successorMode.beginReaderModeLoad(for: url)
                handlers.update(
                    forceReaderModeWhenAvailable: false,
                    scriptCaller: handlers.scriptCaller,
                    readerViewModel: handlers.readerViewModel,
                    readerModeViewModel: successorMode,
                    readerContent: successorContent,
                    navigator: handlers.navigator,
                    hideNavigationDueToScroll: .constant(false),
                    showOriginalWillBeginHandler: nil,
                    navigationVisibilityWillChangeHandler: nil,
                    ebookOpeningPreparer: nil, colorScheme: .light
                )
            } else if change == "cancelled" {
                task.cancel()
            }
            await gate.release()
            await task.value
            XCTAssertEqual(mode.readabilityContent, change == "live" ? output : originalHTML, change)
            XCTAssertEqual(probe.calls, change == "live" ? 1 : 0, change)
            XCTAssertNil(mode.pendingReaderModeURL, change)
            XCTAssertEqual(handlers.navigator.debugLoadSnapshot.lastDataLoadBaseURL, "nil", change)
            if change == "owners" {
                XCTAssertEqual(handlers.readerModeViewModel.readabilityContent, "Successor cached article")
                XCTAssertEqual(handlers.readerModeViewModel.pendingReaderModeURL, url)
                XCTAssertTrue(handlers.readerModeViewModel.isReaderModeLoading)
            }
            mode.readerPublicationDateLoader = nil
        }
    }



    @MainActor
    func testQueuedAvailabilityWriteRetainsOriginalHandlerOwners() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/queued-readability-owners")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        let previousBookmark = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        let previousFeed = ReaderContentLoader.feedEntryRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmark
            ReaderContentLoader.historyRealmConfiguration = previousHistory
            ReaderContentLoader.feedEntryRealmConfiguration = previousFeed
        }
        for replaceOwners in [false, true] {
            var configuredRealm = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
            configuredRealm.objectTypes = [Bookmark.self, ContentFile.self, HistoryRecord.self, FeedEntry.self]
            configureLakeOfFireMutationTrackingForTesting(&configuredRealm)
            let configuration = configuredRealm
            ReaderContentLoader.bookmarkRealmConfiguration = configuration
            ReaderContentLoader.historyRealmConfiguration = configuration
            ReaderContentLoader.feedEntryRealmConfiguration = configuration
            await ReaderContentLoader.resetTransientCachesForTesting()
            let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
            let row = HistoryRecord()
            row.url = url
            row.title = "Availability source"
            row.isReaderModeByDefault = false
            row.isReaderModeAvailable = false
            row.isReaderModeOfferHidden = false
            row.rssContainsFullContent = true
            row.updateCompoundKey()
            try realm.write {
                realm.add(row)
                row.refreshChangeMetadata(explicitlyModified: true)
            }
            let journalID = row.objectSchema.className + "." + row.compoundKey
            let seededGeneration = try XCTUnwrap(realm.object(
                ofType: BigSyncPendingMutation.self, forPrimaryKey: journalID
            )).generation
            let seededModifiedAt = row.modifiedAt
            let seededExplicitlyModifiedAt = row.explicitlyModifiedAt
            let (handlers, _, _) = try receiptFixture(url: url)
            let originalContent = handlers.readerContent
            originalContent.content = nil
            try await originalContent.load(url: url, resolveContent: { _ in row })
            XCTAssertTrue(originalContent.content === row)
            let originalSelection = originalContent.makeSelectionCommitFence(
                requiring: originalContent.currentSelectionID
            )
            let message = WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "readabilityParsed",
                body: ["pageURL": url.absoluteString, "windowURL": url.absoluteString,
                       "title": "", "byline": "", "content": "", "inputHTML": "", "outputHTML": ""],
                javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
            )
            let gate = ReadabilityReceiptGate()
            let entered = expectation(description: "Availability discovery queued: \(replaceOwners)")
            await { @RealmBackgroundActor in
                ReaderContentLoader.loadAllDiscoveryGateForTesting = {
                    entered.fulfill()
                    await gate.wait()
                }
            }()
            let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["readabilityParsed"])
            let task = Task { await handler(message) }
            addTeardownBlock {
                await gate.release()
                await task.value
                await ReaderContentLoader.resetTransientCachesForTesting()
                _ = await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
            }
            await fulfillment(of: [entered], timeout: 2)
            let contentOwner: ReaderContent
            let modeOwner: ReaderModeViewModel
            if replaceOwners {
                contentOwner = ReaderContent()
                contentOwner.content = row
                contentOwner.pageURL = url
                modeOwner = ReaderModeViewModel()
            } else {
                contentOwner = handlers.readerContent
                modeOwner = handlers.readerModeViewModel
            }
            // Exercise the retained StateObject's actual dependency update boundary.
            handlers.update(
                forceReaderModeWhenAvailable: false,
                scriptCaller: handlers.scriptCaller,
                readerViewModel: handlers.readerViewModel,
                readerModeViewModel: modeOwner, readerContent: contentOwner,
                navigator: handlers.navigator, hideNavigationDueToScroll: .constant(false),
                showOriginalWillBeginHandler: nil, navigationVisibilityWillChangeHandler: nil,
                ebookOpeningPreparer: nil, colorScheme: .light
            )
            XCTAssertTrue(originalSelection(), "Identity replacement must not retire ReaderContent's own selection")
            await gate.release()
            await task.value
            await realm.asyncRefresh()
            XCTAssertEqual(row.isReaderModeAvailable, !replaceOwners)
            XCTAssertEqual(row.isReaderModeOfferHidden, !replaceOwners)
            let settledGeneration = try XCTUnwrap(realm.object(
                ofType: BigSyncPendingMutation.self, forPrimaryKey: journalID
            )).generation
            if replaceOwners {
                XCTAssertEqual(settledGeneration, seededGeneration)
                XCTAssertEqual(row.modifiedAt, seededModifiedAt)
                XCTAssertEqual(row.explicitlyModifiedAt, seededExplicitlyModifiedAt)
            } else {
                XCTAssertNotEqual(settledGeneration, seededGeneration)
            }
            await ReaderContentLoader.resetTransientCachesForTesting()
            _ = await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
        }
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

    @MainActor
    func testSuspendedFramePingCannotRegisterIntoSameURLReplacementBinding() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/frame-ping-receipt")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        var configuredRealm = Realm.Configuration(inMemoryIdentifier: UUID().uuidString)
        configuredRealm.objectTypes = [Bookmark.self, ContentFile.self, HistoryRecord.self, FeedEntry.self]
        configureLakeOfFireMutationTrackingForTesting(&configuredRealm)
        let configuration = configuredRealm
        let previousBookmark = ReaderContentLoader.bookmarkRealmConfiguration
        let previousHistory = ReaderContentLoader.historyRealmConfiguration
        let previousFeed = ReaderContentLoader.feedEntryRealmConfiguration
        defer {
            ReaderContentLoader.bookmarkRealmConfiguration = previousBookmark
            ReaderContentLoader.historyRealmConfiguration = previousHistory
            ReaderContentLoader.feedEntryRealmConfiguration = previousFeed
        }
        ReaderContentLoader.bookmarkRealmConfiguration = configuration
        ReaderContentLoader.historyRealmConfiguration = configuration
        ReaderContentLoader.feedEntryRealmConfiguration = configuration
        await ReaderContentLoader.resetTransientCachesForTesting()
        let realm = try await Realm(configuration: configuration, actor: MainActor.shared)
        let row = HistoryRecord()
        row.url = url
        row.title = "Frame ping source"
        row.updateCompoundKey()
        try realm.write {
            realm.add(row)
            row.refreshChangeMetadata(explicitlyModified: true)
        }
        let (handlers, _, probe) = try receiptFixture(url: url)
        handlers.readerContent.content = nil
        try await handlers.readerContent.load(url: url, resolveContent: { _ in row })
        XCTAssertTrue(handlers.readerContent.content === row)
        let originalSelection = handlers.readerContent.makeSelectionCommitFence(
            requiring: handlers.readerContent.currentSelectionID
        )
        // Keep the selection alive while forcing the handler's actual resolver path.
        handlers.readerContent.content = nil
        let staleUUID = "stale-frame-ping"
        let successorUUID = "current-frame-ping"
        let message = WebViewMessage(
            frameInfo: frame, uuid: UUID(), name: "readabilityFramePing",
            body: ["uuid": staleUUID, "windowURL": url.absoluteString],
            javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
        )
        let gate = ReadabilityReceiptGate()
        let entered = expectation(description: "Frame ping content lookup discovery queued")
        await { @RealmBackgroundActor in
            ReaderContentLoader.loadAllDiscoveryGateForTesting = {
                entered.fulfill()
                await gate.wait()
            }
        }()
        let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["readabilityFramePing"])
        let task = Task { await handler(message) }
        addTeardownBlock {
            await gate.release()
            await task.value
            await ReaderContentLoader.resetTransientCachesForTesting()
            _ = await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
        }
        await fulfillment(of: [entered], timeout: 2)
        installReceiptBinding(on: handlers.scriptCaller, probe: probe)
        XCTAssertTrue(handlers.scriptCaller.addMultiTargetFrame(frame, uuid: successorUUID))
        XCTAssertTrue(originalSelection())
        await gate.release()
        await task.value
        XCTAssertNil(handlers.scriptCaller.frame(forUUID: staleUUID))
        XCTAssertTrue(handlers.scriptCaller.frame(forUUID: successorUUID) === frame)
        XCTAssertEqual(probe.calls, 0)
        await ReaderContentLoader.resetTransientCachesForTesting()
        let admittedUUID = "admitted-current-frame-ping"
        let admittedMessage = WebViewMessage(
            frameInfo: frame, uuid: UUID(), name: "readabilityFramePing",
            body: ["uuid": admittedUUID, "windowURL": url.absoluteString],
            javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
        )
        probe.cancelAfterDispatch = true
        await handler(admittedMessage)
        XCTAssertTrue(handlers.scriptCaller.frame(forUUID: admittedUUID) === frame)
        _ = await RealmBackgroundActor.shared.removeCachedRealm(for: configuration)
    }

    @MainActor
    func testUnavailableReadabilityCannotClearModeAfterSameURLBindingReplacement() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/unavailable-receipt")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        let (handlers, _, probe) = try receiptFixture(url: url)
        handlers.readerModeViewModel.isReaderMode = true
        let gate = ReadabilityReceiptGate()
        let entered = expectation(description: "Unavailable handler reaches original document JS")
        handlers.scriptCaller.installBinding(
            ownedBy: UUID(),
            asyncCaller: { _, _, _, _ in
                entered.fulfill()
                await gate.wait()
                return .init(nil)
            }, unsafeCaller: nil, snapshotCapture: nil, coordinateOriginInWindow: { nil }
        )
        let message = WebViewMessage(
            frameInfo: frame, uuid: UUID(), name: "readabilityModeUnavailable",
            body: ["pageURL": url.absoluteString, "windowURL": url.absoluteString],
            javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
        )
        let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["readabilityModeUnavailable"])
        let task = Task { await handler(message) }
        await fulfillment(of: [entered], timeout: 2)
        installReceiptBinding(on: handlers.scriptCaller, probe: probe)
        await gate.release()
        await task.value
        XCTAssertTrue(handlers.readerModeViewModel.isReaderMode)
        XCTAssertEqual(probe.calls, 0)
    }

    @MainActor
    func testAutomaticReadabilityUsesOriginalReceiptBindingAfterDelay() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/automatic-receipt")!
        let (webView, frame) = try await capturedFrame(for: url)
        defer { webView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        for change in ["live", "binding", "contentOwner"] {
            let (handlers, _, probe) = try receiptFixture(url: url)
            let message = WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "readabilityNeedsUpdate",
                body: ["reason": "initial", "windowURL": url.absoluteString],
                javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
            )
            let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["readabilityNeedsUpdate"])
            await handler(message)
            let delayed = try XCTUnwrap(handlers.automaticReadabilityTask)
            if change == "binding" {
                installReceiptBinding(on: handlers.scriptCaller, probe: probe)
            } else if change == "contentOwner" {
                let successor = ReaderContent()
                successor.pageURL = url
                handlers.update(
                    forceReaderModeWhenAvailable: false,
                    scriptCaller: handlers.scriptCaller,
                    readerViewModel: handlers.readerViewModel,
                    readerModeViewModel: handlers.readerModeViewModel,
                    readerContent: successor, navigator: handlers.navigator,
                    hideNavigationDueToScroll: .constant(false),
                    showOriginalWillBeginHandler: nil,
                    navigationVisibilityWillChangeHandler: nil,
                    ebookOpeningPreparer: nil, colorScheme: .light
                )
            }
            await delayed.value
            XCTAssertEqual(probe.calls, change == "live" ? 1 : 0, change)
        }
    }

    @MainActor
    func testRepeatedReadabilityFramePingUpdatesFrameWithoutDuplicateSettingsRefresh() async throws {
        let url = URL(string: "receipt-fixture://example.invalid/repeat-frame-ping")!
        let (webViewA, frameA) = try await capturedFrame(for: url)
        defer { webViewA.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        let (webViewB, frameB) = try await capturedFrame(for: url)
        defer { webViewB.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }
        XCTAssertTrue(frameA !== frameB)

        let (handlers, _, probe) = try receiptFixture(url: url)
        let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["readabilityFramePing"])
        let uuid = "repeat-ping-frame"

        await handler(WebViewMessage(
            frameInfo: frameA, uuid: UUID(), name: "readabilityFramePing",
            body: ["uuid": uuid, "windowURL": url.absoluteString],
            javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
        ))
        // Allow the MainActor Task inside refreshSettingsInWebView to execute.
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(handlers.scriptCaller.frame(forUUID: uuid) === frameA)
        let callsAfterFirstPing = probe.calls
        XCTAssertGreaterThan(callsAfterFirstPing, 0)

        await handler(WebViewMessage(
            frameInfo: frameB, uuid: UUID(), name: "readabilityFramePing",
            body: ["uuid": uuid, "windowURL": url.absoluteString],
            javaScriptBindingToken: handlers.scriptCaller.currentJavaScriptBindingToken
        ))
        await Task.yield()
        await Task.yield()
        XCTAssertTrue(handlers.scriptCaller.frame(forUUID: uuid) === frameB)
        XCTAssertEqual(probe.calls, callsAfterFirstPing)
    }

    @MainActor
    func testTrackingSizeCacheRejectsUntrustedOriginSubframeStaleBindingAndNonFiniteDoubles() async throws {
        let untrustedURL = URL(string: "receipt-fixture://example.invalid/untrusted-cache")!
        let (untrustedWebView, untrustedFrame) = try await capturedFrame(for: untrustedURL)
        defer { untrustedWebView.configuration.userContentController.removeScriptMessageHandler(forName: "receiptFrame") }

        let trustedURL = URL(string: "ebook://ebook/load/local/Books/cache-test.epub")!
        let capturedTrustedMain = expectation(description: "Capture trusted ebook main frame")
        var trustedMainFrame: WKFrameInfo?
        let capturedTrustedChild = expectation(description: "Capture trusted ebook child frame")
        var trustedChildFrame: WKFrameInfo?

        let frameProbe = TrustedCacheFrameProbe { frame in
            if frame.isMainFrame, trustedMainFrame == nil {
                trustedMainFrame = frame
                capturedTrustedMain.fulfill()
            } else if !frame.isMainFrame, trustedChildFrame == nil {
                trustedChildFrame = frame
                capturedTrustedChild.fulfill()
            }
        }
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(frameProbe, name: "trackingCacheFrame")
        config.setURLSchemeHandler(frameProbe, forURLScheme: "ebook")
        let trustedWebView = WKWebView(frame: .zero, configuration: config)
        defer { trustedWebView.configuration.userContentController.removeScriptMessageHandler(forName: "trackingCacheFrame") }
        trustedWebView.load(URLRequest(url: trustedURL))
        await fulfillment(of: [capturedTrustedMain, capturedTrustedChild], timeout: 5)
        let mainFrame = try XCTUnwrap(trustedMainFrame)
        let childFrame = try XCTUnwrap(trustedChildFrame)

        let (handlers, _, _) = try receiptFixture(url: trustedURL)
        let scriptProbe = TrackingCacheScriptProbe()
        handlers.scriptCaller.installBinding(
            ownedBy: UUID(),
            asyncCaller: { js, _, _, _ in
                scriptProbe.evaluatedScripts.append(js)
                return .init(nil)
            },
            unsafeCaller: nil,
            snapshotCapture: nil,
            coordinateOriginInWindow: { nil }
        )
        let validBinding = handlers.scriptCaller.currentJavaScriptBindingToken
        let handler = try XCTUnwrap(handlers.webViewMessageHandlers.handlers["trackingSizeCache"])
        let cacheKey = "book:test-\(UUID().uuidString)|href:ch1.xhtml"

        // Untrusted scheme, subframe, and missing binding must be ignored.
        for (frame, binding) in [
            (untrustedFrame, validBinding),
            (childFrame, validBinding),
            (mainFrame, nil),
        ] {
            await handler(WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "trackingSizeCache",
                body: [
                    "command": "set",
                    "key": cacheKey,
                    "entries": [["id": "bad", "inlineSize": 100.0, "blockSize": 20.0]],
                ],
                javaScriptBindingToken: binding
            ))
            await handler(WebViewMessage(
                frameInfo: frame, uuid: UUID(), name: "trackingSizeCache",
                body: ["command": "get", "key": cacheKey, "requestId": "req-rejected"],
                javaScriptBindingToken: binding
            ))
        }
        XCTAssertTrue(scriptProbe.evaluatedScripts.isEmpty)

        // Trusted main-frame set must filter out non-finite Doubles while keeping valid entries.
        await handler(WebViewMessage(
            frameInfo: mainFrame, uuid: UUID(), name: "trackingSizeCache",
            body: [
                "command": "set",
                "key": cacheKey,
                "entries": [
                    ["id": "nan-inline", "inlineSize": Double.nan, "blockSize": 10.0],
                    ["id": "inf-block", "inlineSize": 10.0, "blockSize": Double.infinity],
                    ["id": "neg-inf-start", "inlineSize": 10.0, "blockSize": 20.0, "blockStart": -Double.infinity],
                    ["id": "valid-entry", "inlineSize": 320.0, "blockSize": 48.0, "blockStart": 12.0],
                ],
            ],
            javaScriptBindingToken: validBinding
        ))
        await handler(WebViewMessage(
            frameInfo: mainFrame, uuid: UUID(), name: "trackingSizeCache",
            body: ["command": "get", "key": cacheKey, "requestId": "req-valid"],
            javaScriptBindingToken: validBinding
        ))

        XCTAssertEqual(scriptProbe.evaluatedScripts.count, 1)
        let reply = try XCTUnwrap(scriptProbe.evaluatedScripts.first)
        XCTAssertTrue(reply.contains("valid-entry"), reply)
        XCTAssertFalse(reply.contains("nan-inline"), reply)
        XCTAssertFalse(reply.contains("inf-block"), reply)
        XCTAssertFalse(reply.contains("neg-inf-start"), reply)
    }
}
