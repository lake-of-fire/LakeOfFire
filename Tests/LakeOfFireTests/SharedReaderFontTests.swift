import XCTest
@preconcurrency import WebKit
@testable import LakeOfFireFiles
@testable import LakeOfFireReader

final class SharedReaderFontTests: XCTestCase {
    private func makeFontAsset() throws -> SharedReaderFontAsset {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("woff2")
        try Data("font".utf8).write(to: fileURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: fileURL)
        }
        return SharedReaderFontAsset(
            localFileURL: fileURL,
            mimeType: "font/woff2",
            format: "woff2",
            horizontalFamilyName: "YuKyokasho",
            verticalFamilyName: "YuKyokasho Yoko"
        )
    }

    func testSharedReaderFontStylesheetURLsUseExpectedSchemeRoots() {
        XCTAssertEqual(
            sharedReaderFontStylesheetURL(
                for: URL(string: "ebook:///book.epub")!,
                familyName: "YuKyokasho"
            )?.absoluteString,
            "ebook://ebook/load/manabi-fonts.css?family=YuKyokasho"
        )
        XCTAssertEqual(
            sharedReaderFontStylesheetURL(
                for: URL(string: "internal://local/snippet?key=test-snippet")!,
                familyName: "YuKyokasho"
            )?.absoluteString,
            "internal://local/manabi-fonts.css?family=YuKyokasho"
        )
        XCTAssertEqual(
            sharedReaderFontStylesheetURL(
                for: URL(string: "reader-file://file/example.html")!,
                familyName: "YuKyokasho"
            )?.absoluteString,
            "reader-file://file/manabi-fonts.css?family=YuKyokasho"
        )
        XCTAssertNil(
            sharedReaderFontStylesheetURL(
                for: URL(string: "https://example.com/article")!,
                familyName: "YuKyokasho"
            )
        )
    }

    func testSharedReaderFontUsesLocalSchemeOnlyForSupportedReaderSchemes() {
        XCTAssertTrue(sharedReaderFontUsesLocalScheme(for: URL(string: "ebook:///book.epub")!))
        XCTAssertTrue(sharedReaderFontUsesLocalScheme(for: URL(string: "internal://local/snippet?key=test")!))
        XCTAssertTrue(sharedReaderFontUsesLocalScheme(for: URL(string: "reader-file://file/example.html")!))
        XCTAssertFalse(sharedReaderFontUsesLocalScheme(for: URL(string: "https://example.com/article")!))
    }

    func testReaderLoaderSkipsFontWaitAndRenderedDocumentsKeepSetup() {
        let loaderURL = URL(
            string: "internal://local/load/reader?reader-url=https%3A%2F%2Fexample.com%2Farticle"
        )!
        XCTAssertFalse(
            ReaderModeViewModel.shouldInjectSharedFontForCommittedNavigation(at: loaderURL),
            "The loader shell has no article to receive font setup"
        )
        XCTAssertTrue(
            ReaderModeViewModel.shouldInjectSharedFontForCommittedNavigation(
                at: URL(string: "https://example.com/article")!
            ),
            "The rendered destination keeps its normal font setup"
        )
        XCTAssertTrue(
            ReaderModeViewModel.shouldInjectSharedFontForCommittedNavigation(
                at: URL(string: "reader-file://file/article.html")!
            ),
            "The rendered local document keeps its local-scheme font setup"
        )
    }

    func testSharedReaderFontInjectionModeUsesLocalSchemesAndBlobFallbackElsewhere() {
        XCTAssertEqual(
            sharedReaderFontInjectionMode(for: URL(string: "ebook:///book.epub")!),
            .localScheme
        )
        XCTAssertEqual(
            sharedReaderFontInjectionMode(for: URL(string: "internal://local/snippet?key=test")!),
            .localScheme
        )
        XCTAssertEqual(
            sharedReaderFontInjectionMode(for: URL(string: "reader-file://file/example.html")!),
            .localScheme
        )
        XCTAssertEqual(
            sharedReaderFontInjectionMode(for: URL(string: "https://example.com/article")!),
            .blob
        )
    }

    func testSharedReaderFontStylesheetResponseUsesSameSchemeFontURL() throws {
        let asset = try makeFontAsset()
        let response = try XCTUnwrap(
            sharedReaderFontResponse(
                for: URL(string: "internal://local/manabi-fonts.css?family=YuKyokasho")!,
                asset: asset
            )
        )

        XCTAssertEqual(response.response.statusCode, 200)
        XCTAssertEqual(response.response.value(forHTTPHeaderField: "Content-Type"), "text/css")
        let css = try XCTUnwrap(String(data: response.data, encoding: .utf8))
        XCTAssertTrue(css.hasPrefix("@font-face {\n"), css)
        XCTAssertTrue(css.contains("font-family: 'YuKyokasho'"), css)
        XCTAssertTrue(css.contains("font-family: 'YuKyokasho Yoko'"), css)
        XCTAssertTrue(css.contains("--mnb-content-font: 'YuKyokasho'"), css)
        XCTAssertTrue(css.contains("--mnb-content-vertical-font: 'YuKyokasho Yoko'"), css)
        XCTAssertTrue(css.contains("body.reader-vertical-writing"), css)
        XCTAssertTrue(css.contains(":not(rt)"), css)
        XCTAssertTrue(css.contains("rt {\n  font-family: -apple-system"), css)
        XCTAssertTrue(css.contains("internal://local/manabi-fonts/YuKyokasho.woff2"), css)
    }

    func testSharedReaderFontFontResponseIncludesCORSHeaders() throws {
        let asset = try makeFontAsset()
        let response = try XCTUnwrap(
            sharedReaderFontResponse(
                for: URL(string: "reader-file://file/manabi-fonts/YuKyokasho.woff2")!,
                asset: asset
            )
        )

        XCTAssertEqual(response.response.statusCode, 200)
        XCTAssertEqual(response.response.value(forHTTPHeaderField: "Content-Type"), "font/woff2")
        XCTAssertEqual(response.response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), "*")
        XCTAssertEqual(response.data, Data("font".utf8))
    }

    func testSharedReaderFontRejectsUnknownFamiliesAndMissingAssets() throws {
        let asset = try makeFontAsset()
        let unknownFamilyResponse = try XCTUnwrap(
            sharedReaderFontResponse(
                for: URL(string: "ebook://ebook/load/manabi-fonts.css?family=NotAReaderFont")!,
                asset: asset
            )
        )
        XCTAssertEqual(unknownFamilyResponse.response.statusCode, 404)

        let missingAssetResponse = try XCTUnwrap(
            sharedReaderFontResponse(
                for: URL(string: "internal://local/manabi-fonts/YuKyokasho.woff2")!,
                asset: nil
            )
        )
        XCTAssertEqual(missingAssetResponse.response.statusCode, 404)
    }

    @MainActor
    func testSharedReaderFontStylesheetPreservesEBookEndcapSystemUIFontWhileStylingChapterProse() async throws {
        let asset = try makeFontAsset()
        let fontResponse = try XCTUnwrap(
            sharedReaderFontResponse(
                for: URL(string: "ebook://ebook/load/manabi-fonts.css?family=YuKyokasho")!,
                asset: asset
            )
        )
        let fontCSS = try XCTUnwrap(String(data: fontResponse.data, encoding: .utf8))
        let endcapCSSURL = try XCTUnwrap(
            EbookURLSchemeHandler.bundleURLFromWebURL(
                URL(string: "ebook://ebook/load/viewer-assets/foliate-js/book-endcap.css")!
            )
        )
        let endcapCSS = try String(contentsOf: endcapCSSURL, encoding: .utf8)

        final class NavigationWaiter: NSObject, WKNavigationDelegate {
            var continuation: CheckedContinuation<Void, Error>?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                continuation?.resume()
                continuation = nil
            }
            func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
                continuation?.resume(throwing: error)
                continuation = nil
            }
            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                continuation?.resume(throwing: error)
                continuation = nil
            }
        }

        func evaluateComputedFonts(bodyClass: String) async throws -> [String: String] {
            let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let waiter = NavigationWaiter()
            webView.navigationDelegate = waiter
            let html = """
            <!DOCTYPE html>
            <html>
              <head>
                <meta charset="utf-8">
                <style>
                  :root { --mnb-ui-font-family: -apple-system, BlinkMacSystemFont, system-ui, sans-serif; }
                  body { font-family: var(--mnb-ui-font-family); }
                </style>
                <style>\(endcapCSS)</style>
                <style id="mnb-custom-fonts-inline">\(fontCSS)</style>
              </head>
              <body class="\(bodyClass)">
                <p id="prose">日本語の本文</p>
                <section class="manabi-book-endcap" dir="ltr" lang="en">
                  <div class="manabi-book-endcap-content">
                    <h1>End of Book</h1>
                    <p class="manabi-book-endcap-description">Check your progress with the &ldquo;Familiarity&rdquo; menu.</p>
                    <button type="button" class="manabi-book-endcap-action">Finish Book</button>
                  </div>
                </section>
                <span id="ui-probe" lang="en" style="font-family: -apple-system, BlinkMacSystemFont, system-ui, sans-serif !important;">Probe</span>
              </body>
            </html>
            """
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiter.continuation = continuation
                webView.loadHTMLString(html, baseURL: nil)
            }
            let result = try await webView.evaluateJavaScript("""
                (() => {
                    const read = (sel) => {
                        const el = document.querySelector(sel);
                        const cs = getComputedStyle(el);
                        return { family: cs.fontFamily, weight: cs.fontWeight };
                    };
                    return {
                        probe: read('#ui-probe').family,
                        body: read('body').family,
                        prose: read('#prose').family,
                        section: read('.manabi-book-endcap').family,
                        heading: read('.manabi-book-endcap h1').family,
                        description: read('.manabi-book-endcap-description').family,
                        button: read('.manabi-book-endcap button').family,
                        buttonWeight: read('.manabi-book-endcap button').weight,
                    };
                })()
                """)
            return try XCTUnwrap(result as? [String: String])
        }

        // 1. EBook viewer shell (<body class="ebook-viewer">): endcap & shell keep system UI font.
        let shell = try await evaluateComputedFonts(bodyClass: "ebook-viewer")
        let uiFamily = try XCTUnwrap(shell["probe"])
        XCTAssertEqual(shell["body"], uiFamily)
        XCTAssertEqual(shell["section"], uiFamily)
        XCTAssertEqual(shell["heading"], uiFamily)
        XCTAssertEqual(shell["description"], uiFamily)
        XCTAssertEqual(shell["button"], uiFamily)
        XCTAssertEqual(shell["buttonWeight"], "600")
        XCTAssertFalse(shell["heading", default: ""].contains("YuKyokasho"))
        XCTAssertFalse(shell["button", default: ""].contains("YuKyokasho"))

        // 2. Horizontal chapter document (no .ebook-viewer): prose gets reader font; endcap still protected.
        let horizontalChapter = try await evaluateComputedFonts(bodyClass: "")
        XCTAssertTrue(horizontalChapter["prose", default: ""].contains("YuKyokasho"), "\(horizontalChapter)")
        XCTAssertEqual(horizontalChapter["heading"], horizontalChapter["probe"])
        XCTAssertEqual(horizontalChapter["button"], horizontalChapter["probe"])

        // 3. Vertical chapter document: prose gets vertical reader font; endcap still protected.
        let verticalChapter = try await evaluateComputedFonts(bodyClass: "reader-vertical-writing")
        XCTAssertTrue(verticalChapter["prose", default: ""].contains("YuKyokasho Yoko"), "\(verticalChapter)")
        XCTAssertEqual(verticalChapter["heading"], verticalChapter["probe"])
        XCTAssertEqual(verticalChapter["button"], verticalChapter["probe"])
    }

}
