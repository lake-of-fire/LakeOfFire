import Foundation
import WebKit
import XCTest
import RealmSwift
import RealmSwiftGaps
#if os(iOS)
import UIKit
#endif
@preconcurrency @testable import LakeOfFireReader
@testable import LakeOfFireContent
@testable import SwiftUIWebView

final class LakeEBookRenderReadyNativeIntegrationTests: XCTestCase {
    @MainActor
    static func mountWebView(_ webView: WKWebView) throws -> (@MainActor () -> Void) {
#if os(iOS)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive },
            "Native WebKit tests require the active application-hosted scene")
        weak var previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        window.frame = CGRect(x: 0, y: 0, width: 430, height: 932)
        controller.view.frame = window.bounds
        webView.frame = window.bounds
        controller.view.addSubview(webView)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        XCTAssertTrue(webView.window === window)
        return {
            webView.removeFromSuperview()
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKeyAndVisible()
        }
#else
        return {}
#endif
    }
    @MainActor
    private final class Fixture: NSObject, WKURLSchemeHandler, WKNavigationDelegate, WKScriptMessageHandler {
        let loaded: XCTestExpectation
        let pending: XCTestExpectation
        let ready: XCTestExpectation
        private(set) var readyBody: [String: Any]?
        private var didReportPending = false
        private var didReportReady = false
        var initiallyReady = false

        init(loaded: XCTestExpectation, pending: XCTestExpectation, ready: XCTestExpectation) {
            self.loaded = loaded
            self.pending = pending
            self.ready = ready
        }

        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            let attributes = initiallyReady ? "data-mnb-reader-render-ready=\"1\"" : "data-mnb-font-pending=\"1\""
            let html = """
            <!doctype html><html \(attributes)><body>
            <foliate-view><p>本文</p></foliate-view>
            </body></html>
            """
            let url = urlSchemeTask.request.url!
            urlSchemeTask.didReceive(URLResponse(
                url: url, mimeType: "text/html", expectedContentLength: html.utf8.count,
                textEncodingName: "utf-8"))
            urlSchemeTask.didReceive(Data(html.utf8))
            urlSchemeTask.didFinish()
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            loaded.fulfill()
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            if body["reason"] as? String == "font-pending", !didReportPending {
                didReportPending = true
                pending.fulfill()
            }
            guard body["hasReaderRenderReady"] as? Bool == true else { return }
            readyBody = body
            guard !didReportReady else { return }
            didReportReady = true
            ready.fulfill()
        }
    }

    @MainActor
    private final class SVGReadinessFixture: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
        let loaded: XCTestExpectation
        private var didReportLoad = false

        init(loaded: XCTestExpectation) {
            self.loaded = loaded
        }

        func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
            guard let url = urlSchemeTask.request.url else {
                urlSchemeTask.didFailWithError(URLError(.badURL))
                return
            }
            if url.path == "/svg-success.png" {
                let png = Data(base64Encoded:
                    "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAGUlEQVR4AQEOAPH/ADNmzDNmzAAzZswzZswktgWViZI4ogAAAABJRU5ErkJggg=="
                )!
                urlSchemeTask.didReceive(URLResponse(
                    url: url, mimeType: "image/png", expectedContentLength: png.count, textEncodingName: nil))
                urlSchemeTask.didReceive(png)
                urlSchemeTask.didFinish()
                return
            }
            if url.path == "/svg-error.png" {
                urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            let html: String
            if url.path == "/load/svg-fixture.epub" {
                html = """
                <!doctype html><html><body>
                <iframe id="processed" src="ebook://ebook/processed-section"></iframe>
                </body></html>
                """
            } else if url.path == "/processed-section" {
                html = """
                <!doctype html><html><body>
                <svg xmlns="http://www.w3.org/2000/svg" width="160" height="80">
                    <image id="native-svg-ready" width="80" height="80" href="ebook://ebook/svg-success.png"/>
                    <image id="native-svg-error" x="80" width="80" height="80" href="ebook://ebook/svg-error.png"/>
                </svg>
                </body></html>
                """
            } else {
                urlSchemeTask.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            urlSchemeTask.didReceive(URLResponse(
                url: url, mimeType: "text/html", expectedContentLength: html.utf8.count,
                textEncodingName: "utf-8"))
            urlSchemeTask.didReceive(Data(html.utf8))
            urlSchemeTask.didFinish()
        }

        func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !didReportLoad else { return }
            didReportLoad = true
            loaded.fulfill()
        }
    }

    @MainActor
    func testEBookFontCompletionPublishesReadinessWithoutAnotherRendererEvent() async throws {
        let loaded = expectation(description: "native EPUB document loaded")
        let pending = expectation(description: "renderer readiness waits for font completion")
        let ready = expectation(description: "font completion publishes native EPUB readiness")
        let fixture = Fixture(loaded: loaded, pending: pending, ready: ready)
        let controller = WKUserContentController()
        controller.add(fixture, name: "readerDocState")
        var script = ReaderDocStateUserScript().userScript
        controller.addUserScript(script.webKitUserScript)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(fixture, forURLScheme: "ebook")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 932), configuration: configuration)
        webView.navigationDelegate = fixture
        let closeHost = try Self.mountWebView(webView)
        defer {
            webView.stopLoading()
            controller.removeScriptMessageHandler(forName: "readerDocState")
            webView.navigationDelegate = nil
            closeHost()
        }
        webView.load(URLRequest(url: URL(string: "ebook://ebook/load/fixture.epub")!))
        await fulfillment(of: [loaded], timeout: 10)
        let href = try await webView.evaluateJavaScript("window.location.href") as? String
        XCTAssertEqual(href, "ebook://ebook/load/fixture.epub")
        try await webView.evaluateJavaScript("""
            document.documentElement.dataset.mnbReaderRenderReady = '1';
            window.__manabiPostReaderDocStateEvent('font-pending');
            """)
        await fulfillment(of: [pending], timeout: 5)
        XCTAssertNil(fixture.readyBody, "Unfinished font work cannot publish render readiness")
        // Production font completion clears this root attribute. EPUBs have no
        // polling or whole-document observer and may have no later display event.
        try await webView.evaluateJavaScript("delete document.documentElement.dataset.mnbFontPending")
        await fulfillment(of: [ready], timeout: 5)
        XCTAssertEqual(fixture.readyBody?["hasReaderRenderReady"] as? Bool, true)
        XCTAssertEqual(fixture.readyBody?["href"] as? String, href)
        withExtendedLifetime(fixture) {}
        withExtendedLifetime(webView) {}
    }

    @MainActor
    func testEBookReadinessMarkedBeforeUserScriptInstallationIsReplayed() async throws {
        let loaded = expectation(description: "EPUB loaded")
        let ready = expectation(description: "existing readiness replayed")
        let fixture = Fixture(loaded: loaded, pending: loaded, ready: ready)
        fixture.initiallyReady = true
        let controller = WKUserContentController()
        controller.add(fixture, name: "readerDocState")
        var script = ReaderDocStateUserScript().userScript
        controller.addUserScript(script.webKitUserScript)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(fixture, forURLScheme: "ebook")
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = fixture
        let closeHost = try Self.mountWebView(webView)
        defer {
            webView.stopLoading()
            controller.removeScriptMessageHandler(forName: "readerDocState")
            webView.navigationDelegate = nil
            closeHost()
        }
        webView.load(URLRequest(url: URL(string: "ebook://ebook/load/fixture.epub")!))
        await fulfillment(of: [loaded, ready], timeout: 10)
        XCTAssertEqual(fixture.readyBody?["reason"] as? String, "initial")
        XCTAssertEqual(fixture.readyBody?["hasReaderRenderReady"] as? Bool, true)
    }

    @MainActor
    func testSVGImageReadinessBridgeCapturesProcessedSectionLoadAndError() async throws {
        var realmConfiguration = DefaultRealmConfiguration.configuration
        realmConfiguration.fileURL = nil
        realmConfiguration.inMemoryIdentifier = "svg-readiness-\(UUID().uuidString)"
        configureLakeOfFireMutationTrackingForTesting(&realmConfiguration)
        let capturedRealmConfiguration = realmConfiguration
        addTeardownBlock {
            _ = await RealmBackgroundActor.shared.removeCachedRealm(
                for: capturedRealmConfiguration
            )
        }
        let readerViewModel = ReaderViewModel(realmConfiguration: realmConfiguration, systemScripts: [])
        var descriptor = try XCTUnwrap(readerViewModel.allScripts.first {
            $0.source.contains("__manabiSVGImageReadiness")
        })
        XCTAssertEqual(descriptor.injectionTime, .atDocumentStart)
        XCTAssertFalse(descriptor.isForMainFrameOnly)

        let loaded = expectation(description: "SVG fixture's EPUB shell loaded")
        let fixture = SVGReadinessFixture(loaded: loaded)
        let controller = WKUserContentController()
        controller.addUserScript(descriptor.webKitUserScript)
        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(fixture, forURLScheme: "ebook")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 932), configuration: configuration)
        webView.navigationDelegate = fixture
        let closeHost = try Self.mountWebView(webView)
        defer {
            webView.stopLoading()
            webView.navigationDelegate = nil
            closeHost()
        }

        webView.load(URLRequest(url: URL(string: "ebook://ebook/load/svg-fixture.epub")!))
        await fulfillment(of: [loaded], timeout: 10)
        let deadline = Date().addingTimeInterval(10)
        var evidence: [String: Any]?
        while Date() < deadline {
            evidence = try await webView.evaluateJavaScript("""
                (() => {
                    const frame = document.getElementById('processed')?.contentWindow;
                    const doc = frame?.document;
                    const bridge = frame?.__manabiSVGImageReadiness;
                    return {
                        frameURL: String(frame?.location?.href ?? ''),
                        success: bridge?.stateFor(doc?.getElementById('native-svg-ready'))?.status ?? 'pending',
                        failure: bridge?.stateFor(doc?.getElementById('native-svg-error'))?.status ?? 'pending'
                    };
                })()
                """) as? [String: Any]
            if evidence?["success"] as? String == "loaded",
               evidence?["failure"] as? String == "error" {
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(URL(string: evidence?["frameURL"] as? String ?? "")?.path, "/processed-section")
        XCTAssertEqual(evidence?["success"] as? String, "loaded")
        XCTAssertEqual(evidence?["failure"] as? String, "error")
        withExtendedLifetime(readerViewModel) {}
        withExtendedLifetime(fixture) {}
        withExtendedLifetime(webView) {}
    }

    func testEBookReadinessRequiresExactDocumentReceiptAndSelectedBook() {
        let book = URL(string: "ebook://ebook/load/fixture.epub")!
        let other = URL(string: "ebook://ebook/load/other.epub")!
        func accepts(receipt: Int? = 7, current: Int? = 7,
                     frame: URL? = nil, selected: URL? = nil,
                     page: URL? = nil, mainFrame: Bool = true) -> Bool {
            ReaderDocumentMutationAdmission.acceptsEBookReadiness(
                claimedURL: book, frameMainDocumentURL: frame ?? book,
                currentPageURL: page ?? book, selectedContentURL: selected ?? book,
                isMainFrame: mainFrame, receiptBinding: receipt, currentBinding: current)
        }
        XCTAssertTrue(accepts())
        XCTAssertFalse(accepts(receipt: nil))
        XCTAssertFalse(accepts(current: nil))
        XCTAssertFalse(accepts(current: 8), "Same-URL replacements revoke older receipts")
        XCTAssertFalse(accepts(frame: other))
        XCTAssertFalse(accepts(selected: other))
        XCTAssertFalse(accepts(page: other))
        XCTAssertFalse(accepts(mainFrame: false))
    }
}
